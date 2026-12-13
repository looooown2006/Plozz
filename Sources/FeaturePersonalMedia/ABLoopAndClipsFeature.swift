import Foundation
import SwiftUI

/// Saved study/favorite A-B loop clip for a specific media item (N12).
public struct MediaClipMarker: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let mediaID: String
    public var title: String
    public var startSeconds: TimeInterval
    public var endSeconds: TimeInterval
    public var repeatCount: Int
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        mediaID: String,
        title: String,
        startSeconds: TimeInterval,
        endSeconds: TimeInterval,
        repeatCount: Int = 0,
        createdAt: Date = Date()
    ) {
        let safeStart = startSeconds.isFinite ? max(0, startSeconds) : 0
        let safeEnd = endSeconds.isFinite ? max(safeStart, endSeconds) : safeStart
        self.id = id
        self.mediaID = mediaID
        self.title = title
        self.startSeconds = safeStart
        self.endSeconds = safeEnd
        self.repeatCount = max(0, repeatCount)
        self.createdAt = createdAt
    }

    public var durationSeconds: TimeInterval {
        max(0, endSeconds - startSeconds)
    }

    public var formattedRange: String {
        "\(Self.formatTime(startSeconds)) - \(Self.formatTime(endSeconds))"
    }

    public static func formatTime(_ seconds: TimeInterval) -> String {
        let safe = seconds.isFinite ? max(0, Int(seconds)) : 0
        let h = safe / 3600
        let m = (safe % 3600) / 60
        let s = safe % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}

/// Manages active A/B loop playback points, repeat counters, hysteresis protection against
/// duplicate B-point triggers while seeking (B084), and saved study/favorite clips (N12 / P076).
@MainActor
public final class ABLoopAndClipsStore: ObservableObject {
    public static let shared = ABLoopAndClipsStore()

    @Published public private(set) var activeMediaID: String?
    @Published public private(set) var pointA: TimeInterval?
    @Published public private(set) var pointB: TimeInterval?
    @Published public private(set) var isLoopEnabled: Bool = false
    @Published public private(set) var currentRepeatCount: Int = 0
    @Published public var maxRepeats: Int? = nil
    @Published public private(set) var clips: [MediaClipMarker] = []

    private var clipsByMediaID: [String: [MediaClipMarker]] = [:]
    private var lastTriggerAt: Date?
    private var lastTriggeredPlaybackTime: TimeInterval?
    private let defaults: UserDefaults
    private let persistence: PersonalMediaPersistenceActor
    private let fileURL: URL?
    private let storageKey = "plozz.pm.ab_clips.v1"

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.fileURL = storageDirectory.appendingPathComponent("ab_clips.json")
        } else if defaults === UserDefaults.standard {
            self.fileURL = PersonalMediaPersistenceActor.defaultStorageDirectory()
                .appendingPathComponent("ab_clips.json")
        } else {
            self.fileURL = nil
        }

        let loaded: [MediaClipMarker] = PersonalMediaPersistenceActor.loadInitial(
            fileURL: self.fileURL,
            legacyData: defaults.data(forKey: storageKey)
        ) ?? []
        self.clips = loaded
        rebuildIndex()
    }

    // MARK: - Active A/B Loop Control

    public func isLoopActive(for mediaID: String) -> Bool {
        guard isLoopEnabled, pointA != nil, pointB != nil else { return false }
        if let activeMediaID {
            return activeMediaID == mediaID
        }
        return true
    }

    public func setPointA(_ seconds: TimeInterval, mediaID: String? = nil) {
        guard seconds.isFinite else { return }
        let clamped = max(0, seconds)
        if let mediaID, activeMediaID != mediaID {
            clearABLoop()
            activeMediaID = mediaID
        }
        pointA = clamped
        if let b = pointB, b <= clamped + 0.25 {
            pointB = nil
            isLoopEnabled = false
        }
        currentRepeatCount = 0
        lastTriggerAt = nil
        lastTriggeredPlaybackTime = nil
    }

    public func setPointB(_ seconds: TimeInterval, mediaID: String? = nil) {
        guard seconds.isFinite else { return }
        let clamped = max(0, seconds)
        if let mediaID, activeMediaID != mediaID {
            activeMediaID = mediaID
        }

        var start = pointA ?? 0
        var end = clamped
        if end < start {
            swap(&start, &end)
        }
        guard end - start >= 0.25 else { return }
        pointA = start
        pointB = end
        isLoopEnabled = true
        currentRepeatCount = 0
        lastTriggerAt = nil
        lastTriggeredPlaybackTime = nil
    }

    /// Fine-tunes Point A by `delta` seconds while preserving the minimum 0.25s interval (P076).
    public func nudgePointA(by delta: TimeInterval) {
        guard let a = pointA, delta.isFinite else { return }
        let candidate = max(0, a + delta)
        if let b = pointB, candidate >= b - 0.25 { return }
        pointA = candidate
    }

    /// Fine-tunes Point B by `delta` seconds while preserving the minimum 0.25s interval (P076).
    public func nudgePointB(by delta: TimeInterval) {
        guard let b = pointB, delta.isFinite else { return }
        let minAllowed = (pointA ?? 0) + 0.25
        pointB = max(minAllowed, b + delta)
    }

    public func toggleLoop() {
        guard let a = pointA, let b = pointB, b > a else {
            isLoopEnabled = false
            return
        }
        isLoopEnabled.toggle()
        if isLoopEnabled {
            currentRepeatCount = 0
            lastTriggerAt = nil
            lastTriggeredPlaybackTime = nil
        }
    }

    public func clearABLoop() {
        pointA = nil
        pointB = nil
        isLoopEnabled = false
        currentRepeatCount = 0
        lastTriggerAt = nil
        lastTriggeredPlaybackTime = nil
    }

    public func resetRepeatCounter() {
        currentRepeatCount = 0
        lastTriggerAt = nil
        lastTriggeredPlaybackTime = nil
    }

    /// Evaluates current playback position; returns the A-point seek target when B is reached.
    /// Uses hysteresis cooldown when ticks cluster right at B while an async seek is in flight (B084).
    public func evaluatePlaybackTime(_ currentTime: TimeInterval, mediaID: String? = nil) -> TimeInterval? {
        guard isLoopEnabled,
              currentTime.isFinite,
              let a = pointA,
              let b = pointB,
              b > a else {
            return nil
        }
        if let activeMediaID, let mediaID, activeMediaID != mediaID {
            return nil
        }
        if currentTime < b - 0.15 {
            lastTriggerAt = nil
            return nil
        }
        guard currentTime >= b else { return nil }

        // Prevent duplicate repeat count increments during the same 0.35s seek-settlement window.
        let now = Date()
        if let last = lastTriggerAt,
           let lastPosition = lastTriggeredPlaybackTime,
           now.timeIntervalSince(last) < 0.35,
           abs(currentTime - lastPosition) < 0.15 {
            return nil
        }
        lastTriggerAt = now
        lastTriggeredPlaybackTime = currentTime

        currentRepeatCount += 1
        if let limit = maxRepeats, limit > 0, currentRepeatCount > limit {
            isLoopEnabled = false
            return nil
        }
        return a
    }

    // MARK: - Saved Study / Favorite Clips

    @discardableResult
    public func saveClip(
        mediaID: String,
        title: String,
        startSeconds: TimeInterval,
        endSeconds: TimeInterval
    ) -> MediaClipMarker? {
        guard startSeconds.isFinite, endSeconds.isFinite else { return nil }
        let start = max(0, min(startSeconds, endSeconds))
        let end = max(start, max(startSeconds, endSeconds))
        guard end - start >= 0.25 else { return nil }

        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = trimmed.isEmpty
            ? "片段 \(MediaClipMarker.formatTime(start))-\(MediaClipMarker.formatTime(end))"
            : trimmed

        let marker = MediaClipMarker(
            mediaID: mediaID,
            title: resolvedTitle,
            startSeconds: start,
            endSeconds: end
        )
        clips.insert(marker, at: 0)
        clipsByMediaID[mediaID, default: []].insert(marker, at: 0)
        schedulePersist()
        return marker
    }

    /// O(1) lookup of saved clips for a given media ID.
    public func clips(for mediaID: String) -> [MediaClipMarker] {
        clipsByMediaID[mediaID] ?? []
    }

    public func deleteClip(id: String) {
        guard let idx = clips.firstIndex(where: { $0.id == id }) else { return }
        let removed = clips.remove(at: idx)
        clipsByMediaID[removed.mediaID]?.removeAll { $0.id == id }
        schedulePersist()
    }

    public func applyClip(_ clip: MediaClipMarker) {
        activeMediaID = clip.mediaID
        pointA = clip.startSeconds
        pointB = clip.endSeconds
        isLoopEnabled = true
        currentRepeatCount = 0
        lastTriggerAt = nil

        if let idx = clips.firstIndex(where: { $0.id == clip.id }) {
            clips[idx].repeatCount += 1
            rebuildIndex(for: clip.mediaID)
            schedulePersist()
        }
    }

    public func flushPersistence() async {
        await persistence.flush(key: storageKey)
    }

    private func rebuildIndex() {
        var map: [String: [MediaClipMarker]] = [:]
        for clip in clips {
            map[clip.mediaID, default: []].append(clip)
        }
        clipsByMediaID = map
    }

    private func rebuildIndex(for mediaID: String) {
        clipsByMediaID[mediaID] = clips.filter { $0.mediaID == mediaID }
    }

    private func schedulePersist() {
        let snapshot = clips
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

/// Interactive A/B loop controls and saved clips sheet (N12 / P076).
public struct ABLoopControlsView: View {
    public let mediaID: String
    public let currentTime: TimeInterval
    public var onSeekTo: (TimeInterval) -> Void

    @ObservedObject private var store: ABLoopAndClipsStore
    @Environment(\.dismiss) private var dismiss
    @State private var clipTitle = ""

    public init(
        mediaID: String,
        currentTime: TimeInterval,
        store: ABLoopAndClipsStore = .shared,
        onSeekTo: @escaping (TimeInterval) -> Void = { _ in }
    ) {
        self.mediaID = mediaID
        self.currentTime = currentTime
        self.store = store
        self.onSeekTo = onSeekTo
    }

    public var body: some View {
        NavigationStack {
            List {
                abPointsSection
                if let a = store.pointA, let b = store.pointB, b > a {
                    saveClipSection(start: a, end: b)
                }
                savedClipsSection
            }
            .navigationTitle("AB 循环与片段")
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

    private var abPointsSection: some View {
        Section("AB 循环点") {
            HStack {
                Text("起点 A")
                Spacer()
                Text(store.pointA.map(MediaClipMarker.formatTime) ?? "未设置")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                if store.pointA != nil {
                    Button("-0.5s") { store.nudgePointA(by: -0.5) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    Button("+0.5s") { store.nudgePointA(by: 0.5) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                Button("设为当前") {
                    store.setPointA(currentTime, mediaID: mediaID)
                }
                .buttonStyle(.bordered)
            }

            HStack {
                Text("终点 B")
                Spacer()
                Text(store.pointB.map(MediaClipMarker.formatTime) ?? "未设置")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                if store.pointB != nil {
                    Button("-0.5s") { store.nudgePointB(by: -0.5) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    Button("+0.5s") { store.nudgePointB(by: 0.5) }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                Button("设为当前") {
                    store.setPointB(currentTime, mediaID: mediaID)
                }
                .buttonStyle(.bordered)
            }

            if let a = store.pointA, store.pointB != nil {
                Toggle("启用循环", isOn: Binding(
                    get: { store.isLoopEnabled },
                    set: { _ in store.toggleLoop() }
                ))

                HStack {
                    Text("已循环次数")
                    Spacer()
                    Text("\(store.currentRepeatCount) 次")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Picker("循环上限", selection: Binding<Int>(
                    get: { store.maxRepeats ?? 0 },
                    set: { store.maxRepeats = $0 == 0 ? nil : $0 }
                )) {
                    Text("无限").tag(0)
                    ForEach([3, 5, 10, 20], id: \.self) { count in
                        Text("\(count) 次").tag(count)
                    }
                }

                Button("跳转到起点 A") {
                    onSeekTo(a)
                    dismiss()
                }

                Button("清除 AB 点", role: .destructive) {
                    store.clearABLoop()
                }
            }
        }
    }

    private func saveClipSection(start: TimeInterval, end: TimeInterval) -> some View {
        Section("保存为收藏片段") {
            TextField("片段名称（如 重点句型）", text: $clipTitle)
            Button {
                _ = store.saveClip(
                    mediaID: mediaID,
                    title: clipTitle,
                    startSeconds: start,
                    endSeconds: end
                )
                clipTitle = ""
            } label: {
                Label("保存当前区间", systemImage: "bookmark.fill")
            }
        }
    }

    private var savedClipsSection: some View {
        let mediaClips = store.clips(for: mediaID)
        return Section("已保存片段（\(mediaClips.count)）") {
            if mediaClips.isEmpty {
                Text("暂无已保存片段")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(mediaClips) { clip in
                    Button {
                        store.applyClip(clip)
                        onSeekTo(clip.startSeconds)
                        dismiss()
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(clip.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(clip.formattedRange)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if clip.repeatCount > 0 {
                                Text("已播 \(clip.repeatCount)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    for index in offsets where mediaClips.indices.contains(index) {
                        store.deleteClip(id: mediaClips[index].id)
                    }
                }
            }
        }
    }
}
