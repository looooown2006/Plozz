import Foundation
import SwiftUI

public enum SkipSegmentKind: String, Codable, Hashable, Sendable {
    case intro
    case outro

    public var buttonTitle: String {
        switch self {
        case .intro: return "跳过片头"
        case .outro: return "跳过片尾"
        }
    }
}

public enum SkipMarkerSource: String, Codable, Hashable, Sendable {
    case userCalibrated
    case chapterDetected
    case cloudCommunity
}

/// Per-series calibrated or detected intro/outro time intervals (N14).
public struct IntroOutroMarkers: Codable, Hashable, Sendable {
    public let seriesID: String
    public var introStart: TimeInterval?
    public var introEnd: TimeInterval?
    public var outroStart: TimeInterval?
    public var outroEnd: TimeInterval?
    public var source: SkipMarkerSource
    public var updatedAt: Date

    public init(
        seriesID: String,
        introStart: TimeInterval? = nil,
        introEnd: TimeInterval? = nil,
        outroStart: TimeInterval? = nil,
        outroEnd: TimeInterval? = nil,
        source: SkipMarkerSource = .userCalibrated,
        updatedAt: Date = Date()
    ) {
        self.seriesID = seriesID
        self.introStart = introStart.flatMap { $0.isFinite ? max(0, $0) : nil }
        self.introEnd = introEnd.flatMap { $0.isFinite ? max(0, $0) : nil }
        self.outroStart = outroStart.flatMap { $0.isFinite ? max(0, $0) : nil }
        self.outroEnd = outroEnd.flatMap { $0.isFinite ? max(0, $0) : nil }
        self.source = source
        self.updatedAt = updatedAt
    }

    public var hasValidIntro: Bool {
        guard let s = introStart, let e = introEnd else { return false }
        return e > s + 1.0
    }

    public var hasValidOutro: Bool {
        guard let s = outroStart else { return false }
        if let e = outroEnd { return e > s + 1.0 }
        return s > 0
    }
}

public struct MediaChapterSpan: Hashable, Sendable {
    public let title: String
    public let startSeconds: TimeInterval
    public let endSeconds: TimeInterval

    public init(title: String, startSeconds: TimeInterval, endSeconds: TimeInterval) {
        self.title = title
        self.startSeconds = startSeconds.isFinite ? max(0, startSeconds) : 0
        self.endSeconds = endSeconds.isFinite ? max(self.startSeconds, endSeconds) : self.startSeconds
    }
}

/// Extension hook for supplying cloud-recognized intro/outro markers (N14).
public protocol CloudIntroOutroMarkerProviding: Sendable {
    func fetchMarkers(seriesID: String, episodeID: String?) async throws -> IntroOutroMarkers?
}

public struct ActiveSkipPrompt: Equatable, Sendable {
    public let kind: SkipSegmentKind
    public let targetSeconds: TimeInterval
    public let remainingCountdown: Int

    public init(kind: SkipSegmentKind, targetSeconds: TimeInterval, remainingCountdown: Int) {
        self.kind = kind
        self.targetSeconds = targetSeconds
        self.remainingCountdown = max(0, remainingCountdown)
    }
}

public enum SkipEvaluationAction: Equatable, Sendable {
    case none
    case autoSkip(targetSeconds: TimeInterval, kind: SkipSegmentKind)
    case showPrompt(ActiveSkipPrompt)
}

/// Intro & outro skip engine supporting chapter parsing, user calibration, cloud hook, and auto/prompt skipping (N14).
@MainActor
public final class IntroOutroSkipEngine: ObservableObject {
    public static let shared = IntroOutroSkipEngine()

    @Published public private(set) var markersBySeriesID: [String: IntroOutroMarkers] = [:]
    @Published public private(set) var activePrompt: ActiveSkipPrompt?

    public var cloudMarkerProvider: (any CloudIntroOutroMarkerProviding)?

    private var currentEpisodeID: String?
    private var handledSegments: Set<SkipSegmentKind> = []
    private let defaults: UserDefaults
    private let persistence: PersonalMediaPersistenceActor
    private let fileURL: URL?
    private let storageKey = "plozz.pm.intro_outro.v1"

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.fileURL = storageDirectory.appendingPathComponent("intro_outro_markers.json")
        } else if defaults === UserDefaults.standard {
            self.fileURL = PersonalMediaPersistenceActor.defaultStorageDirectory()
                .appendingPathComponent("intro_outro_markers.json")
        } else {
            self.fileURL = nil
        }

        self.markersBySeriesID = PersonalMediaPersistenceActor.loadInitial(
            fileURL: self.fileURL,
            legacyData: defaults.data(forKey: storageKey)
        ) ?? [:]
    }

    public func beginEpisode(episodeID: String) {
        guard currentEpisodeID != episodeID else { return }
        currentEpisodeID = episodeID
        handledSegments.removeAll()
        activePrompt = nil
    }

    public func markers(for seriesID: String) -> IntroOutroMarkers? {
        markersBySeriesID[seriesID]
    }

    public func calibrateIntro(seriesID: String, start: TimeInterval, end: TimeInterval) {
        guard start.isFinite, end.isFinite, end > start + 1.0 else { return }
        var existing = markersBySeriesID[seriesID] ?? IntroOutroMarkers(seriesID: seriesID, source: .userCalibrated)
        existing.introStart = max(0, start)
        existing.introEnd = end
        existing.source = .userCalibrated
        existing.updatedAt = Date()
        markersBySeriesID[seriesID] = existing
        schedulePersist()
    }

    public func calibrateOutro(seriesID: String, start: TimeInterval, end: TimeInterval?) {
        guard start.isFinite, start >= 0 else { return }
        if let end, (!end.isFinite || end <= start + 1.0) { return }
        var existing = markersBySeriesID[seriesID] ?? IntroOutroMarkers(seriesID: seriesID, source: .userCalibrated)
        existing.outroStart = start
        existing.outroEnd = end
        existing.source = .userCalibrated
        existing.updatedAt = Date()
        markersBySeriesID[seriesID] = existing
        schedulePersist()
    }

    public func clearMarkers(for seriesID: String) {
        markersBySeriesID.removeValue(forKey: seriesID)
        activePrompt = nil
        schedulePersist()
    }

    /// Parses chapter titles to detect OP/Intro and ED/Outro intervals automatically.
    @discardableResult
    public func detectFromChapters(_ chapters: [MediaChapterSpan], seriesID: String) -> IntroOutroMarkers? {
        if let existing = markersBySeriesID[seriesID], existing.source == .userCalibrated {
            return existing
        }

        let introKeywords = ["片头", "op", "opening", "intro", "title sequence", "前情提要"]
        let outroKeywords = ["片尾", "ed", "ending", "outro", "credits", "end credits", "下集预告"]

        var introSpan: MediaChapterSpan?
        var outroSpan: MediaChapterSpan?

        for chapter in chapters {
            let lower = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if introSpan == nil, introKeywords.contains(where: { lower == $0 || lower.contains($0) }) {
                introSpan = chapter
            } else if outroSpan == nil, outroKeywords.contains(where: { lower == $0 || lower.contains($0) }) {
                outroSpan = chapter
            }
        }

        guard introSpan != nil || outroSpan != nil else { return nil }
        let markers = IntroOutroMarkers(
            seriesID: seriesID,
            introStart: introSpan?.startSeconds,
            introEnd: introSpan?.endSeconds,
            outroStart: outroSpan?.startSeconds,
            outroEnd: outroSpan?.endSeconds,
            source: .chapterDetected
        )
        markersBySeriesID[seriesID] = markers
        schedulePersist()
        return markers
    }

    /// Queries the optional cloud marker provider if no user-calibrated markers exist.
    @discardableResult
    public func fetchCloudMarkersIfNeeded(
        seriesID: String,
        episodeID: String? = nil,
        provider: (any CloudIntroOutroMarkerProviding)? = nil,
        cloudRecognitionEnabled: Bool = true
    ) async -> IntroOutroMarkers? {
        if let existing = markersBySeriesID[seriesID], existing.source == .userCalibrated {
            return existing
        }
        guard cloudRecognitionEnabled, let activeProvider = provider ?? cloudMarkerProvider else {
            return markersBySeriesID[seriesID]
        }
        guard let fetched = try? await activeProvider.fetchMarkers(seriesID: seriesID, episodeID: episodeID) else {
            return markersBySeriesID[seriesID]
        }
        markersBySeriesID[seriesID] = fetched
        schedulePersist()
        return fetched
    }

    /// Evaluates playback time against series markers and returns either auto-skip or floating prompt.
    public func evaluate(
        seriesID: String,
        currentTime: TimeInterval,
        duration: TimeInterval,
        style: SkipSegmentStyle
    ) -> SkipEvaluationAction {
        guard style != .off,
              currentTime.isFinite,
              let markers = markersBySeriesID[seriesID] else {
            activePrompt = nil
            return .none
        }

        if !handledSegments.contains(.intro),
           let introStart = markers.introStart,
           let introEnd = markers.introEnd,
           introEnd > introStart + 1.0,
           currentTime >= introStart,
           currentTime < introEnd - 0.5 {
            switch style {
            case .automatic:
                handledSegments.insert(.intro)
                activePrompt = nil
                return .autoSkip(targetSeconds: introEnd, kind: .intro)
            case .promptButton:
                let countdown = max(1, Int((introEnd - currentTime).rounded(.up)))
                let prompt = ActiveSkipPrompt(kind: .intro, targetSeconds: introEnd, remainingCountdown: countdown)
                if activePrompt != prompt {
                    activePrompt = prompt
                }
                return .showPrompt(prompt)
            case .off:
                break
            }
        }

        if !handledSegments.contains(.outro),
           let outroStart = markers.outroStart,
           currentTime >= outroStart {
            let resolvedEnd: TimeInterval
            if let explicitEnd = markers.outroEnd, explicitEnd > outroStart + 1.0 {
                resolvedEnd = explicitEnd
            } else if duration.isFinite, duration > outroStart + 1.0 {
                resolvedEnd = duration
            } else {
                activePrompt = nil
                return .none
            }
            if currentTime < resolvedEnd - 0.5 {
                switch style {
                case .automatic:
                    handledSegments.insert(.outro)
                    activePrompt = nil
                    return .autoSkip(targetSeconds: resolvedEnd, kind: .outro)
                case .promptButton:
                    let countdown = max(1, Int((resolvedEnd - currentTime).rounded(.up)))
                    let prompt = ActiveSkipPrompt(kind: .outro, targetSeconds: resolvedEnd, remainingCountdown: countdown)
                    if activePrompt != prompt {
                        activePrompt = prompt
                    }
                    return .showPrompt(prompt)
                case .off:
                    break
                }
            }
        }

        if activePrompt != nil {
            activePrompt = nil
        }
        return .none
    }

    public func markSkipped(_ kind: SkipSegmentKind) {
        handledSegments.insert(kind)
        activePrompt = nil
    }

    public func dismissPrompt() {
        if let prompt = activePrompt {
            handledSegments.insert(prompt.kind)
        }
        activePrompt = nil
    }

    public func flushPersistence() async {
        await persistence.flush(key: storageKey)
    }

    private func schedulePersist() {
        let snapshot = markersBySeriesID
        let key = storageKey
        let targetURL = fileURL
        let actor = persistence
        if let targetURL {
            Task {
                await actor.scheduleSave(snapshot, key: key, fileURL: targetURL, onEncoded: nil)
            }
        } else {
            Task { [weak self] in
                await actor.scheduleSave(snapshot, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in
                        self?.defaults.set(data, forKey: key)
                    }
                }
            }
        }
    }
}

/// Floating "跳过片头 / 跳过片尾" countdown pill overlay (N14).
public struct IntroOutroSkipButtonView: View {
    public let prompt: ActiveSkipPrompt
    public var onSkip: (TimeInterval) -> Void
    public var onDismiss: () -> Void

    public init(
        prompt: ActiveSkipPrompt,
        onSkip: @escaping (TimeInterval) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.prompt = prompt
        self.onSkip = onSkip
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(spacing: 8) {
            Button {
                onSkip(prompt.targetSeconds)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "forward.end.fill")
                        .font(.caption.weight(.semibold))
                    Text("\(prompt.kind.buttonTitle) (\(prompt.remainingCountdown)s)")
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                }
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.white.opacity(0.75))
                    .padding(4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("忽略")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(.black.opacity(0.72), in: Capsule())
        .overlay(
            Capsule().strokeBorder(.white.opacity(0.2), lineWidth: 1)
        )
    }
}
