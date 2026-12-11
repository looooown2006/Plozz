import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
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

    public init(
        id: String,
        title: String,
        fileName: String,
        url: URL,
        startPosition: TimeInterval = 0,
        httpHeaders: [String: String] = [:],
        sourceName: String = "直连播放",
        sourceKind: String = "direct",
        byteSize: Int64 = 0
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
    }

    public var inferredCategory: MediaRecordCategory {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        if ["flac", "ape", "wav", "alac", "dsd", "dsf", "dff", "mp3", "m4a", "aac", "ogg", "opus"].contains(ext) {
            return .audio
        }
        return .video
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

/// Lightweight Sendable transfer wrapper for Apple AVFoundation Obj-C handles used strictly on main/actor boundaries.
private struct UnsafeSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

/// Thread-safe cleanup box ensuring AVPlayer observers are released even on abnormal deinit (Swift 6 safe).
private final class PlayerObserverCleanupBag: @unchecked Sendable {
    private let lock = NSLock()
    private var player: AVPlayer?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?

    func store(
        player: AVPlayer,
        timeObserver: Any?,
        endObserver: NSObjectProtocol?,
        statusObservation: NSKeyValueObservation?
    ) {
        clear()
        lock.lock()
        self.player = player
        self.timeObserver = timeObserver
        self.endObserver = endObserver
        self.statusObservation = statusObservation
        lock.unlock()
    }

    func clear() {
        lock.lock()
        let p = player
        let t = timeObserver
        let e = endObserver
        let s = statusObservation
        player = nil
        timeObserver = nil
        endObserver = nil
        statusObservation = nil
        lock.unlock()

        s?.invalidate()
        if let e {
            NotificationCenter.default.removeObserver(e)
        }
        if let p, let t {
            if Thread.isMainThread {
                p.removeTimeObserver(t)
            } else {
                let playerBox = UnsafeSendableBox(value: p)
                let tokenBox = UnsafeSendableBox(value: t)
                DispatchQueue.main.async {
                    playerBox.value.removeTimeObserver(tokenBox.value)
                }
            }
        }
    }

    deinit {
        clear()
    }
}

/// MainActor-isolated playback controller wrapping `AVPlayer` + `AVURLAsset` with:
/// - Generation-stamped callbacks preventing stale session overwrites
/// - Ready-to-play initial seek so cloud/HLS streams resume accurately
/// - External `.srt`/`.vtt` subtitles with O(log N) lookup
/// - Audio track switching, playback speed, volume/sleep-timer fade, PiP hook, and auto-next-episode trigger
@MainActor
public final class DirectMediaPlayerController: ObservableObject {
    @Published public private(set) var player: AVPlayer?
    @Published public private(set) var currentTime: TimeInterval = 0
    @Published public private(set) var duration: TimeInterval = 0
    @Published public private(set) var isPaused: Bool = false
    @Published public private(set) var playbackSpeed: Double = 1.0
    @Published public private(set) var audioTracks: [AudioTrackOption] = []
    @Published public private(set) var selectedAudioTrackIndex: Int = 0
    @Published public private(set) var externalSubtitles: [ExternalSubtitleCue] = []
    @Published public private(set) var activeSubtitleText: String?
    @Published public private(set) var externalSubtitleName: String?
    @Published public private(set) var didReachEnd: Bool = false
    @Published public var isPiPRequested: Bool = false

    public var isPiPSupported: Bool {
        #if canImport(AVKit)
        return AVPictureInPictureController.isPictureInPictureSupported()
        #else
        return false
        #endif
    }

    private let observerBag = PlayerObserverCleanupBag()
    private var activeItem: DirectPlaybackItem?
    private var playbackGeneration: UInt64 = 0
    private var audioTrackSelectionGeneration: UInt64 = 0
    private var didPerformInitialSeek = false
    private var securityScopedURL: URL?
    private weak var recordsStore: PersonalMediaRecordsStore?
    private var sleepTimerVolumeFactor: Float = 1.0
    private var userVolume: Float = 1.0

    public init() {}

    public func load(
        item: DirectPlaybackItem,
        recordsStore: PersonalMediaRecordsStore = .shared
    ) {
        if activeItem?.id == item.id, player != nil {
            return
        }
        teardown(saveHistory: activeItem != nil)

        playbackGeneration &+= 1
        let generation = playbackGeneration
        self.recordsStore = recordsStore
        self.activeItem = item
        self.didReachEnd = false
        self.duration = 0
        self.currentTime = item.startPosition
        self.didPerformInitialSeek = (item.startPosition <= 0)
        self.audioTracks = []
        self.selectedAudioTrackIndex = 0

        if item.url.isFileURL, item.url.startAccessingSecurityScopedResource() {
            securityScopedURL = item.url
        }

        var options: [String: Any] = [:]
        if !item.httpHeaders.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = item.httpHeaders
        }

        let asset = AVURLAsset(url: item.url, options: options.isEmpty ? nil : options)
        let playerItem = AVPlayerItem(asset: asset)
        let avPlayer = AVPlayer(playerItem: playerItem)
        avPlayer.volume = userVolume * sleepTimerVolumeFactor
        self.player = avPlayer

        let initialSeekTarget = item.startPosition
        let statusObs = playerItem.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            let status = observedItem.status
            let dur = observedItem.duration.seconds
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                if status == .readyToPlay {
                    if dur.isFinite, dur > 0 {
                        self.duration = dur
                    }
                    if !self.didPerformInitialSeek, initialSeekTarget > 0 {
                        self.didPerformInitialSeek = true
                        let cm = CMTime(seconds: initialSeekTarget, preferredTimescale: 600)
                        self.player?.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                }
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        let timeObs = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = time.seconds
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation, let currentPlayer = self.player else { return }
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
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                self.didReachEnd = true
                self.isPaused = true
                SleepTimerController.shared.notifyEpisodeEnded()
            }
        }

        observerBag.store(
            player: avPlayer,
            timeObserver: timeObs,
            endObserver: endObs,
            statusObservation: statusObs
        )

        avPlayer.play()
        self.isPaused = false
        let assetBox = UnsafeSendableBox(value: asset)
        Task { [weak self] in
            let options = await Self.fetchAudioTrackOptions(from: assetBox)
            await MainActor.run { [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                self.audioTracks = options
            }
        }
    }

    public func togglePlayPause() {
        guard let player else { return }
        if player.timeControlStatus == .paused {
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
        player?.pause()
        isPaused = true
    }

    public func seek(to seconds: TimeInterval) {
        guard let player, seconds.isFinite else { return }
        let upper = duration > 0 ? duration : .greatestFiniteMagnitude
        let target = max(0, min(upper, seconds))
        let cm = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = target
        updateActiveSubtitle(at: target)
    }

    public func seek(by delta: TimeInterval) {
        seek(to: currentTime + delta)
    }

    public func setPlaybackSpeed(_ speed: Double) {
        guard speed.isFinite else { return }
        let clampedRate = Float(max(0.25, min(4.0, speed)))
        playbackSpeed = Double(clampedRate)
        guard let player else { return }
        player.defaultRate = clampedRate
        if player.timeControlStatus != .paused {
            player.rate = clampedRate
        }
    }

    public func setUserVolume(_ volume: Float) {
        userVolume = max(0, min(1, volume))
        player?.volume = userVolume * sleepTimerVolumeFactor
    }

    public func applySleepTimerVolumeFactor(_ factor: Float) {
        sleepTimerVolumeFactor = max(0, min(1, factor))
        player?.volume = userVolume * sleepTimerVolumeFactor
    }

    public func selectAudioTrack(at index: Int) {
        guard let playerItem = player?.currentItem else { return }
        let generation = playbackGeneration
        audioTrackSelectionGeneration &+= 1
        let selectionToken = audioTrackSelectionGeneration
        let itemBox = UnsafeSendableBox(value: playerItem)
        Task { [weak self] in
            guard let groupBox = await Self.loadAudibleSelectionGroup(for: itemBox) else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.playbackGeneration == generation,
                      self.audioTrackSelectionGeneration == selectionToken,
                      self.player?.currentItem === itemBox.value,
                      groupBox.value.options.indices.contains(index) else { return }
                itemBox.value.select(groupBox.value.options[index], in: groupBox.value)
                self.selectedAudioTrackIndex = index
            }
        }
    }

    /// Loads external `.srt` or `.vtt` subtitle cues from `url`.
    @discardableResult
    public func loadExternalSubtitle(from url: URL) -> Bool {
        guard let cues = try? ExternalSubtitleParser.parse(url: url), !cues.isEmpty else {
            return false
        }
        externalSubtitles = cues
        externalSubtitleName = url.lastPathComponent
        updateActiveSubtitle(at: currentTime)
        return true
    }

    public func clearExternalSubtitle() {
        externalSubtitles = []
        externalSubtitleName = nil
        activeSubtitleText = nil
    }

    public func teardown(saveHistory: Bool = true) {
        playbackGeneration &+= 1
        let finalSeconds: TimeInterval = {
            if let live = player?.currentTime().seconds, live.isFinite, live >= 0 {
                return live
            }
            return currentTime.isFinite ? max(0, currentTime) : (activeItem?.startPosition ?? 0)
        }()
        let finalDuration: TimeInterval = {
            if let liveDur = player?.currentItem?.duration.seconds, liveDur.isFinite, liveDur > 0 {
                return liveDur
            }
            return duration.isFinite ? max(0, duration) : 0
        }()

        observerBag.clear()
        player?.pause()
        player = nil

        if let scoped = securityScopedURL {
            scoped.stopAccessingSecurityScopedResource()
            securityScopedURL = nil
        }

        if saveHistory, let item = activeItem {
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
                    mediaURLString: item.url.absoluteString,
                    httpHeaders: item.httpHeaders.isEmpty ? nil : item.httpHeaders
                )
            )
        }
        activeItem = nil
        duration = 0
        activeSubtitleText = nil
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

    private nonisolated static func fetchAudioTrackOptions(
        from assetBox: UnsafeSendableBox<AVURLAsset>
    ) async -> [AudioTrackOption] {
        guard let group = try? await assetBox.value.loadMediaSelectionGroup(for: .audible) else {
            return []
        }
        return group.options.enumerated().map { idx, opt in
            AudioTrackOption(
                id: idx,
                displayName: opt.displayName,
                languageCode: opt.extendedLanguageTag
            )
        }
    }

    private nonisolated static func loadAudibleSelectionGroup(
        for itemBox: UnsafeSendableBox<AVPlayerItem>
    ) async -> UnsafeSendableBox<AVMediaSelectionGroup>? {
        guard let group = try? await itemBox.value.asset.loadMediaSelectionGroup(for: .audible) else {
            return nil
        }
        return UnsafeSendableBox(value: group)
    }
}

#if canImport(UIKit) && canImport(AVKit)
private struct DirectAVPlayerContainerView: UIViewControllerRepresentable {
    let player: AVPlayer
    let aspectRatioMode: PlayerAspectRatioMode
    let autoEnterPiP: Bool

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
    }

    private func gravity(for mode: PlayerAspectRatioMode) -> AVLayerVideoGravity {
        switch mode {
        case .fit: return .resizeAspect
        case .fill: return .resizeAspectFill
        case .ratio16x9, .ratio21x9: return .resize
        }
    }
}
#endif

/// Built-in direct media player sheet (P15) with PiP hook, external `.srt`/`.vtt` subtitles,
/// playback speed/audio track quick sheet, auto-next-episode countdown toast, and full `PlayerEnhancementOverlay`.
public struct DirectMediaPlayerSheet: View {
    public let item: DirectPlaybackItem
    public let playlist: [DirectPlaybackItem]
    public let initialSubtitleURL: URL?

    @ObservedObject private var prefs = PersonalMediaPreferencesStore.shared
    @ObservedObject private var recordsStore: PersonalMediaRecordsStore
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = DirectMediaPlayerController()

    @State private var currentItem: DirectPlaybackItem
    @State private var aspectRatioMode: PlayerAspectRatioMode = .fit
    @State private var showingQuickSettings = false
    @State private var showingSubtitleImporter = false
    @State private var nextEpisodeCountdown: Int?
    @State private var nextEpisodeTask: Task<Void, Never>?
    @State private var cancelledAutoNextForID: String?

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

            #if canImport(UIKit) && canImport(AVKit)
            if let player = controller.player {
                DirectAVPlayerContainerView(
                    player: player,
                    aspectRatioMode: aspectRatioMode,
                    autoEnterPiP: prefs.playback.autoEnterPiP
                )
                .ignoresSafeArea()
            } else {
                loadingIndicator
            }
            #elseif canImport(AVKit)
            if let player = controller.player {
                VideoPlayer(player: player)
                    .ignoresSafeArea()
            } else {
                loadingIndicator
            }
            #else
            ContentUnavailableView("当前平台不支持内置视频播放", systemImage: "play.slash")
                .foregroundStyle(.white)
            #endif

            // External subtitle overlay (.srt / .vtt)
            if let subtitleText = controller.activeSubtitleText {
                VStack {
                    Spacer()
                    Text(subtitleText)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(.horizontal, 24)
                        .padding(.bottom, 58)
                }
                .allowsHitTesting(false)
            }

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

            // Top-leading controls: Close + Quick Settings (Speed / Audio / Subtitles / PiP)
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
                .accessibilityLabel("倍速与音轨设置")
            }
            .padding(.leading, 16)
            .padding(.top, 16)

            // Auto-next-episode countdown toast
            if let countdown = nextEpisodeCountdown, let upcoming = nextPlaylistItem {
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
                        .background(Color.accentColor, in: Capsule())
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
        }
        #if os(iOS)
        .statusBarHidden()
        #endif
        .task(id: currentItem.id) {
            bindSleepTimerHooks()
            controller.load(item: currentItem, recordsStore: recordsStore)
            if let subURL = initialSubtitleURL, currentItem.id == item.id {
                _ = controller.loadExternalSubtitle(from: subURL)
            }
        }
        .onChange(of: controller.didReachEnd) { _, ended in
            if ended, prefs.playback.autoContinueNextEpisode, nextPlaylistItem != nil {
                startNextEpisodeCountdownIfNeeded()
            }
        }
        .onDisappear {
            nextEpisodeTask?.cancel()
            SleepTimerController.shared.onVolumeFactorChange = nil
            SleepTimerController.shared.onTimerExpired = nil
            controller.teardown(saveHistory: true)
        }
        .sheet(isPresented: $showingQuickSettings) {
            quickSettingsSheet
        }
        #if os(iOS)
        .fileImporter(
            isPresented: $showingSubtitleImporter,
            allowedContentTypes: [.plainText, .data],
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let first = urls.first {
                _ = controller.loadExternalSubtitle(from: first)
            }
        }
        #endif
    }

    private var loadingIndicator: some View {
        ProgressView("正在加载视频…")
            .tint(.white)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var quickSettingsSheet: some View {
        NavigationStack {
            List {
                Section("播放倍速") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0], id: \.self) { speed in
                                Button {
                                    controller.setPlaybackSpeed(speed)
                                } label: {
                                    Text(String(format: "%.2gx", speed))
                                        .font(.subheadline.weight(.semibold))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(
                                            abs(controller.playbackSpeed - speed) < 0.01
                                                ? Color.accentColor
                                                : Color.secondary.opacity(0.15),
                                            in: Capsule()
                                        )
                                        .foregroundStyle(abs(controller.playbackSpeed - speed) < 0.01 ? .white : .primary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("画面比例") {
                    Picker("比例", selection: $aspectRatioMode) {
                        ForEach(PlayerAspectRatioMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if !controller.audioTracks.isEmpty {
                    Section("音轨选择") {
                        ForEach(controller.audioTracks) { track in
                            Button {
                                controller.selectAudioTrack(at: track.id)
                            } label: {
                                HStack {
                                    Text(track.displayName)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    if controller.selectedAudioTrackIndex == track.id {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                            }
                        }
                    }
                }

                Section("外挂字幕（.srt / .vtt）") {
                    #if os(iOS)
                    Button {
                        showingQuickSettings = false
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 250_000_000)
                            showingSubtitleImporter = true
                        }
                    } label: {
                        Label("加载外挂字幕文件", systemImage: "captions.bubble")
                    }
                    #endif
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

                Section("画中画") {
                    HStack {
                        Label("系统画中画", systemImage: "pip.enter")
                        Spacer()
                        Text(controller.isPiPSupported ? (prefs.playback.autoEnterPiP ? "已开启自动进入" : "可用") : "当前设备不支持")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("播放选项")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showingQuickSettings = false }
                }
            }
        }
    }

    private func bindSleepTimerHooks() {
        SleepTimerController.shared.onVolumeFactorChange = { [weak controller] factor in
            controller?.applySleepTimerVolumeFactor(factor)
        }
        SleepTimerController.shared.onTimerExpired = { [weak controller] in
            controller?.pause()
        }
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
