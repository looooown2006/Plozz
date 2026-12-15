import Foundation
import SwiftUI
import MediaTransportCloudDrive

// MARK: - N078: MediaBackupExportService

/// Versioned portable backup archive for watch history, favorites, notes, playlists, and settings (N078).
public struct MediaBackupPayload: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let exportedAt: Date
    public let history: [WatchHistoryEntry]
    public let favorites: [FolderFavoriteEntry]
    public let notes: [VideoNoteEntry]
    public let collections: [CustomMediaCollection]
    public let playbackPreferences: EnhancedPlaybackPreferences
    public let generalPreferences: GeneralMediaPreferences

    public init(
        schemaVersion: Int = MediaBackupPayload.currentSchemaVersion,
        exportedAt: Date = Date(),
        history: [WatchHistoryEntry],
        favorites: [FolderFavoriteEntry],
        notes: [VideoNoteEntry],
        collections: [CustomMediaCollection],
        playbackPreferences: EnhancedPlaybackPreferences,
        generalPreferences: GeneralMediaPreferences
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.history = history
        self.favorites = favorites
        self.notes = notes
        self.collections = collections
        self.playbackPreferences = playbackPreferences
        self.generalPreferences = generalPreferences
    }
}

public enum MediaBackupError: LocalizedError, Sendable {
    case unsupportedSchemaVersion(Int)
    case invalidUTF8
    case invalidPayload

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let v):
            return "不支持的备份版本（v\(v)）"
        case .invalidUTF8:
            return "备份数据编码无效"
        case .invalidPayload:
            return "备份数据包含非法或损坏的播放进度字段"
        }
    }
}

/// Exports and imports personal media state as versioned JSON or CSV (N078).
public enum MediaBackupExportService {
    @MainActor
    public static func makeBackupPayload(
        recordsStore: PersonalMediaRecordsStore = .shared,
        collectionsStore: CustomCollectionStore = .shared,
        preferencesStore: PersonalMediaPreferencesStore = .shared
    ) -> MediaBackupPayload {
        MediaBackupPayload(
            history: recordsStore.history,
            favorites: recordsStore.favorites,
            notes: recordsStore.notes,
            collections: collectionsStore.collections,
            playbackPreferences: preferencesStore.playback,
            generalPreferences: preferencesStore.general
        )
    }

    public static func encodeJSON(_ payload: MediaBackupPayload) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    public static func decodeJSON(_ data: Data) throws -> MediaBackupPayload {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let payload = try decoder.decode(MediaBackupPayload.self, from: data)
        guard payload.schemaVersion >= 1, payload.schemaVersion <= MediaBackupPayload.currentSchemaVersion else {
            throw MediaBackupError.unsupportedSchemaVersion(payload.schemaVersion)
        }
        guard payload.history.allSatisfy({ $0.positionSeconds.isFinite && $0.positionSeconds >= 0 && $0.durationSeconds.isFinite && $0.durationSeconds >= 0 }) else {
            throw MediaBackupError.invalidPayload
        }
        return payload
    }

    @MainActor
    public static func importJSON(
        _ data: Data,
        into recordsStore: PersonalMediaRecordsStore = .shared,
        collectionsStore: CustomCollectionStore = .shared,
        preferencesStore: PersonalMediaPreferencesStore = .shared
    ) throws -> MediaBackupPayload {
        let payload = try decodeJSON(data)
        recordsStore.restoreFromBackup(
            history: payload.history,
            favorites: payload.favorites,
            notes: payload.notes
        )
        collectionsStore.replaceAll(payload.collections)
        preferencesStore.playback = payload.playbackPreferences
        preferencesStore.general = payload.generalPreferences
        return payload
    }

    /// Exports watch history as RFC-4180 escaped CSV for spreadsheet analysis.
    public static func exportHistoryCSV(_ history: [WatchHistoryEntry]) -> String {
        let formatter = ISO8601DateFormatter()
        var lines: [String] = ["id,title,fileName,sourceName,sourceKind,category,positionSeconds,durationSeconds,completed,lastPlayedAt"]
        lines.reserveCapacity(history.count + 1)
        for item in history {
            let row = [
                csvEscape(item.id),
                csvEscape(item.title),
                csvEscape(item.fileName),
                csvEscape(item.sourceName),
                csvEscape(item.sourceKind),
                csvEscape(item.category.rawValue),
                String(format: "%.1f", item.positionSeconds),
                String(format: "%.1f", item.durationSeconds),
                item.isCompleted ? "true" : "false",
                csvEscape(formatter.string(from: item.lastPlayedAt))
            ].joined(separator: ",")
            lines.append(row)
        }
        return lines.joined(separator: "\n")
    }

    private static func csvEscape(_ raw: String) -> String {
        if raw.contains(",") || raw.contains("\"") || raw.contains("\n") || raw.contains("\r") {
            return "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return raw
    }
}

// MARK: - N079: VideoNoteFlashcardExporter

/// Exports timestamped video notes to Anki TSV flashcards or Markdown study sheets (N079).
public enum VideoNoteFlashcardExporter {
    /// Produces tab-separated Anki import text: `Front\tBack\tTags`.
    public static func exportAnkiTSV(notes: [VideoNoteEntry]) -> String {
        guard !notes.isEmpty else { return "" }
        let sorted = notes.sorted {
            if $0.mediaTitle != $1.mediaTitle { return $0.mediaTitle < $1.mediaTitle }
            return $0.timestampSeconds < $1.timestampSeconds
        }
        return sorted.map { note in
            let front = sanitizeTSV("\(note.mediaTitle) [\(note.formattedTimestamp)]")
            let back = sanitizeTSV(note.content)
            let tags = note.tags.map { $0.replacingOccurrences(of: " ", with: "_") }.joined(separator: " ")
            return "\(front)\t\(back)\t\(tags)"
        }.joined(separator: "\n")
    }

    /// Produces a structured Markdown study sheet grouped by video title with review checkboxes.
    public static func exportMarkdownStudySheet(notes: [VideoNoteEntry], sheetTitle: String = "视频学习笔记") -> String {
        guard !notes.isEmpty else {
            return "# \(sheetTitle)\n\n暂无笔记。\n"
        }
        var grouped: [String: [VideoNoteEntry]] = [:]
        var titles: [String] = []
        for note in notes {
            if grouped[note.mediaTitle] == nil {
                titles.append(note.mediaTitle)
            }
            grouped[note.mediaTitle, default: []].append(note)
        }

        var lines: [String] = ["# \(sheetTitle)", ""]
        for title in titles {
            lines.append("## \(title)")
            let entries = (grouped[title] ?? []).sorted { $0.timestampSeconds < $1.timestampSeconds }
            for entry in entries {
                let tags = entry.tags.isEmpty ? "" : " " + entry.tags.map { "`#\($0)`" }.joined(separator: " ")
                lines.append("- [ ] **[\(entry.formattedTimestamp)]** \(entry.content)\(tags)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    private static func sanitizeTSV(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r\n", with: "<br>")
            .replacingOccurrences(of: "\n", with: "<br>")
            .replacingOccurrences(of: "\r", with: "<br>")
    }
}

// MARK: - N082: SyncConflictResolver

public enum SyncMergeStrategy: String, Codable, CaseIterable, Identifiable, Sendable {
    case latestTimestamp = "按最新更新时间"
    case furthestProgress = "按最远观看进度"

    public var id: String { rawValue }
}

public struct PlaybackProgressRecord: Codable, Hashable, Sendable {
    public let mediaID: String
    public let positionSeconds: TimeInterval
    public let durationSeconds: TimeInterval
    public let updatedAt: Date
    public let origin: String

    public init(
        mediaID: String,
        positionSeconds: TimeInterval,
        durationSeconds: TimeInterval,
        updatedAt: Date,
        origin: String
    ) {
        self.mediaID = mediaID
        self.positionSeconds = positionSeconds.isFinite ? max(0, positionSeconds) : 0
        self.durationSeconds = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        self.updatedAt = updatedAt
        self.origin = origin
    }
}

/// Deterministic conflict resolver merging iCloud, Trakt, and local playback progress (N082).
public enum SyncConflictResolver {
    public static func resolve(
        local: PlaybackProgressRecord,
        remote: PlaybackProgressRecord,
        strategy: SyncMergeStrategy
    ) -> PlaybackProgressRecord {
        let localPos = local.positionSeconds.isFinite ? max(0, local.positionSeconds) : 0
        let remotePos = remote.positionSeconds.isFinite ? max(0, remote.positionSeconds) : 0
        switch strategy {
        case .latestTimestamp:
            if remote.updatedAt > local.updatedAt {
                return remote
            }
            if local.updatedAt > remote.updatedAt {
                return local
            }
            return remotePos > localPos ? remote : local
        case .furthestProgress:
            if remotePos > localPos {
                return remote
            }
            if localPos > remotePos {
                return local
            }
            return remote.updatedAt >= local.updatedAt ? remote : local
        }
    }

    /// Merges multiple remote/local lists keyed by `mediaID` in O(N).
    public static func mergeAll(
        local: [PlaybackProgressRecord],
        remote: [PlaybackProgressRecord],
        strategy: SyncMergeStrategy
    ) -> [PlaybackProgressRecord] {
        var merged: [String: PlaybackProgressRecord] = [:]
        merged.reserveCapacity(local.count + remote.count)
        for item in local {
            if let existing = merged[item.mediaID] {
                merged[item.mediaID] = resolve(local: existing, remote: item, strategy: strategy)
            } else {
                merged[item.mediaID] = item
            }
        }
        for item in remote {
            if let existing = merged[item.mediaID] {
                merged[item.mediaID] = resolve(local: existing, remote: item, strategy: strategy)
            } else {
                merged[item.mediaID] = item
            }
        }
        return merged.values.sorted { $0.updatedAt > $1.updatedAt }
    }
}

// MARK: - N083: QuickBookmarkClipCapture

public struct CapturedBookmarkMetadata: Equatable, Hashable, Sendable {
    public let mediaID: String
    public let mediaTitle: String
    public let timestampSeconds: TimeInterval
    public let clipStartSeconds: TimeInterval
    public let clipEndSeconds: TimeInterval
    public let caption: String
    public let tags: [String]

    public init(
        mediaID: String,
        mediaTitle: String,
        timestampSeconds: TimeInterval,
        clipStartSeconds: TimeInterval,
        clipEndSeconds: TimeInterval,
        caption: String,
        tags: [String]
    ) {
        self.mediaID = mediaID
        self.mediaTitle = mediaTitle
        self.timestampSeconds = timestampSeconds
        self.clipStartSeconds = clipStartSeconds
        self.clipEndSeconds = clipEndSeconds
        self.caption = caption
        self.tags = tags
    }
}

/// One-tap timestamped frame/clip metadata capture into Video Notes & optional AB Clip bookmark (N083).
public enum QuickBookmarkClipCapture {
    @MainActor
    @discardableResult
    public static func capture(
        mediaID: String,
        mediaTitle: String,
        timestampSeconds: TimeInterval,
        durationSeconds: TimeInterval = 0,
        subtitleSnippet: String? = nil,
        windowSeconds: TimeInterval = 10,
        alsoSaveClip: Bool = false,
        recordsStore: PersonalMediaRecordsStore = .shared,
        abLoopStore: ABLoopAndClipsStore = .shared
    ) -> CapturedBookmarkMetadata {
        let safeTime = timestampSeconds.isFinite ? max(0, timestampSeconds) : 0
        let halfWindow = max(1, windowSeconds / 2)
        let clipStart = max(0, safeTime - halfWindow)
        let upperBound = (durationSeconds.isFinite && durationSeconds > 0) ? durationSeconds : (safeTime + halfWindow)
        let clipEnd = max(clipStart + 0.5, min(upperBound, safeTime + halfWindow))

        let trimmedSnippet = subtitleSnippet?.trimmingCharacters(in: .whitespacesAndNewlines)
        let caption: String
        if let trimmedSnippet, !trimmedSnippet.isEmpty {
            caption = "瞬间书签：\(trimmedSnippet)"
        } else {
            caption = "瞬间书签（\(MediaClipMarker.formatTime(safeTime))）"
        }

        let tags = ["书签", "片段"]
        recordsStore.addNote(
            mediaID: mediaID,
            mediaTitle: mediaTitle,
            timestampSeconds: safeTime,
            content: caption,
            tags: tags
        )

        if alsoSaveClip {
            _ = abLoopStore.saveClip(
                mediaID: mediaID,
                title: caption,
                startSeconds: clipStart,
                endSeconds: clipEnd
            )
        }

        return CapturedBookmarkMetadata(
            mediaID: mediaID,
            mediaTitle: mediaTitle,
            timestampSeconds: safeTime,
            clipStartSeconds: clipStart,
            clipEndSeconds: clipEnd,
            caption: caption,
            tags: tags
        )
    }
}

// MARK: - N085: OfflineDownloadsCenterView

/// Live offline download queue manager UI wired to `OfflineDownloadManager` (N085).
public struct OfflineDownloadsCenterView: View {
    private let manager: OfflineDownloadManager
    @State private var snapshot = OfflineDownloadSnapshot(
        tasks: [],
        activeCount: 0,
        totalBytesPerSecond: 0,
        speedLimitBytesPerSecond: nil
    )
    @State private var activePlaybackItem: DirectPlaybackItem?
    @State private var selectedSpeedLimitMB: Int = 0

    public init(manager: OfflineDownloadManager = .shared) {
        self.manager = manager
    }

    public var body: some View {
        List {
            summarySection
            speedLimitSection
            tasksSection
        }
        .navigationTitle("离线下载")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            let stream = await manager.progressStream()
            for await next in stream {
                guard !Task.isCancelled else { break }
                snapshot = next
                if let limit = next.speedLimitBytesPerSecond {
                    selectedSpeedLimitMB = Int(limit / (1024 * 1024))
                } else {
                    selectedSpeedLimitMB = 0
                }
            }
        }
        #if os(iOS) || os(tvOS)
        .fullScreenCover(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item)
        }
        #else
        .sheet(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item)
        }
        #endif
    }

    private var summarySection: some View {
        Section("队列状态") {
            HStack {
                Label("进行中", systemImage: "arrow.down.circle.fill")
                Spacer()
                Text("\(snapshot.activeCount) 项")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HStack {
                Label("当前速度", systemImage: "speedometer")
                Spacer()
                Text(formatSpeed(snapshot.totalBytesPerSecond))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private var speedLimitSection: some View {
        Section("限速") {
            Picker("下载速度上限", selection: $selectedSpeedLimitMB) {
                Text("不限速").tag(0)
                Text("2 MB/s").tag(2)
                Text("5 MB/s").tag(5)
                Text("10 MB/s").tag(10)
                Text("20 MB/s").tag(20)
            }
            .onChange(of: selectedSpeedLimitMB) { _, newMB in
                let bytes: Int64? = newMB > 0 ? Int64(newMB) * 1024 * 1024 : nil
                Task { await manager.setSpeedLimit(bytesPerSecond: bytes) }
            }
        }
    }

    private var tasksSection: some View {
        Section("下载任务（\(snapshot.tasks.count)）") {
            if snapshot.tasks.isEmpty {
                ContentUnavailableView("暂无离线任务", systemImage: "arrow.down.doc")
            } else {
                ForEach(snapshot.tasks) { record in
                    OfflineDownloadTaskRow(
                        record: record,
                        onPause: { Task { await manager.pause(id: record.id) } },
                        onResume: { Task { await manager.resume(id: record.id) } },
                        onPlay: {
                            activePlaybackItem = DirectPlaybackItem(
                                id: "offline::\(record.id.uuidString)",
                                title: URL(fileURLWithPath: record.fileName).deletingPathExtension().lastPathComponent,
                                fileName: record.fileName,
                                url: record.destinationURL,
                                sourceName: "离线下载",
                                sourceKind: "offline",
                                byteSize: record.totalBytes
                            )
                        },
                        onRemove: { Task { await manager.remove(id: record.id) } }
                    )
                }
            }
        }
    }

    private func formatSpeed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond > 1 else { return "0 KB/s" }
        return "\(ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file))/s"
    }
}

private struct OfflineDownloadTaskRow: View {
    let record: OfflineDownloadTaskRecord
    let onPause: () -> Void
    let onResume: () -> Void
    let onPlay: () -> Void
    let onRemove: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(record.fileName)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Text(stateLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(stateColor)
            }

            ProgressView(value: record.fraction)
            if record.state == .failed, let err = record.errorMessage, !err.isEmpty {
                Text(err).font(.caption2).foregroundStyle(.red).lineLimit(3)
            }

            HStack {
                Text("\(Int(record.fraction * 100))% · \(ByteCountFormatter.string(fromByteCount: record.downloadedBytes, countStyle: .file))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                actionButtons
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 10) {
            switch record.state {
            case .downloading, .queued:
                Button("暂停", action: onPause)
                    .font(.caption)
                    .buttonStyle(.bordered)
            case .paused, .failed:
                Button("继续", action: onResume)
                    .font(.caption)
                    .buttonStyle(.bordered)
            case .completed:
                Button("播放", action: onPlay)
                    .font(.caption)
                    .buttonStyle(.borderedProminent)
                    .tint(PersonalMediaButtonTheme.primaryBlue)
                    .foregroundStyle(.white)
            case .cancelled:
                EmptyView()
            }
            Button(role: .destructive, action: onRemove) {
                Image(systemName: "trash")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
        }
    }

    private var stateLabel: String {
        switch record.state {
        case .queued: return "等待中"
        case .downloading: return "下载中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        }
    }

    private var stateColor: Color {
        switch record.state {
        case .downloading: return .blue
        case .completed: return .green
        case .failed: return .red
        default: return .secondary
        }
    }
}
