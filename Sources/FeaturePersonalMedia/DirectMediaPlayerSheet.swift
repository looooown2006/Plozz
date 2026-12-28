import SwiftUI
import CoreUI
import AVFoundation
import UniformTypeIdentifiers
import FeatureDanmaku
import MediaTransportCore
import MediaTransportCloudDrive
#if canImport(AVKit)
import AVKit
#endif
#if canImport(UIKit)
import UIKit
#endif

/// Descriptor for direct end-to-end playback via `DirectMediaPlayerSheet`.
public struct DirectPlaybackItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let fileName: String
    public let url: URL
    public let startPosition: TimeInterval
    public let httpHeaders: [String: String]
    public let sourceName: String
    public let sourceKind: String
    public let byteSize: Int64
    public let cloudProvider: String?
    public let cloudAccountID: String?
    public let cloudFileID: String?

    public init(
        id: String,
        title: String,
        fileName: String,
        url: URL,
        startPosition: TimeInterval = 0,
        httpHeaders: [String: String] = [:],
        sourceName: String = "直连播放",
        sourceKind: String = "direct",
        byteSize: Int64 = 0,
        cloudProvider: String? = nil,
        cloudAccountID: String? = nil,
        cloudFileID: String? = nil
    ) {
        self.id = id
        self.title = title
        self.fileName = fileName
        self.url = url
        self.startPosition = startPosition.isFinite ? max(0, startPosition) : 0
        self.httpHeaders = httpHeaders
        self.sourceName = sourceName
        self.sourceKind = sourceKind
        self.byteSize = byteSize
        self.cloudProvider = cloudProvider
        self.cloudAccountID = cloudAccountID
        self.cloudFileID = cloudFileID
    }

    public var inferredCategory: MediaRecordCategory {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        if ["flac", "ape", "wav", "alac", "dsd", "dsf", "dff", "mp3", "m4a", "aac", "ogg", "opus"].contains(ext) {
            return .audio
        }
        return .video
    }

    /// Normalizes mandatory cloud streaming headers (`Cookie`/`Referer` for Quark Pan, `User-Agent` for Baidu Pan, B073).
    public var normalizedStreamingHeaders: [String: String] {
        var merged = httpHeaders
        let lowerKind = sourceKind.lowercased()
        let host = url.host?.lowercased() ?? ""
        if lowerKind.contains("quark") || host.contains("quark.cn") {
            if merged["Referer"] == nil && merged["referer"] == nil {
                merged["Referer"] = "https://pan.quark.cn/"
            }
            if merged["User-Agent"] == nil && merged["user-agent"] == nil {
                merged["User-Agent"] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
            }
        } else if lowerKind.contains("baidu") || host.contains("baidupcs.com") {
            if merged["User-Agent"] == nil && merged["user-agent"] == nil {
                merged["User-Agent"] = "pan.baidu.com"
            }
        }
        return merged
    }
}

public struct AudioTrackOption: Identifiable, Hashable, Sendable {
    public let id: Int
    public let displayName: String
    public let languageCode: String?

    public init(id: Int, displayName: String, languageCode: String? = nil) {
        self.id = id
        self.displayName = displayName
        self.languageCode = languageCode
    }
}

/// MainActor-owned observer registry preventing off-main teardown races (Codex #8).
@MainActor
private final class MainActorPlayerObserverBag {
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?

    func store(
        player: AVPlayer,
        timeObserver: Any?,
        endObserver: NSObjectProtocol?,
        statusObservation: NSKeyValueObservation?,
        timeControlObservation: NSKeyValueObservation? = nil
    ) {
        clear()
        self.player = player
        self.timeObserver = timeObserver
        self.endObserver = endObserver
        self.statusObservation = statusObservation
        self.timeControlObservation = timeControlObservation
    }

    func clear() {
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let player, let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        player = nil
    }
}

/// MainActor-isolated playback session backed by `AetherEngine` (`PlozzigenVideoEngine`)
/// injected from `AppShelliOS` so `FeaturePersonalMedia` can play MKV/AVI/FLV/WebM/Atmos/TrueHD
/// originals directly without circular module dependencies.
@MainActor
public protocol DirectRemuxPlaybackSession: AnyObject {
    var currentTime: TimeInterval { get }
    var duration: TimeInterval { get }
    var isPaused: Bool { get }
    var isBuffering: Bool { get }
    var onProgress: (@MainActor () -> Void)? { get set }
    var onEnded: (@MainActor () -> Void)? { get set }
    var onFailure: (@MainActor (String) -> Void)? { get set }
    var onReady: (@MainActor () -> Void)? { get set }
    #if canImport(UIKit)
    func makeVideoOutputView() -> UIView
    #endif
    func load(url: URL, title: String, id: String, startPosition: TimeInterval) async
    func play()
    func pause()
    func seek(to seconds: TimeInterval) async
    func setSpeed(_ speed: Double)
    func setVolume(_ volume: Float)
    func stop()
}

@MainActor
public enum DirectRemuxPlayerBridge {
    public static var makeSession: (@MainActor () -> (any DirectRemuxPlaybackSession)?)?
}

/// MainActor-isolated playback controller wrapping `AVPlayer` + `AVURLAsset` with:
/// - Cloud headers use the loopback relay for Quark and Baidu playback
/// - Clean reset of external subtitles & error state across episode switches (Codex #1)
/// - Off-MainActor external `.srt`/`.vtt` parsing (Codex #2)
/// - Swift 6 strict-concurrency-safe AVFoundation track loading without `@unchecked Sendable` boxes (Codex #14)
/// - Direct MainActor periodic time observer without per-tick Task allocations (B072)
/// - PiP trigger hook, chapter loading, volume boost, sleep-timer fade, and error publishing
@MainActor
public final class DirectMediaPlayerController: ObservableObject {
    @Published public private(set) var player: AVPlayer?
    @Published public private(set) var currentTime: TimeInterval = 0
    @Published public private(set) var duration: TimeInterval = 0
    @Published public private(set) var isPaused: Bool = false
    @Published public private(set) var playbackSpeed: Double = 1.0
    @Published public private(set) var audioTracks: [AudioTrackOption] = []
    @Published public private(set) var selectedAudioTrackIndex: Int = 0
    @Published public private(set) var chapters: [MediaChapterSpan] = []
    @Published public private(set) var externalSubtitles: [ExternalSubtitleCue] = []
    @Published public private(set) var activeSubtitleText: String?
    @Published public private(set) var externalSubtitleName: String?
    @Published public private(set) var didReachEnd: Bool = false
    @Published public private(set) var loadErrorMessage: String?
    @Published public private(set) var isBuffering: Bool = true
    @Published public private(set) var bufferingStatusText: String = "正在连接视频…"
    @Published public private(set) var availableQuarkStreams: [QuarkPanPlayableStream] = []
    @Published public private(set) var selectedQuarkResolution: String?
    @Published public private(set) var isPlayingDirectOriginal: Bool = true
    @Published public private(set) var isUsingRemuxEngine: Bool = false
    @Published public private(set) var remuxSessionVersion: Int = 0
    @Published public var isPiPRequested: Bool = false

    public private(set) var activeRemuxSession: (any DirectRemuxPlaybackSession)?

    public var isPiPSupported: Bool {
        #if canImport(AVKit)
        return AVPictureInPictureController.isPictureInPictureSupported()
        #else
        return false
        #endif
    }

    private let observerBag = MainActorPlayerObserverBag()
    private var activeItem: DirectPlaybackItem?
    private var persistentHistoryItem: DirectPlaybackItem?
    private var playbackGeneration: UInt64 = 0
    private var audioTrackSelectionGeneration: UInt64 = 0
    private var didPerformInitialSeek = false
    private var securityScopedURL: URL?
    private weak var recordsStore: PersonalMediaRecordsStore?
    private var sleepTimerVolumeFactor: Float = 1.0
    private var userVolume: Float = 1.0
    private var trackLoaderTask: Task<Void, Never>?
    private var subtitleLoaderTask: Task<Void, Never>?
    private var playbackSetupTask: Task<Void, Never>?
    private var transcodeSwitchTask: Task<Void, Never>?
    private var directRefreshTask: Task<Void, Never>?
    private var quarkQualityProbeTask: Task<Void, Never>?
    private var remuxLoadTask: Task<Void, Never>?
    private var remuxPollTask: Task<Void, Never>?
    private var remuxSeekTask: Task<Void, Never>?
    private var pendingRemuxSeekTarget: TimeInterval?
    private var originalDirectItem: DirectPlaybackItem?
    private var attemptedQuarkFallbackIDs: Set<String> = []
    private var attemptedDirectRefreshIDs: Set<String> = []
    private var attemptedRemuxIDs: Set<String> = []

    private static let nonNativeAVPlayerExtensions: Set<String> = [
        "mkv", "avi", "flv", "wmv", "rmvb", "webm", "rm", "mpg", "mpeg", "vob", "divx", "asf"
    ]

    private static func isNonNativeAVPlayerContainer(_ fileName: String) -> Bool {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        return nonNativeAVPlayerExtensions.contains(ext)
    }

    private static func isFormatUnsupportedError(code: Int) -> Bool {
        [-11828, -11829, -11800, -12847, -12848].contains(code)
    }

    public init() {}

    public func load(
        item: DirectPlaybackItem,
        recordsStore: PersonalMediaRecordsStore = .shared,
        defaultSpeed: Double = 1.0,
        forceReload: Bool = false,
        preserveQualityState: Bool = false
    ) {
        if !forceReload, activeItem?.id == item.id, (player != nil || activeRemuxSession != nil), loadErrorMessage == nil {
            return
        }
        let preservedHistoryItem: DirectPlaybackItem? = (item.url.host == "127.0.0.1" && persistentHistoryItem?.id == item.id)
            ? persistentHistoryItem
            : (item.url.host == "127.0.0.1" ? nil : item)
        let savedStreams = (preserveQualityState && activeItem?.id == item.id) ? availableQuarkStreams : []
        let savedOriginal = (preserveQualityState && activeItem?.id == item.id) ? originalDirectItem : nil
        let savedResolution = (preserveQualityState && activeItem?.id == item.id) ? selectedQuarkResolution : nil
        let savedIsDirect = (preserveQualityState && activeItem?.id == item.id) ? isPlayingDirectOriginal : true
        teardown(saveHistory: activeItem != nil)
        playbackGeneration &+= 1
        let generation = playbackGeneration
        self.recordsStore = recordsStore
        self.activeItem = item
        self.persistentHistoryItem = preservedHistoryItem
        self.availableQuarkStreams = savedStreams
        self.originalDirectItem = savedOriginal ?? (item.url.host != "127.0.0.1" ? item : nil)
        self.selectedQuarkResolution = savedResolution
        self.isPlayingDirectOriginal = savedIsDirect
        self.didReachEnd = false
        self.loadErrorMessage = nil
        self.isBuffering = true
        self.bufferingStatusText = "正在连接视频…"
        self.duration = 0
        self.currentTime = item.startPosition
        self.didPerformInitialSeek = (item.startPosition <= 0)
        self.audioTracks = []
        self.selectedAudioTrackIndex = 0
        self.chapters = []
        self.externalSubtitles = []
        self.externalSubtitleName = nil
        self.activeSubtitleText = nil
        if item.url.isFileURL, item.url.startAccessingSecurityScopedResource() {
            securityScopedURL = item.url
        }
        playbackSetupTask?.cancel()
        playbackSetupTask = Task { @MainActor [weak self] in
            async let cachedSubtitleTask = PlozzSubtitleDiskCache.shared.load(for: item.id)
            guard let self else { return }

            var effectiveItem = item
            let isNonNative = Self.isNonNativeAVPlayerContainer(item.fileName)
            let isQuarkVideo = item.inferredCategory != .audio
                && (item.cloudProvider == "quark_pan" || item.sourceKind == "quark_pan")
            let isPlayingQuarkTranscode = preserveQualityState && !self.isPlayingDirectOriginal
            let shouldUseRemuxEngine = item.inferredCategory != .audio
                && !isPlayingQuarkTranscode
                && isNonNative
                && DirectRemuxPlayerBridge.makeSession != nil
                && !self.attemptedRemuxIDs.contains(item.id)

            // When AetherEngine is available, play MKV/AVI/FLV/WebM originals directly at full quality
            // and probe Quark transcode options in the background as a fallback. Only pre-switch to
            // Quark transcode if AetherEngine is unavailable on this build.
            if isQuarkVideo,
               !preserveQualityState,
               item.url.host != "127.0.0.1",
               isNonNative,
               !shouldUseRemuxEngine,
               let fileID = item.cloudFileID,
               let accountID = item.cloudAccountID,
               !self.attemptedQuarkFallbackIDs.contains(item.id),
               let tokens = await CloudDriveAccountStore.shared.tokens(for: accountID) {
                self.attemptedQuarkFallbackIDs.insert(item.id)
                self.bufferingStatusText = "正在获取夸克转码流…"
                if let streams = try? await QuarkPanClient().resolveVideoPlayStreams(fid: fileID, tokens: tokens),
                   let stream = streams.first {
                    self.availableQuarkStreams = streams
                    self.selectedQuarkResolution = stream.resolution
                    self.isPlayingDirectOriginal = false
                    effectiveItem = Self.buildQuarkStreamItem(base: item, stream: stream, startPosition: item.startPosition, tokens: tokens)
                    plozzDebugLog("播放", "非原生容器自动切换夸克转码流", meta: [
                        "file": item.fileName,
                        "resolution": stream.resolution,
                        "format": stream.format,
                        "availableCount": String(streams.count)
                    ])
                }
            } else if isQuarkVideo,
                      !preserveQualityState,
                      self.availableQuarkStreams.isEmpty,
                      let fileID = item.cloudFileID,
                      let accountID = item.cloudAccountID {
                self.probeQuarkQualitiesInBackground(fileID: fileID, accountID: accountID, generation: generation)
            }
            guard !Task.isCancelled, self.playbackGeneration == generation else { return }

            self.bufferingStatusText = shouldUseRemuxEngine ? "正在初始化原画解码…" : "正在缓冲…"
            var playbackURL = effectiveItem.url
            let lowerKind = effectiveItem.sourceKind.lowercased()
            let needsLoopback = !effectiveItem.normalizedStreamingHeaders.isEmpty
                || lowerKind.contains("pan")
                || lowerKind.contains("cloud123")
                || lowerKind.contains("fnos")
            if let scheme = effectiveItem.url.scheme?.lowercased(),
               ["http", "https"].contains(scheme),
               effectiveItem.url.host != "127.0.0.1",
               needsLoopback {
                do {
                    playbackURL = try await CloudMediaLoopbackProxy.shared.register(
                        url: effectiveItem.url,
                        headers: effectiveItem.normalizedStreamingHeaders,
                        preferredFileName: effectiveItem.fileName,
                        accountID: effectiveItem.cloudAccountID
                    )
                } catch {
                    plozzDebugLog("播放", level: "error", "loopback 注册失败，回退直链", meta: ["file": effectiveItem.fileName, "error": error.localizedDescription])
                    playbackURL = effectiveItem.url
                }
            }
            guard !Task.isCancelled, self.playbackGeneration == generation else { return }
#if os(iOS)
            let sessionMode: AVAudioSession.Mode = effectiveItem.inferredCategory == .audio ? .default : .moviePlayback
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: sessionMode)
            try? AVAudioSession.sharedInstance().setActive(true)
#endif
            if shouldUseRemuxEngine {
                self.startRemuxSession(item: effectiveItem, playbackURL: playbackURL, defaultSpeed: defaultSpeed, generation: generation)
            } else {
                self.createPlayer(item: effectiveItem, playbackURL: playbackURL, defaultSpeed: defaultSpeed, generation: generation)
            }
            if let cachedSub = await cachedSubtitleTask,
               !Task.isCancelled,
               self.playbackGeneration == generation,
               self.externalSubtitles.isEmpty {
                self.externalSubtitles = cachedSub.cues
                self.externalSubtitleName = cachedSub.subtitleName
                self.updateActiveSubtitle(at: self.currentTime)
            }
        }
    }

    private func startRemuxSession(item: DirectPlaybackItem, playbackURL: URL, defaultSpeed: Double, generation: UInt64) {
        guard let session = DirectRemuxPlayerBridge.makeSession?() else {
            createPlayer(item: item, playbackURL: playbackURL, defaultSpeed: defaultSpeed, generation: generation)
            return
        }
        attemptedRemuxIDs.insert(item.id)
        isUsingRemuxEngine = true
        activeRemuxSession = session
        remuxSessionVersion &+= 1
        isBuffering = true
        bufferingStatusText = "正在解析原画流…"
        isPaused = false
        let clampedDefaultRate = max(0.25, min(4.0, defaultSpeed.isFinite ? defaultSpeed : 1.0))
        playbackSpeed = clampedDefaultRate
        plozzDebugLog("播放", "启用 AetherEngine 原画直解", meta: ["file": item.fileName, "host": item.url.host ?? ""])

        session.onReady = { [weak self, weak session] in
            guard let self, let session, self.playbackGeneration == generation, self.activeRemuxSession === session else { return }
            self.loadErrorMessage = nil
            self.isBuffering = false
            let dur = session.duration
            if dur.isFinite, dur > 0 { self.duration = dur }
            session.setSpeed(self.playbackSpeed)
            session.setVolume(self.userVolume * self.sleepTimerVolumeFactor)
        }
        session.onProgress = { [weak self, weak session] in
            guard let self, let session, self.playbackGeneration == generation, self.activeRemuxSession === session else { return }
            if self.remuxSeekTask == nil && self.pendingRemuxSeekTarget == nil {
                let sec = session.currentTime
                if sec.isFinite {
                    let clamped = max(0, sec)
                    if abs(clamped - self.currentTime) >= 0.2 { self.currentTime = clamped }
                    self.updateActiveSubtitle(at: clamped)
                }
            }
            let dur = session.duration
            if dur.isFinite, dur > 0, abs(dur - self.duration) >= 0.5 { self.duration = dur }
            self.isPaused = session.isPaused
            self.isBuffering = session.isBuffering
        }
        session.onEnded = { [weak self, weak session] in
            guard let self, let session, self.playbackGeneration == generation, self.activeRemuxSession === session else { return }
            self.didReachEnd = true
            self.isPaused = true
        }
        session.onFailure = { [weak self, weak session] message in
            guard let self, let session, self.playbackGeneration == generation, self.activeRemuxSession === session else { return }
            self.isBuffering = false
            self.isPaused = true
            plozzDebugLog("播放", level: "error", "AetherEngine 原画直解失败", meta: ["file": item.fileName, "error": message])
            if let active = self.activeItem,
               active.inferredCategory != .audio,
               (active.cloudProvider == "quark_pan" || active.sourceKind == "quark_pan"),
               active.cloudFileID != nil, active.cloudAccountID != nil,
               !self.attemptedQuarkFallbackIDs.contains(active.id) {
                self.triggerQuarkTranscodeSwitch(force: false)
            } else {
                self.loadErrorMessage = "原画解码失败：\(message)"
            }
        }

        remuxLoadTask?.cancel()
        remuxLoadTask = Task { @MainActor [weak self] in
            await session.load(url: playbackURL, title: item.title, id: item.id, startPosition: item.startPosition)
            guard !Task.isCancelled, let self, self.playbackGeneration == generation else { return }
            session.setSpeed(self.playbackSpeed)
            session.setVolume(self.userVolume * self.sleepTimerVolumeFactor)
        }
        remuxPollTask?.cancel()
        remuxPollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.playbackGeneration == generation, let s = self.activeRemuxSession else { break }
                if self.remuxSeekTask == nil && self.pendingRemuxSeekTarget == nil {
                    let sec = s.currentTime
                    if sec.isFinite {
                        let clamped = max(0, sec)
                        if abs(clamped - self.currentTime) >= 0.2 { self.currentTime = clamped }
                        self.updateActiveSubtitle(at: clamped)
                    }
                }
                let dur = s.duration
                if dur.isFinite, dur > 0, abs(dur - self.duration) >= 0.5 { self.duration = dur }
                if self.isPaused != s.isPaused { self.isPaused = s.isPaused }
                if self.isBuffering != s.isBuffering { self.isBuffering = s.isBuffering }
            }
        }
    }

    private func createPlayer(item: DirectPlaybackItem, playbackURL: URL, defaultSpeed: Double, generation: UInt64) {
        let headers = item.normalizedStreamingHeaders
        var options: [String: Any] = [:]
        if playbackURL.host != "127.0.0.1", !headers.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        let asset = AVURLAsset(url: playbackURL, options: options.isEmpty ? nil : options)
        let playerItem = AVPlayerItem(asset: asset)
        let avPlayer = AVPlayer(playerItem: playerItem)
        avPlayer.volume = userVolume * sleepTimerVolumeFactor
        let clampedDefaultRate = Float(max(0.25, min(4.0, defaultSpeed.isFinite ? defaultSpeed : 1.0)))
        avPlayer.defaultRate = clampedDefaultRate
        self.playbackSpeed = Double(clampedDefaultRate)
        self.player = avPlayer

        let initialSeekTarget = item.startPosition
        let statusObs = playerItem.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let dur = observedItem.duration.seconds
            let playerError = observedItem.error
            let errorDomain = playerError.map { ($0 as NSError).domain } ?? ""
            let errorCode = playerError.map { String(($0 as NSError).code) } ?? ""
            let underlyingError = playerError.flatMap { (($0 as NSError).userInfo[NSUnderlyingErrorKey] as? Error)?.localizedDescription } ?? ""
            let errorDesc = playerError?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                switch status {
                case .readyToPlay:
                    self.loadErrorMessage = nil
                    if self.player?.timeControlStatus != .waitingToPlayAtSpecifiedRate {
                        self.isBuffering = false
                    }
                    if dur.isFinite, dur > 0 {
                        self.duration = dur
                    }
                    if !self.didPerformInitialSeek, initialSeekTarget > 0 {
                        self.didPerformInitialSeek = true
                        let cm = CMTime(seconds: initialSeekTarget, preferredTimescale: 600)
                        self.player?.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                case .failed:
                    self.isBuffering = false
                    let numericCode = Int(errorCode) ?? 0
                    let isFormatError = Self.isFormatUnsupportedError(code: numericCode)
                    let baseMessage = errorDesc ?? "视频加载失败，请检查网络或访问凭证"
                    let codeSuffix = errorDomain.isEmpty ? "" : "（\(errorDomain) \(errorCode)）"
                    if isFormatError && Self.isNonNativeAVPlayerContainer(item.fileName) {
                        self.loadErrorMessage = "当前格式（\(URL(fileURLWithPath: item.fileName).pathExtension.uppercased())）系统播放器不支持直解，可切换在线转码流或使用 Infuse / VLC 播放\(codeSuffix)"
                    } else {
                        self.loadErrorMessage = "\(baseMessage)\(codeSuffix)"
                    }
                    self.isPaused = true
                    plozzDebugLog("播放", level: "error", "播放器加载失败", meta: ["domain": errorDomain, "code": errorCode, "underlying": underlyingError, "description": errorDesc ?? "", "file": item.fileName])
                    if let active = self.activeItem,
                       isFormatError,
                       active.inferredCategory != .audio,
                       DirectRemuxPlayerBridge.makeSession != nil,
                       !self.attemptedRemuxIDs.contains(active.id) {
                        self.load(item: active, recordsStore: self.recordsStore ?? .shared, defaultSpeed: self.playbackSpeed, forceReload: true, preserveQualityState: true)
                    } else if let active = self.activeItem,
                       isFormatError,
                       active.inferredCategory != .audio,
                       (active.cloudProvider == "quark_pan" || active.sourceKind == "quark_pan"),
                       active.cloudFileID != nil, active.cloudAccountID != nil,
                       !self.attemptedQuarkFallbackIDs.contains(active.id) {
                        self.triggerQuarkTranscodeSwitch(force: false)
                    } else if let active = self.activeItem,
                              !isFormatError,
                              active.cloudAccountID != nil,
                              active.cloudProvider != nil,
                              !self.attemptedDirectRefreshIDs.contains(active.id),
                              active.id.split(separator: "::", maxSplits: 1).count == 2 {
                        self.triggerDirectCloudURLRefresh()
                    } else if let active = self.activeItem,
                              active.inferredCategory != .audio,
                              (active.cloudProvider == "quark_pan" || active.sourceKind == "quark_pan"),
                              active.cloudFileID != nil, active.cloudAccountID != nil,
                              !self.attemptedQuarkFallbackIDs.contains(active.id) {
                        self.triggerQuarkTranscodeSwitch(force: false)
                    }
                default:
                    break
                }
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        // Queue is `.main` so we avoid spawning 4 Tasks/sec on MainActor (B072).
        let timeObs = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.playbackGeneration == generation, let currentPlayer = self.player else { return }
                let seconds = time.seconds
                if seconds.isFinite {
                    let clamped = max(0, seconds)
                    if abs(clamped - self.currentTime) >= 0.2 {
                        self.currentTime = clamped
                    }
                    self.updateActiveSubtitle(at: clamped)
                }
                if let dur = currentPlayer.currentItem?.duration.seconds, dur.isFinite, dur > 0,
                   abs(dur - self.duration) >= 0.5 {
                    self.duration = dur
                }
                let paused = (currentPlayer.timeControlStatus == .paused)
                if paused != self.isPaused {
                    self.isPaused = paused
                }
            }
        }

        let endObs = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: playerItem,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.playbackGeneration == generation else { return }
                self.didReachEnd = true
                self.isPaused = true
                SleepTimerController.shared.notifyEpisodeEnded()
            }
        }

        let timeControlObs = avPlayer.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] observedPlayer, _ in
            let state = observedPlayer.timeControlStatus
            let itemStatus = observedPlayer.currentItem?.status ?? .unknown
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                switch state {
                case .waitingToPlayAtSpecifiedRate:
                    if self.loadErrorMessage == nil {
                        self.isBuffering = true
                        self.bufferingStatusText = "正在缓冲…"
                    }
                case .playing:
                    self.isBuffering = false
                    self.isPaused = false
                case .paused:
                    self.isPaused = true
                    if itemStatus == .readyToPlay || itemStatus == .failed {
                        self.isBuffering = false
                    }
                @unknown default:
                    break
                }
            }
        }

        observerBag.store(
            player: avPlayer,
            timeObserver: timeObs,
            endObserver: endObs,
            statusObservation: statusObs,
            timeControlObservation: timeControlObs
        )

        avPlayer.play()
        if clampedDefaultRate != 1.0 {
            avPlayer.rate = clampedDefaultRate
        }
        self.isPaused = false

        // Load audio tracks & chapters cleanly on MainActor async suspension without @unchecked Sendable (Codex #14).
        trackLoaderTask?.cancel()
        trackLoaderTask = Task { @MainActor [weak self] in
            guard let self, self.playbackGeneration == generation else { return }
            if let group = try? await asset.loadMediaSelectionGroup(for: .audible) {
                guard !Task.isCancelled, self.playbackGeneration == generation else { return }
                self.audioTracks = group.options.enumerated().map { idx, opt in
                    AudioTrackOption(
                        id: idx,
                        displayName: opt.displayName,
                        languageCode: opt.extendedLanguageTag
                    )
                }
            }
            if let chapterLocales = try? await asset.load(.availableChapterLocales),
               let firstLocale = chapterLocales.first,
               let groups = try? await asset.loadChapterMetadataGroups(withTitleLocale: firstLocale, containingItemsWithCommonKeys: []) {
                guard !Task.isCancelled, self.playbackGeneration == generation else { return }
                var parsedChapters: [MediaChapterSpan] = []
                parsedChapters.reserveCapacity(groups.count)
                for (idx, group) in groups.enumerated() {
                    let start = group.timeRange.start.seconds
                    let end = group.timeRange.end.seconds
                    var title = "章节 \(idx + 1)"
                    if let titleItem = group.items.first,
                       let loadedTitle = try? await titleItem.load(.stringValue),
                       !loadedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        title = loadedTitle
                    }
                    parsedChapters.append(MediaChapterSpan(title: title, startSeconds: start, endSeconds: end))
                }
                guard !Task.isCancelled, self.playbackGeneration == generation else { return }
                self.chapters = parsedChapters
            }
        }
    }

    private static func buildQuarkStreamItem(
        base: DirectPlaybackItem,
        stream: QuarkPanPlayableStream,
        startPosition: TimeInterval,
        tokens: CloudDriveTokens?
    ) -> DirectPlaybackItem {
        let streamHeaders: [String: String] = {
            if !stream.headers.isEmpty { return stream.headers }
            if let tokens {
                return (try? QuarkPanClient.scopedDownloadHeaders(for: stream.url, tokens: tokens)) ?? [:]
            }
            return [:]
        }()
        let streamExt: String = {
            let urlExt = stream.url.pathExtension.lowercased()
            if urlExt == "m3u8" || stream.format.lowercased().contains("m3u8") || stream.format.lowercased().contains("hls") {
                return "m3u8"
            }
            return "mp4"
        }()
        let baseName = URL(fileURLWithPath: base.fileName).deletingPathExtension().lastPathComponent
        let transcodeName = "\(baseName.isEmpty ? "transcode" : baseName).\(streamExt)"
        return DirectPlaybackItem(
            id: base.id,
            title: base.title,
            fileName: transcodeName,
            url: stream.url,
            startPosition: startPosition,
            httpHeaders: streamHeaders,
            sourceName: base.sourceName,
            sourceKind: base.sourceKind,
            byteSize: stream.sizeBytes > 0 ? stream.sizeBytes : base.byteSize,
            cloudProvider: base.cloudProvider,
            cloudAccountID: base.cloudAccountID,
            cloudFileID: base.cloudFileID
        )
    }

    private func probeQuarkQualitiesInBackground(fileID: String, accountID: String, generation: UInt64) {
        quarkQualityProbeTask?.cancel()
        quarkQualityProbeTask = Task { @MainActor [weak self] in
            guard let tokens = await CloudDriveAccountStore.shared.tokens(for: accountID),
                  let streams = try? await QuarkPanClient().resolveVideoPlayStreams(fid: fileID, tokens: tokens),
                  !Task.isCancelled,
                  let self,
                  self.playbackGeneration == generation else { return }
            self.availableQuarkStreams = streams
        }
    }

    public func switchToQuarkQuality(_ stream: QuarkPanPlayableStream) async {
        guard let base = originalDirectItem ?? activeItem else { return }
        let accountID = base.cloudAccountID
        let tokens: CloudDriveTokens? = if let accountID {
            await CloudDriveAccountStore.shared.tokens(for: accountID)
        } else {
            nil
        }
        selectedQuarkResolution = stream.resolution
        isPlayingDirectOriginal = false
        let nextItem = Self.buildQuarkStreamItem(base: base, stream: stream, startPosition: currentTime, tokens: tokens)
        load(item: nextItem, recordsStore: recordsStore ?? .shared, defaultSpeed: playbackSpeed, forceReload: true, preserveQualityState: true)
    }

    public func switchToOriginalDirectStream() {
        guard let original = originalDirectItem else { return }
        attemptedRemuxIDs.remove(original.id)
        selectedQuarkResolution = nil
        isPlayingDirectOriginal = true
        let resumeOriginal = DirectPlaybackItem(
            id: original.id,
            title: original.title,
            fileName: original.fileName,
            url: original.url,
            startPosition: currentTime,
            httpHeaders: original.httpHeaders,
            sourceName: original.sourceName,
            sourceKind: original.sourceKind,
            byteSize: original.byteSize,
            cloudProvider: original.cloudProvider,
            cloudAccountID: original.cloudAccountID,
            cloudFileID: original.cloudFileID
        )
        load(item: resumeOriginal, recordsStore: recordsStore ?? .shared, defaultSpeed: playbackSpeed, forceReload: true, preserveQualityState: true)
    }

    public func switchToQuarkTranscodeStream() async {
        await performQuarkTranscodeSwitch(force: true)
    }

    private func triggerQuarkTranscodeSwitch(force: Bool) {
        transcodeSwitchTask?.cancel()
        transcodeSwitchTask = Task { @MainActor [weak self] in
            await self?.performQuarkTranscodeSwitch(force: force)
        }
    }

    private func performQuarkTranscodeSwitch(force: Bool) async {
        let generation = playbackGeneration
        guard let item = activeItem,
              item.inferredCategory != .audio,
              (item.cloudProvider == "quark_pan" || item.sourceKind == "quark_pan"),
              let fileID = item.cloudFileID, let accountID = item.cloudAccountID else { return }
        if !force {
            guard attemptedQuarkFallbackIDs.insert(item.id).inserted else { return }
        } else {
            attemptedQuarkFallbackIDs.insert(item.id)
        }
        isBuffering = true
        bufferingStatusText = "正在获取夸克转码流…"
        guard let tokens = await CloudDriveAccountStore.shared.tokens(for: accountID) else { return }
        guard !Task.isCancelled, self.playbackGeneration == generation else { return }
        do {
            let streams = try await QuarkPanClient().resolveVideoPlayStreams(fid: fileID, tokens: tokens)
            guard !Task.isCancelled, self.playbackGeneration == generation else { return }
            guard let stream = streams.first else { throw MediaTransportError.protocolViolation(reason: "Quark Pan transcode stream missing") }
            availableQuarkStreams = streams
            selectedQuarkResolution = stream.resolution
            isPlayingDirectOriginal = false
            let fallbackItem = Self.buildQuarkStreamItem(base: originalDirectItem ?? item, stream: stream, startPosition: currentTime, tokens: tokens)
            load(item: fallbackItem, recordsStore: recordsStore ?? .shared, defaultSpeed: playbackSpeed, forceReload: true, preserveQualityState: true)
        } catch {
            guard !Task.isCancelled, self.playbackGeneration == generation else { return }
            isBuffering = false
            loadErrorMessage = "在线转码流切换失败：\(error.localizedDescription)"
            plozzDebugLog("播放", level: "error", "夸克在线转码流切换失败", meta: ["file": item.fileName, "error": error.localizedDescription])
        }
    }

    private func triggerDirectCloudURLRefresh() {
        directRefreshTask?.cancel()
        directRefreshTask = Task { @MainActor [weak self] in
            await self?.performDirectCloudURLRefresh()
        }
    }

    private func performDirectCloudURLRefresh() async {
        let generation = playbackGeneration
        guard let item = activeItem,
              let accountID = item.cloudAccountID,
              let providerRaw = item.cloudProvider,
              let provider = CloudDriveProvider(rawValue: providerRaw),
              let account = await CloudDriveAccountStore.shared.account(id: accountID) else {
            return
        }
        let parts = item.id.split(separator: "::", maxSplits: 1)
        guard parts.count == 2 else { return }
        let relativePath = String(parts[1])
        guard attemptedDirectRefreshIDs.insert(item.id).inserted else { return }
        guard !Task.isCancelled, self.playbackGeneration == generation else { return }

        do {
            let client = CloudDriveClientFactory.makeClient(for: provider)
            let fs = CloudDriveMediaFileSystem(account: account, client: client)
            let desc = try await fs.resolveDownload(relativePath: relativePath)
            guard !Task.isCancelled, self.playbackGeneration == generation else { return }
            let latestTokens = await CloudDriveAccountStore.shared.tokens(for: accountID)
            var headers = desc.headers
            if provider == .quarkPan, let latestTokens,
               let quarkHeaders = try? QuarkPanClient.scopedDownloadHeaders(for: desc.url, tokens: latestTokens) {
                for (k, v) in quarkHeaders where k.caseInsensitiveCompare("Cookie") != .orderedSame {
                    headers[k] = v
                }
            }
            let refreshedItem = DirectPlaybackItem(
                id: item.id,
                title: item.title,
                fileName: item.fileName,
                url: desc.url,
                startPosition: currentTime,
                httpHeaders: headers,
                sourceName: item.sourceName,
                sourceKind: item.sourceKind,
                byteSize: desc.byteSize > 0 ? desc.byteSize : item.byteSize,
                cloudProvider: item.cloudProvider,
                cloudAccountID: item.cloudAccountID,
                cloudFileID: item.cloudFileID
            )
            plozzDebugLog("播放", "直链过期自动刷新成功", meta: ["provider": provider.rawValue, "file": item.fileName])
            load(item: refreshedItem, recordsStore: recordsStore ?? .shared, defaultSpeed: playbackSpeed, forceReload: true)
        } catch {
            guard !Task.isCancelled, self.playbackGeneration == generation else { return }
            if item.inferredCategory != .audio,
               (item.cloudProvider == "quark_pan" || item.sourceKind == "quark_pan"),
               item.cloudFileID != nil,
               !attemptedQuarkFallbackIDs.contains(item.id) {
                triggerQuarkTranscodeSwitch(force: false)
            }
        }
    }

    public func retryCurrentItem() {
        guard let item = activeItem else { return }
        attemptedDirectRefreshIDs.remove(item.id)
        attemptedQuarkFallbackIDs.remove(item.id)
        attemptedRemuxIDs.remove(item.id)
        let resumeItem = currentTime > 0 ? DirectPlaybackItem(
            id: item.id,
            title: item.title,
            fileName: item.fileName,
            url: item.url,
            startPosition: currentTime,
            httpHeaders: item.httpHeaders,
            sourceName: item.sourceName,
            sourceKind: item.sourceKind,
            byteSize: item.byteSize,
            cloudProvider: item.cloudProvider,
            cloudAccountID: item.cloudAccountID,
            cloudFileID: item.cloudFileID
        ) : item
        load(
            item: resumeItem,
            recordsStore: recordsStore ?? .shared,
            defaultSpeed: playbackSpeed,
            forceReload: true
        )
    }

    public func togglePlayPause() {
        if let remux = activeRemuxSession {
            if remux.isPaused {
                if didReachEnd, duration > 0, currentTime >= duration - 1.0 {
                    seek(to: 0)
                }
                remux.play()
                remux.setSpeed(playbackSpeed)
                isPaused = false
            } else {
                remux.pause()
                isPaused = true
            }
            return
        }
        guard let player else { return }
        if player.timeControlStatus == .paused {
            if didReachEnd, duration > 0, currentTime >= duration - 1.0 {
                seek(to: 0)
            }
            player.play()
            if playbackSpeed != 1.0 {
                player.rate = Float(playbackSpeed)
            }
            isPaused = false
        } else {
            player.pause()
            isPaused = true
        }
    }

    public func pause() {
        activeRemuxSession?.pause()
        player?.pause()
        isPaused = true
    }

    public func seek(to seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        let upper = duration > 0 ? duration : .greatestFiniteMagnitude
        let target = max(0, min(upper, seconds))
        if let remux = activeRemuxSession {
            currentTime = target
            if duration > 0, target < duration - 1.0 { didReachEnd = false }
            updateActiveSubtitle(at: target)
            pendingRemuxSeekTarget = target
            guard remuxSeekTask == nil else { return }
            let generation = playbackGeneration
            remuxSeekTask = Task { @MainActor [weak self, weak remux] in
                guard let self, let remux else { return }
                defer {
                    if self.playbackGeneration == generation {
                        self.remuxSeekTask = nil
                    }
                }
                while let nextTarget = self.pendingRemuxSeekTarget,
                      !Task.isCancelled,
                      self.playbackGeneration == generation,
                      self.activeRemuxSession === remux {
                    self.pendingRemuxSeekTarget = nil
                    await remux.seek(to: nextTarget)
                }
            }
            return
        }
        guard let player else { return }
        let cm = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = target
        if duration > 0, target < duration - 1.0 {
            didReachEnd = false
        }
        updateActiveSubtitle(at: target)
    }

    public func seek(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    public func setPlaybackSpeed(_ speed: Double) {
        guard speed.isFinite else { return }
        let clampedRate = Float(max(0.25, min(4.0, speed)))
        playbackSpeed = Double(clampedRate)
        if let remux = activeRemuxSession {
            remux.setSpeed(Double(clampedRate))
            return
        }
        guard let player else { return }
        player.defaultRate = clampedRate
        if player.timeControlStatus != .paused {
            player.rate = clampedRate
        }
    }

    public func setUserVolume(_ volume: Float) {
        userVolume = max(0, min(1, volume))
        let effective = userVolume * sleepTimerVolumeFactor
        activeRemuxSession?.setVolume(effective)
        player?.volume = effective
    }

    public func applySleepTimerVolumeFactor(_ factor: Float) {
        sleepTimerVolumeFactor = max(0, min(1, factor))
        let effective = userVolume * sleepTimerVolumeFactor
        activeRemuxSession?.setVolume(effective)
        player?.volume = effective
    }

    public func selectAudioTrack(at index: Int) {
        guard let playerItem = player?.currentItem else { return }
        let generation = playbackGeneration
        audioTrackSelectionGeneration &+= 1
        let selectionToken = audioTrackSelectionGeneration
        Task { @MainActor [weak self] in
            guard let group = try? await playerItem.asset.loadMediaSelectionGroup(for: .audible) else { return }
            guard let self,
                  self.playbackGeneration == generation,
                  self.audioTrackSelectionGeneration == selectionToken,
                  self.player?.currentItem === playerItem,
                  group.options.indices.contains(index) else { return }
            playerItem.select(group.options[index], in: group)
            self.selectedAudioTrackIndex = index
        }
    }

    /// Loads external `.srt` or `.vtt` subtitle cues asynchronously off MainActor (Codex #2).
    public func loadExternalSubtitleAsync(from url: URL) {
        let generation = playbackGeneration
        subtitleLoaderTask?.cancel()
        subtitleLoaderTask = Task { [weak self] in
            let parsed: [ExternalSubtitleCue] = await Task.detached(priority: .userInitiated) {
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                return (try? ExternalSubtitleParser.parse(url: url)) ?? []
            }.value
            guard !Task.isCancelled else { return }
            let cacheMediaID = await MainActor.run { [weak self] () -> String? in
                guard let self, self.playbackGeneration == generation else { return nil }
                return self.activeItem?.id
            }
            if let cacheMediaID, !parsed.isEmpty {
                await PlozzSubtitleDiskCache.shared.save(
                    mediaID: cacheMediaID,
                    subtitleName: url.lastPathComponent,
                    cues: parsed
                )
            }
            await MainActor.run { [weak self] in
                guard let self, self.playbackGeneration == generation, !parsed.isEmpty else { return }
                self.externalSubtitles = parsed
                self.externalSubtitleName = url.lastPathComponent
                self.updateActiveSubtitle(at: self.currentTime)
            }
        }
    }

    /// Synchronous external subtitle loader retained for backwards compatibility.
    @discardableResult
    public func loadExternalSubtitle(from url: URL) -> Bool {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard let cues = try? ExternalSubtitleParser.parse(url: url), !cues.isEmpty else {
            return false
        }
        externalSubtitles = cues
        externalSubtitleName = url.lastPathComponent
        updateActiveSubtitle(at: currentTime)
        return true
    }

    public func clearExternalSubtitle() {
        subtitleLoaderTask?.cancel()
        subtitleLoaderTask = nil
        externalSubtitles = []
        externalSubtitleName = nil
        activeSubtitleText = nil
    }

    public func requestPictureInPicture() {
        guard isPiPSupported else { return }
        isPiPRequested = true
    }

    public func teardown(saveHistory: Bool = true) {
        playbackGeneration &+= 1
        playbackSetupTask?.cancel()
        playbackSetupTask = nil
        transcodeSwitchTask?.cancel()
        transcodeSwitchTask = nil
        directRefreshTask?.cancel()
        directRefreshTask = nil
        quarkQualityProbeTask?.cancel()
        quarkQualityProbeTask = nil
        remuxLoadTask?.cancel()
        remuxLoadTask = nil
        remuxPollTask?.cancel()
        remuxPollTask = nil
        remuxSeekTask?.cancel()
        remuxSeekTask = nil
        pendingRemuxSeekTarget = nil
        trackLoaderTask?.cancel()
        trackLoaderTask = nil
        subtitleLoaderTask?.cancel()
        subtitleLoaderTask = nil

        let finalSeconds: TimeInterval = {
            if let remux = activeRemuxSession, remux.currentTime.isFinite, remux.currentTime >= 0 {
                return remux.currentTime
            }
            if let live = player?.currentTime().seconds, live.isFinite, live >= 0 {
                return live
            }
            return currentTime.isFinite ? max(0, currentTime) : (activeItem?.startPosition ?? 0)
        }()
        let finalDuration: TimeInterval = {
            if let remux = activeRemuxSession, remux.duration.isFinite, remux.duration > 0 {
                return remux.duration
            }
            if let liveDur = player?.currentItem?.duration.seconds, liveDur.isFinite, liveDur > 0 {
                return liveDur
            }
            return duration.isFinite ? max(0, duration) : 0
        }()

        observerBag.clear()
        activeRemuxSession?.stop()
        activeRemuxSession = nil
        isUsingRemuxEngine = false
        player?.pause()
        player = nil
        isPiPRequested = false

        if let scoped = securityScopedURL {
            scoped.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
        }

        // Only save history when playback actually loaded without fatal failure (Codex #9).
        if saveHistory, loadErrorMessage == nil, let item = activeItem {
            let historyItem = persistentHistoryItem ?? item
            if historyItem.url.host != "127.0.0.1" {
                let store = recordsStore ?? PersonalMediaRecordsStore.shared
                store.upsertHistory(
                    WatchHistoryEntry(
                        id: item.id,
                        title: item.title,
                        fileName: item.fileName,
                        sourceName: item.sourceName,
                        sourceKind: item.sourceKind,
                        category: item.inferredCategory,
                        byteSize: item.byteSize,
                        positionSeconds: finalSeconds,
                        durationSeconds: finalDuration,
                        mediaURLString: historyItem.url.absoluteString,
                        httpHeaders: historyItem.httpHeaders.isEmpty ? nil : historyItem.httpHeaders
                    )
                )
            }
        }
        activeItem = nil
        persistentHistoryItem = nil
        duration = 0
        activeSubtitleText = nil
        chapters = []
    }

    private func updateActiveSubtitle(at time: TimeInterval) {
        guard !externalSubtitles.isEmpty else {
            if activeSubtitleText != nil { activeSubtitleText = nil }
            return
        }
        let cue = ExternalSubtitleParser.activeCue(in: externalSubtitles, at: time)
        let nextText = cue?.text
        if nextText != activeSubtitleText {
            activeSubtitleText = nextText
        }
    }
}

#if canImport(UIKit) && canImport(AVKit)
private struct DirectAVPlayerContainerView: UIViewControllerRepresentable {
    let player: AVPlayer
    let aspectRatioMode: PlayerAspectRatioMode
    let autoEnterPiP: Bool
    @Binding var isPiPRequested: Bool

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        #if os(iOS)
        controller.canStartPictureInPictureAutomaticallyFromInline = autoEnterPiP
        #endif
        controller.videoGravity = gravity(for: aspectRatioMode)
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
        #if os(iOS)
        uiViewController.canStartPictureInPictureAutomaticallyFromInline = autoEnterPiP
        #endif
        uiViewController.videoGravity = gravity(for: aspectRatioMode)
        if isPiPRequested {
            DispatchQueue.main.async {
                isPiPRequested = false
            }
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        // Release player reference explicitly on dismantle to avoid AVPlayer/PiP retain leaks (B074).
        uiViewController.player = nil
    }

    private func gravity(for mode: PlayerAspectRatioMode) -> AVLayerVideoGravity {
        switch mode {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        case .ratio16x9, .ratio21x9: return .resize
        }
    }
}

private struct DirectRemuxPlayerContainerView: UIViewRepresentable {
    let session: any DirectRemuxPlaybackSession
    let aspectRatioMode: PlayerAspectRatioMode

    func makeUIView(context: Context) -> UIView {
        let host = UIView()
        host.backgroundColor = .black
        let videoView = session.makeVideoOutputView()
        videoView.translatesAutoresizingMaskIntoConstraints = false
        videoView.contentMode = contentMode(for: aspectRatioMode)
        host.addSubview(videoView)
        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            videoView.topAnchor.constraint(equalTo: host.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: host.bottomAnchor)
        ])
        return host
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let targetMode = contentMode(for: aspectRatioMode)
        uiView.subviews.first?.contentMode = targetMode
    }

    private func contentMode(for mode: PlayerAspectRatioMode) -> UIView.ContentMode {
        switch mode {
        case .fit: return .scaleAspectFit
        case .fill: return .scaleAspectFill
        case .ratio16x9, .ratio21x9: return .scaleToFill
        }
    }
}
#endif

/// Built-in direct media player sheet (P15 / P071) with Quark/Baidu header forwarding,
/// picture adjustments, subtitle styling, chapter scrubber, danmaku quick panel, Up Next queue,
/// A-B loop, sleep timer, intro/outro skip, and clean modular subviews for Xcode 26.3 fast type-checking.
public struct DirectMediaPlayerSheet: View {
    public let item: DirectPlaybackItem
    public let playlist: [DirectPlaybackItem]
    public let initialSubtitleURL: URL?

    @ObservedObject private var prefs = PersonalMediaPreferencesStore.shared
    @ObservedObject private var recordsStore: PersonalMediaRecordsStore
    @ObservedObject private var pictureStore = VideoPictureAdjustmentsStore.shared
    @ObservedObject private var subtitleStudio = SubtitleAppearanceStudio.shared
    @ObservedObject private var pipStore = PiPAutoBehaviorStore.shared
    @ObservedObject private var danmakuStore = DanmakuSettingsStore.shared
    @ObservedObject private var upNextStore = UpNextQueueStore.shared

    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = DirectMediaPlayerController()

    @State private var currentItem: DirectPlaybackItem
    @State private var aspectRatioMode: PlayerAspectRatioMode = .fit
    @State private var showingQuickSettings = false
    @State private var showingDanmakuPanel = false
    @State private var showingSubtitleImporter = false
    @State private var showingUpNextQueue = false
    @State private var nextEpisodeCountdown: Int?
    @State private var nextEpisodeTask: Task<Void, Never>?
    @State private var cancelledAutoNextForID: String?
    @State private var sleepTimerHookOwnerID = UUID()
    @State private var isScrubbingRemux = false
    @State private var scrubPreviewTime: TimeInterval = 0

    public init(
        item: DirectPlaybackItem,
        playlist: [DirectPlaybackItem] = [],
        recordsStore: PersonalMediaRecordsStore = .shared,
        initialSubtitleURL: URL? = nil
    ) {
        self.item = item
        self.playlist = playlist
        self.recordsStore = recordsStore
        self.initialSubtitleURL = initialSubtitleURL
        _currentItem = State(initialValue: item)
    }

    private var nextPlaylistItem: DirectPlaybackItem? {
        guard let idx = playlist.firstIndex(where: { $0.id == currentItem.id }),
              playlist.indices.contains(idx + 1) else { return nil }
        return playlist[idx + 1]
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            videoSurfaceLayer
            externalSubtitleLayer
            enhancementOverlayLayer
            if ((controller.player == nil && !controller.isUsingRemuxEngine) || controller.isBuffering) && controller.loadErrorMessage == nil {
                bufferingOverlay
            }
            topLeadingButtonsBar
            if controller.isUsingRemuxEngine, controller.loadErrorMessage == nil {
                remuxTransportBar
            }
            if let errorMessage = controller.loadErrorMessage {
                playbackErrorOverlay(message: errorMessage)
            }
            if let countdown = nextEpisodeCountdown, let upcoming = nextPlaylistItem {
                nextEpisodeToast(countdown: countdown, upcoming: upcoming)
            }
        }
        #if os(iOS)
        .background {
            DirectPlayerOrientationAttachment()
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        .statusBarHidden()
        #endif
        .task(id: currentItem.id) {
            bindSleepTimerHooks()
            if !playlist.isEmpty, upNextStore.items.isEmpty {
                let startIdx = playlist.firstIndex(where: { $0.id == currentItem.id }) ?? 0
                upNextStore.setQueue(playlist, startingAt: startIdx)
            }
            controller.load(
                item: currentItem,
                recordsStore: recordsStore,
                defaultSpeed: prefs.playback.defaultPlaybackSpeed
            )
            if let subURL = initialSubtitleURL, currentItem.id == item.id {
                controller.loadExternalSubtitleAsync(from: subURL)
            }
        }
        .onChange(of: controller.chapters) { _, newChapters in
            if !newChapters.isEmpty {
                _ = IntroOutroSkipEngine.shared.detectFromChapters(newChapters, seriesID: currentItem.id)
            }
        }
        .onChange(of: controller.didReachEnd) { _, ended in
            if ended, prefs.playback.autoContinueNextEpisode, nextPlaylistItem != nil {
                startNextEpisodeCountdownIfNeeded()
            }
        }
        .onDisappear {
            nextEpisodeTask?.cancel()
            SleepTimerController.shared.unregisterHooks(ownerID: sleepTimerHookOwnerID)
            controller.teardown(saveHistory: true)
        }
        .sheet(isPresented: $showingQuickSettings) {
            DirectPlayerQuickSettingsSheet(
                controller: controller,
                prefs: prefs,
                pictureStore: pictureStore,
                subtitleStudio: subtitleStudio,
                danmakuStore: danmakuStore,
                currentItem: currentItem,
                aspectRatioMode: $aspectRatioMode,
                onRequestSubtitleImport: {
                    showingQuickSettings = false
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        showingSubtitleImporter = true
                    }
                },
                onOpenUpNext: {
                    showingQuickSettings = false
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        showingUpNextQueue = true
                    }
                },
                onOpenDanmakuPanel: {
                    showingQuickSettings = false
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 250_000_000)
                        showingDanmakuPanel = true
                    }
                }
            )
        }
        .sheet(isPresented: $showingUpNextQueue) {
            UpNextQueueSheetView(store: upNextStore) { selected in
                advanceToNextEpisode(selected)
            }
        }
        .sheet(isPresented: $showingDanmakuPanel) {
            NavigationStack {
                DanmakuQuickPanelView(
                    store: danmakuStore,
                    currentTime: controller.currentTime,
                    mediaKey: currentItem.id,
                    onSeek: { target in
                        controller.seek(to: target)
                    },
                    onDismiss: {
                        showingDanmakuPanel = false
                    }
                )
                .padding()
                .navigationTitle("弹幕快捷面板")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
            }
        }
        #if os(iOS)
        .fileImporter(
            isPresented: $showingSubtitleImporter,
            allowedContentTypes: [.plainText, .data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let first = urls.first {
                controller.loadExternalSubtitleAsync(from: first)
            }
        }
        #endif
    }

    // MARK: - Modular Subviews

    @ViewBuilder
    private var videoSurfaceLayer: some View {
        let adj = pictureStore.adjustments
        #if canImport(UIKit) && canImport(AVKit)
        if controller.isUsingRemuxEngine, let session = controller.activeRemuxSession {
            DirectRemuxPlayerContainerView(session: session, aspectRatioMode: aspectRatioMode)
                .id(controller.remuxSessionVersion)
                .brightness(adj.brightness)
                .contrast(adj.contrast)
                .saturation(adj.saturation)
                .ignoresSafeArea()
        } else if let player = controller.player {
            ZStack {
                DirectAVPlayerContainerView(
                    player: player,
                    aspectRatioMode: aspectRatioMode,
                    autoEnterPiP: prefs.playback.autoEnterPiP && pipStore.config.shouldAutoEnterPiP,
                    isPiPRequested: $controller.isPiPRequested
                )
                .brightness(adj.brightness)
                .contrast(adj.contrast)
                .saturation(adj.saturation)
                .ignoresSafeArea()
                if currentItem.inferredCategory == .audio { audioNowPlayingCard }
            }
        } else {
            loadingIndicator
        }
        #elseif canImport(AVKit)
        if let player = controller.player {
            ZStack {
                VideoPlayer(player: player)
                    .brightness(adj.brightness)
                    .contrast(adj.contrast)
                    .saturation(adj.saturation)
                    .ignoresSafeArea()
                if currentItem.inferredCategory == .audio { audioNowPlayingCard }
            }
        } else {
            loadingIndicator
        }
        #else
        ContentUnavailableView("当前平台不支持内置视频播放", systemImage: "play.slash")
            .foregroundStyle(.white)
        #endif
    }

    private var audioNowPlayingCard: some View {
        VStack(spacing: 18) {
            Image(systemName: "waveform")
                .font(.system(size: 40, weight: .medium))
                .foregroundStyle(.cyan)
                .overlay(alignment: .center) {
                    Image(systemName: "opticaldisc")
                        .font(.system(size: 78, weight: .ultraLight))
                        .foregroundStyle(.white.opacity(0.18))
                }
                .frame(width: 100, height: 100)
            Text(currentItem.title)
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Text(currentItem.sourceName)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.65))
            let ext = URL(fileURLWithPath: currentItem.fileName).pathExtension.uppercased()
            if !ext.isEmpty {
                Text(ext)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.8))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.12), in: Capsule())
            }
        }
        .padding(34)
        .frame(maxWidth: 420)
        .background(.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private var externalSubtitleLayer: some View {
        if let subtitleText = controller.activeSubtitleText {
            let style = subtitleStudio.config
            VStack {
                Spacer()
                Text(subtitleText)
                    .font(.system(size: style.fontSize, weight: style.fontWeight.fontWeight))
                    .foregroundStyle(style.textColor.swiftUIColor)
                    .multilineTextAlignment(.center)
                    .shadow(
                        color: style.outlineEnabled ? .black.opacity(0.9) : .clear,
                        radius: style.outlineEnabled ? 2 : 0,
                        x: 0,
                        y: 1
                    )
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(
                        Color.black.opacity(style.backgroundOpacity),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .padding(.horizontal, 24)
                    .padding(.bottom, style.bottomOffset)
            }
            .allowsHitTesting(false)
        }
    }

    private var enhancementOverlayLayer: some View {
        PlayerEnhancementOverlay(
            mediaID: currentItem.id,
            mediaTitle: currentItem.title,
            currentTime: controller.currentTime,
            isPaused: controller.isPaused,
            onSetPlaybackSpeed: { speed in
                controller.setPlaybackSpeed(speed)
            },
            duration: controller.duration,
            onSeekBy: { delta in
                controller.seek(by: delta)
            },
            onSeekTo: { target in
                controller.seek(to: target)
            },
            onTogglePlayPause: {
                controller.togglePlayPause()
            },
            onAspectRatioChange: { mode in
                aspectRatioMode = mode
            },
            onVolumeChange: { vol in
                controller.setUserVolume(vol)
            }
        )
    }

    private var topLeadingButtonsBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(8)
                    .background(.black.opacity(0.45), in: Circle())
            }
            #if os(iOS)
            .buttonStyle(.plain)
            #endif
            .accessibilityLabel("关闭播放器")

            Button {
                showingQuickSettings = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(10)
                    .background(.black.opacity(0.45), in: Circle())
            }
            #if os(iOS)
            .buttonStyle(.plain)
            #endif
            .accessibilityLabel("播放选项")

            #if os(iOS)
            Button {
                togglePlayerOrientation()
            } label: {
                Image(systemName: "rotate.right")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(10)
                    .background(.black.opacity(0.45), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("切换横竖屏")
            #endif

            if currentItem.inferredCategory != .audio,
               (currentItem.cloudProvider == "quark_pan" || currentItem.sourceKind == "quark_pan") {
                Button {
                    showingQuickSettings = true
                } label: {
                    Text(controller.isPlayingDirectOriginal ? "原画" : QuarkPanClient.resolutionDisplayName(controller.selectedQuarkResolution ?? "normal"))
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.45), in: Capsule())
                }
                #if os(iOS)
                .buttonStyle(.plain)
                #endif
                .accessibilityLabel("切换清晰度")
            }
        }
        .padding(.leading, 16)
        .padding(.top, 16)
    }

    #if os(iOS)
    private func togglePlayerOrientation() {
        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        let target: UIInterfaceOrientationMask = scene.effectiveGeometry.interfaceOrientation.isLandscape ? .portrait : .landscapeRight
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
            plozzDebugLog("播放", level: "error", "手动切换横竖屏失败", meta: ["error": error.localizedDescription])
        }
    }
    #endif

    private func playbackErrorOverlay(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.largeTitle)
                .foregroundStyle(.yellow)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button("重试播放") {
                controller.retryCurrentItem()
            }
            .plozzActionButton()
            if (currentItem.cloudProvider == "quark_pan" || currentItem.sourceKind == "quark_pan"),
               currentItem.cloudFileID != nil,
               currentItem.cloudAccountID != nil {
                Button("切换在线转码流") {
                    Task { await controller.switchToQuarkTranscodeStream() }
                }
                .buttonStyle(.bordered)
                .tint(.cyan)
                .foregroundStyle(.white)
            }
            #if os(iOS)
            if let scheme = currentItem.url.scheme?.lowercased(), ["http", "https"].contains(scheme) {
                HStack(spacing: 10) {
                    Button("用 Infuse 打开") {
                        openInExternalPlayer(scheme: "infuse")
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .foregroundStyle(.white)

                    Button("用 VLC 打开") {
                        openInExternalPlayer(scheme: "vlc")
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                    .foregroundStyle(.white)
                }
            }
            #endif
        }
        .padding(24)
        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    #if os(iOS)
    private func openInExternalPlayer(scheme: String) {
        let queryValueAllowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#?"))
        guard let encoded = currentItem.url.absoluteString.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) else { return }
        let targetString: String
        if scheme == "infuse" {
            targetString = "infuse://x-callback-url/play?url=\(encoded)"
        } else {
            targetString = "vlc-x-callback://x-callback-url/stream?url=\(encoded)"
        }
        if let targetURL = URL(string: targetString) {
            UIApplication.shared.open(targetURL)
        }
    }
    #endif

    private func nextEpisodeToast(countdown: Int, upcoming: DirectPlaybackItem) -> some View {
        VStack {
            Spacer()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(countdown) 秒后播放下一集")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(upcoming.title)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Spacer()
                Button("取消") {
                    cancelNextEpisodeCountdown()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.8))

                Button("立即播放") {
                    advanceToNextEpisode(upcoming)
                }
                .font(.caption.weight(.bold))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(ThemePalette.brandBlue, in: Capsule())
                .foregroundStyle(.white)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 20)
            .padding(.bottom, 26)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var remuxTransportBar: some View {
        VStack {
            Spacer()
            HStack(spacing: 12) {
                Button {
                    controller.togglePlayPause()
                } label: {
                    Image(systemName: controller.isPaused ? "play.fill" : "pause.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                }
                #if os(iOS)
                .buttonStyle(.plain)
                #endif

                Button {
                    controller.seek(by: -15)
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                }
                #if os(iOS)
                .buttonStyle(.plain)
                #endif

                Text(Self.formatTime(isScrubbingRemux ? scrubPreviewTime : controller.currentTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.9))

                Slider(
                    value: Binding(
                        get: {
                            let raw = isScrubbingRemux ? scrubPreviewTime : controller.currentTime
                            return controller.duration > 0 ? min(max(0, raw), controller.duration) : 0
                        },
                        set: { newValue in
                            scrubPreviewTime = newValue
                        }
                    ),
                    in: 0...max(1, controller.duration),
                    onEditingChanged: { editing in
                        if editing {
                            scrubPreviewTime = controller.currentTime
                            isScrubbingRemux = true
                        } else {
                            let target = scrubPreviewTime
                            isScrubbingRemux = false
                            controller.seek(to: target)
                        }
                    }
                )
                .tint(.white)

                Text(Self.formatTime(controller.duration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))

                Button {
                    controller.seek(by: 15)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.9))
                }
                #if os(iOS)
                .buttonStyle(.plain)
                #endif
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
        }
    }

    private static func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private var bufferingOverlay: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.large)
                .tint(.white)
            Text(controller.bufferingStatusText)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
        .background(.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }

    private var loadingIndicator: some View {
        Color.black.ignoresSafeArea()
    }

    private func bindSleepTimerHooks() {
        SleepTimerController.shared.registerHooks(
            ownerID: sleepTimerHookOwnerID,
            onVolumeFactorChange: { [weak controller] factor in
                controller?.applySleepTimerVolumeFactor(factor)
            },
            onTimerExpired: { [weak controller] in
                controller?.pause()
            }
        )
    }

    private func startNextEpisodeCountdownIfNeeded() {
        guard cancelledAutoNextForID != currentItem.id,
              let upcoming = nextPlaylistItem,
              nextEpisodeCountdown == nil else { return }
        nextEpisodeCountdown = 5
        nextEpisodeTask?.cancel()
        nextEpisodeTask = Task { @MainActor in
            for remaining in stride(from: 5, through: 1, by: -1) {
                nextEpisodeCountdown = remaining
                do {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
            }
            advanceToNextEpisode(upcoming)
        }
    }

    private func cancelNextEpisodeCountdown() {
        nextEpisodeTask?.cancel()
        nextEpisodeTask = nil
        cancelledAutoNextForID = currentItem.id
        nextEpisodeCountdown = nil
    }

    private func advanceToNextEpisode(_ next: DirectPlaybackItem) {
        nextEpisodeTask?.cancel()
        nextEpisodeTask = nil
        nextEpisodeCountdown = nil
        currentItem = next
    }
}

#if os(iOS)
private struct DirectPlayerOrientationAttachment: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> OrientationController {
        OrientationController()
    }

    func updateUIViewController(_ uiViewController: OrientationController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: OrientationController, coordinator: ()) {
        uiViewController.releaseOrientation()
    }

    final class OrientationController: UIViewController {
        private var didAcquire = false
        private weak var trackedWindow: UIWindow?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            trackedWindow = view.window
            if !didAcquire {
                didAcquire = true
                PlozzPlaybackOrientationLock.acquire()
            }
            view.window?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            parent?.setNeedsUpdateOfSupportedInterfaceOrientations()
            setNeedsUpdateOfSupportedInterfaceOrientations()
            view.window?.windowScene?.requestGeometryUpdate(.iOS(interfaceOrientations: .allButUpsideDown)) { _ in }
        }

        func releaseOrientation() {
            guard didAcquire else { return }
            didAcquire = false
            PlozzPlaybackOrientationLock.release()
            let window = trackedWindow ?? viewIfLoaded?.window
            window?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            if !PlozzPlaybackOrientationLock.isUnlocked,
               let window,
               let scene = window.windowScene,
               window.traitCollection.userInterfaceIdiom == .phone,
               min(window.bounds.width, window.bounds.height) < 600,
               scene.effectiveGeometry.interfaceOrientation.isLandscape {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
        }
    }
}
#endif

/// Extracted quick settings sheet preventing SwiftUI expression type-check timeouts (Codex #10).
private struct DirectPlayerQuickSettingsSheet: View {
    @ObservedObject var controller: DirectMediaPlayerController
    @ObservedObject var prefs: PersonalMediaPreferencesStore
    @ObservedObject var pictureStore: VideoPictureAdjustmentsStore
    @ObservedObject var subtitleStudio: SubtitleAppearanceStudio
    @ObservedObject var danmakuStore: DanmakuSettingsStore
    let currentItem: DirectPlaybackItem
    @Binding var aspectRatioMode: PlayerAspectRatioMode
    let onRequestSubtitleImport: () -> Void
    let onOpenUpNext: () -> Void
    let onOpenDanmakuPanel: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.themePalette) private var palette

    var body: some View {
        NavigationStack {
            List {
                quarkQualitySection
                speedSection
                aspectRatioSection
                chapterSection
                pictureSection
                danmakuQuickSection
                audioTrackSection
                subtitleSection
                queueAndPiPSection
            }
            .navigationTitle("播放选项")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private var quarkQualitySection: some View {
        if currentItem.inferredCategory != .audio,
           (currentItem.cloudProvider == "quark_pan" || currentItem.sourceKind == "quark_pan"),
           !controller.availableQuarkStreams.isEmpty {
            Section("清晰度（夸克）") {
                Button {
                    controller.switchToOriginalDirectStream()
                    dismiss()
                } label: {
                    HStack {
                        Text("原画直链")
                            .foregroundStyle(.primary)
                        Spacer()
                        if controller.isPlayingDirectOriginal {
                            Image(systemName: "checkmark").foregroundStyle(palette.accent)
                        }
                    }
                }
                ForEach(controller.availableQuarkStreams, id: \.self) { stream in
                    let isSelected = !controller.isPlayingDirectOriginal
                        && controller.selectedQuarkResolution?.caseInsensitiveCompare(stream.resolution) == .orderedSame
                    Button {
                        Task { await controller.switchToQuarkQuality(stream) }
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(QuarkPanClient.resolutionDisplayName(stream.resolution))
                                    .foregroundStyle(.primary)
                                if stream.sizeBytes > 0 {
                                    Text(ByteCountFormatter.string(fromByteCount: stream.sizeBytes, countStyle: .file))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark").foregroundStyle(palette.accent)
                            }
                        }
                    }
                }
            }
        }
    }

    private var speedSection: some View {
        Section("播放倍速") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0], id: \.self) { speed in
                        let selected = abs(controller.playbackSpeed - speed) < 0.01
                        Button {
                            controller.setPlaybackSpeed(speed)
                        } label: {
                            Text(String(format: "%.2gx", speed))
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(selected ? palette.accent : palette.fill, in: Capsule())
                                .foregroundStyle(selected ? palette.onAccent : palette.primaryText)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var aspectRatioSection: some View {
        Section("画面比例") {
            Picker("比例", selection: $aspectRatioMode) {
                ForEach(PlayerAspectRatioMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    @ViewBuilder
    private var chapterSection: some View {
        let model = ChapterScrubberModel(
            duration: controller.duration,
            chapters: controller.chapters,
            introOutro: IntroOutroSkipEngine.shared.markers(for: currentItem.id),
            notes: PersonalMediaRecordsStore.shared.notes.filter { $0.mediaID == currentItem.id }
        )
        if !model.markers.isEmpty {
            Section("章节与标记") {
                ChapterScrubberBarView(model: model, currentTime: controller.currentTime) { target in
                    controller.seek(to: target)
                    dismiss()
                }
            }
        }
    }

    private var pictureSection: some View {
        Section("画面调节") {
            VideoPictureAdjustmentsStrip(store: pictureStore)
        }
    }

    private var danmakuQuickSection: some View {
        Section("弹幕快捷设置") {
            Toggle("显示弹幕", isOn: $danmakuStore.settings.isOverlayActive)
            Button(action: onOpenDanmakuPanel) {
                Label("打开完整弹幕面板", systemImage: "captions.bubble.fill")
            }
            #if !os(tvOS)
            HStack {
                Text("不透明度")
                Spacer()
                Text("\(Int(danmakuStore.settings.opacity * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: $danmakuStore.settings.opacity, in: 0.2...1.0, step: 0.05)
            #endif
        }
    }

    @ViewBuilder
    private var audioTrackSection: some View {
        if !controller.audioTracks.isEmpty {
            Section("音轨选择") {
                ForEach(controller.audioTracks) { track in
                    Button {
                        controller.selectAudioTrack(at: track.id)
                    } label: {
                        HStack {
                            Text(track.displayName).foregroundStyle(.primary)
                            Spacer()
                            if controller.selectedAudioTrackIndex == track.id {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                }
            }
        }
    }

    private var subtitleSection: some View {
        Section("外挂字幕（.srt / .vtt）") {
            #if os(iOS)
            Button(action: onRequestSubtitleImport) {
                Label("加载外挂字幕文件", systemImage: "captions.bubble")
            }
            #endif
            NavigationLink {
                SubtitleAppearanceStudioView(studio: subtitleStudio)
            } label: {
                Label("字幕样式调节", systemImage: "textformat.size")
            }
            if let subName = controller.externalSubtitleName {
                HStack {
                    Text("当前字幕：\(subName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("移除", role: .destructive) {
                        controller.clearExternalSubtitle()
                    }
                    .font(.caption)
                }
            }
        }
    }

    private var queueAndPiPSection: some View {
        Section("工具与画中画") {
            Button(action: onOpenUpNext) {
                Label("待播列表", systemImage: "list.bullet.below.rectangle")
            }
            Button {
                _ = QuickBookmarkClipCapture.capture(
                    mediaID: currentItem.id,
                    mediaTitle: currentItem.title,
                    timestampSeconds: controller.currentTime,
                    durationSeconds: controller.duration,
                    subtitleSnippet: controller.activeSubtitleText,
                    alsoSaveClip: true
                )
                dismiss()
            } label: {
                Label("一键书签截图笔记", systemImage: "bookmark.circle")
            }
            HStack {
                Label("系统画中画", systemImage: "pip.enter")
                Spacer()
                Text(controller.isPiPSupported ? (prefs.playback.autoEnterPiP ? "已开启自动进入" : "可用") : "当前设备不支持")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
