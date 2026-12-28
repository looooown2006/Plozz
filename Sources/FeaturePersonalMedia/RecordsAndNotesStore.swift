import Combine
import Foundation

public enum MediaRecordCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case video = "视频"
    case image = "图片"
    case audio = "音频"

    public var id: String { rawValue }
}

/// One watch/playback history entry displayed in the Records tab ("继续观看").
public struct WatchHistoryEntry: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public var fileName: String
    public var sourceName: String
    public var sourceKind: String
    public var category: MediaRecordCategory
    public var byteSize: Int64
    public var positionSeconds: TimeInterval
    public var durationSeconds: TimeInterval
    public var thumbnailURLString: String?
    public var mediaURLString: String?
    public var httpHeaders: [String: String]?
    public var lastPlayedAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        fileName: String,
        sourceName: String,
        sourceKind: String = "cloud",
        category: MediaRecordCategory = .video,
        byteSize: Int64 = 0,
        positionSeconds: TimeInterval = 0,
        durationSeconds: TimeInterval = 0,
        thumbnailURLString: String? = nil,
        mediaURLString: String? = nil,
        httpHeaders: [String: String]? = nil,
        lastPlayedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.fileName = fileName
        self.sourceName = sourceName
        self.sourceKind = sourceKind
        self.category = category
        self.byteSize = byteSize
        self.positionSeconds = positionSeconds
        self.durationSeconds = durationSeconds
        self.thumbnailURLString = thumbnailURLString
        self.mediaURLString = mediaURLString
        self.httpHeaders = httpHeaders
        self.lastPlayedAt = lastPlayedAt
    }

    public var progressRatio: Double {
        guard durationSeconds.isFinite, durationSeconds > 0, positionSeconds.isFinite else { return 0 }
        return min(1.0, max(0.0, positionSeconds / durationSeconds))
    }

    public var isCompleted: Bool {
        durationSeconds.isFinite && durationSeconds > 0 && progressRatio >= 0.95
    }

    public var remainingLabel: String {
        if isCompleted { return "已看完" }
        guard durationSeconds.isFinite, durationSeconds > 0 else { return "未播放" }
        let clampedPosition = positionSeconds.isFinite ? max(0, min(durationSeconds, positionSeconds)) : 0
        let remainMin = max(1, Int(((durationSeconds - clampedPosition) / 60.0).rounded()))
        return "还剩 \(remainMin) 分钟"
    }
}

/// Pre-grouped watch history section for Today / Yesterday / Earlier.
public struct HistoryDaySection: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public var items: [WatchHistoryEntry]

    public init(id: String, title: String, items: [WatchHistoryEntry]) {
        self.id = id
        self.title = title
        self.items = items
    }
}

/// A favorited folder or media shortcut ("收藏").
public struct FolderFavoriteEntry: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public var path: String
    public var sourceName: String
    public var isFolder: Bool
    public var isVideo: Bool
    public var addedAt: Date

    public init(
        id: String = UUID().uuidString,
        title: String,
        path: String,
        sourceName: String,
        isFolder: Bool = true,
        isVideo: Bool = false,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.path = path
        self.sourceName = sourceName
        self.isFolder = isFolder
        self.isVideo = isVideo
        self.addedAt = addedAt
    }
}

/// Timestamped note taken while watching a video ("视频笔记") with optional tags (P12).
public struct VideoNoteEntry: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let mediaID: String
    public var mediaTitle: String
    public var timestampSeconds: TimeInterval
    public var content: String
    public var tags: [String]
    public var createdAt: Date
    public var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, mediaID, mediaTitle, timestampSeconds, content, tags, createdAt, updatedAt
    }

    public init(
        id: String = UUID().uuidString,
        mediaID: String,
        mediaTitle: String,
        timestampSeconds: TimeInterval,
        content: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        tags: [String] = []
    ) {
        self.id = id
        self.mediaID = mediaID
        self.mediaTitle = mediaTitle
        self.timestampSeconds = timestampSeconds
        self.content = content
        self.tags = Self.normalizeTags(tags)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.mediaID = try container.decode(String.self, forKey: .mediaID)
        self.mediaTitle = try container.decode(String.self, forKey: .mediaTitle)
        self.timestampSeconds = try container.decode(TimeInterval.self, forKey: .timestampSeconds)
        self.content = try container.decode(String.self, forKey: .content)
        self.tags = Self.normalizeTags(try container.decodeIfPresent([String].self, forKey: .tags) ?? [])
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
    }

    public var formattedTimestamp: String {
        let safeSeconds = timestampSeconds.isFinite ? max(0, timestampSeconds) : 0
        // Checked conversion prevents runtime trap on finite overflow Doubles such as 1e100 (fixes PM-06).
        let total = Int(exactly: safeSeconds.rounded(.towardZero)) ?? 0
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    public static func normalizeTags(_ rawTags: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for raw in rawTags {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}

/// Unmatched media item queued for manual TMDB/title resolution ("未识别文件 -> 去处理").
public struct UnmatchedMediaFile: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var fileName: String
    public var relativePath: String
    public var sourceName: String
    public var byteSize: Int64
    public var manualTitleOverride: String?
    public var manualTMDBID: String?

    public init(
        id: String = UUID().uuidString,
        fileName: String,
        relativePath: String,
        sourceName: String,
        byteSize: Int64 = 0,
        manualTitleOverride: String? = nil,
        manualTMDBID: String? = nil
    ) {
        self.id = id
        self.fileName = fileName
        self.relativePath = relativePath
        self.sourceName = sourceName
        self.byteSize = byteSize
        self.manualTitleOverride = manualTitleOverride
        self.manualTMDBID = manualTMDBID
    }
}

/// Persisted manual match override produced when resolving an unmatched file.
public struct ResolvedMediaOverride: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let relativePath: String
    public let sourceName: String
    public let resolvedTitle: String
    public let tmdbID: String?
    public let resolvedAt: Date

    public init(
        id: String,
        relativePath: String,
        sourceName: String,
        resolvedTitle: String,
        tmdbID: String?,
        resolvedAt: Date = Date()
    ) {
        self.id = id
        self.relativePath = relativePath
        self.sourceName = sourceName
        self.resolvedTitle = resolvedTitle
        self.tmdbID = tmdbID
        self.resolvedAt = resolvedAt
    }
}

/// Reactive persistence store for Watch History, Folder Favorites, Video Notes, and Unmatched Files.
/// Uses O(1) dictionary lookups, incremental Today/Yesterday/Earlier bucket updates, pre-lowercased
/// search haystack caches, and zero-MainActor-I/O debounced atomic persistence (B069, B070, B071).
@MainActor
public final class PersonalMediaRecordsStore: ObservableObject {
    public static let shared = PersonalMediaRecordsStore()

    private enum Keys {
        static let history = "plozz.pm.history.v1"
        static let favorites = "plozz.pm.favorites.v1"
        static let notes = "plozz.pm.notes.v1"
        static let unmatched = "plozz.pm.unmatched.v1"
        static let overrides = "plozz.pm.resolved_overrides.v1"
    }

    @Published public private(set) var history: [WatchHistoryEntry] = []
    @Published public private(set) var favorites: [FolderFavoriteEntry] = []
    @Published public private(set) var notes: [VideoNoteEntry] = []
    @Published public private(set) var unmatchedFiles: [UnmatchedMediaFile] = []
    @Published public private(set) var resolvedOverrides: [String: ResolvedMediaOverride] = [:]

    /// Pre-grouped Today / Yesterday / Earlier sections updated incrementally on mutation.
    @Published public private(set) var cachedDaySections: [HistoryDaySection] = []
    /// Pre-aggregated category counts updated incrementally on mutation.
    @Published public private(set) var cachedCategoryCounts: [MediaRecordCategory: Int] = [
        .all: 0, .video: 0, .image: 0, .audio: 0
    ]
    /// Sorted unique tags across all video notes.
    @Published public private(set) var allNoteTags: [String] = []

    // O(1) lookup indices
    private var historyIndexByID: [String: Int] = [:]
    private var historyByID: [String: WatchHistoryEntry] = [:]
    private var favoritesIndexByID: [String: Int] = [:]
    private var notesIndexByID: [String: Int] = [:]
    private var unmatchedIndexByID: [String: Int] = [:]
    private var unmatchedKeySet: Set<String> = []

    // Pre-lowercased search caches for instant O(N) ASCII/UTF-8 substring checks without per-keystroke allocation
    private var historySearchCache: [String: String] = [:]
    private var favoritesSearchCache: [String: String] = [:]
    private var notesSearchCache: [String: String] = [:]
    private var cachedStartOfToday: Date = Calendar.current.startOfDay(for: Date())
    private var cachedStartOfYesterday: Date = Calendar.current.date(
        byAdding: .day,
        value: -1,
        to: Calendar.current.startOfDay(for: Date())
    ) ?? Calendar.current.startOfDay(for: Date())

    private let defaults: UserDefaults
    private let storageDirectory: URL?
    private let persistence: PersonalMediaPersistenceActor
    private var lastHistorySaveAt = Date.distantPast

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.storageDirectory = storageDirectory
        } else if defaults === UserDefaults.standard {
            self.storageDirectory = PersonalMediaPersistenceActor.defaultStorageDirectory()
        } else {
            self.storageDirectory = nil
        }

        let dir = self.storageDirectory
        self.history = PersonalMediaPersistenceActor.loadInitial(
            fileURL: dir?.appendingPathComponent("records_history.json"),
            legacyData: defaults.data(forKey: Keys.history)
        ) ?? []
        self.favorites = PersonalMediaPersistenceActor.loadInitial(
            fileURL: dir?.appendingPathComponent("records_favorites.json"),
            legacyData: defaults.data(forKey: Keys.favorites)
        ) ?? []
        self.notes = PersonalMediaPersistenceActor.loadInitial(
            fileURL: dir?.appendingPathComponent("records_notes.json"),
            legacyData: defaults.data(forKey: Keys.notes)
        ) ?? []
        self.unmatchedFiles = PersonalMediaPersistenceActor.loadInitial(
            fileURL: dir?.appendingPathComponent("records_unmatched.json"),
            legacyData: defaults.data(forKey: Keys.unmatched)
        ) ?? []
        self.resolvedOverrides = PersonalMediaPersistenceActor.loadInitial(
            fileURL: dir?.appendingPathComponent("records_overrides.json"),
            legacyData: defaults.data(forKey: Keys.overrides)
        ) ?? [:]

        rebuildAllIndexesAndCaches()
    }

    // MARK: - O(1) Lookups & Cached Queries

    /// O(1) lookup for a watch history entry by media ID.
    public func historyEntry(for id: String) -> WatchHistoryEntry? {
        historyByID[id]
    }

    /// O(1) lookup for a favorite entry by ID.
    public func favoriteEntry(for id: String) -> FolderFavoriteEntry? {
        guard let idx = favoritesIndexByID[id], favorites.indices.contains(idx) else { return nil }
        return favorites[idx]
    }

    /// O(1) lookup for a video note by ID.
    public func noteEntry(for id: String) -> VideoNoteEntry? {
        guard let idx = notesIndexByID[id], notes.indices.contains(idx) else { return nil }
        return notes[idx]
    }

    /// Returns cached Today/Yesterday/Earlier sections in O(1) when unfiltered,
    /// or filters against the pre-lowercased search cache when category/query filters are active.
    public func groupedHistory(
        category: MediaRecordCategory = .all,
        searchQuery: String = ""
    ) -> [HistoryDaySection] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if category == .all && trimmedQuery.isEmpty {
            return cachedDaySections
        }

        var result: [HistoryDaySection] = []
        result.reserveCapacity(cachedDaySections.count)
        for section in cachedDaySections {
            let matching = section.items.filter { entry in
                if category != .all && entry.category != category {
                    return false
                }
                if trimmedQuery.isEmpty { return true }
                let haystack = historySearchCache[entry.id] ?? Self.historySearchKey(for: entry)
                return haystack.contains(trimmedQuery)
            }
            if !matching.isEmpty {
                result.append(HistoryDaySection(id: section.id, title: section.title, items: matching))
            }
        }
        return result
    }

    /// Fast pre-lowercased search across favorites.
    public func filteredFavorites(searchQuery: String = "", videosFirst: Bool = true) -> [FolderFavoriteEntry] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [FolderFavoriteEntry]
        if query.isEmpty {
            filtered = favorites
        } else {
            filtered = favorites.filter { fav in
                let haystack = favoritesSearchCache[fav.id] ?? Self.favoriteSearchKey(for: fav)
                return haystack.contains(query)
            }
        }
        return filtered.sorted { lhs, rhs in
            if videosFirst && lhs.isVideo != rhs.isVideo {
                return lhs.isVideo && !rhs.isVideo
            }
            return lhs.addedAt > rhs.addedAt
        }
    }

    /// Fast pre-lowercased search across video notes with optional tag filter.
    public func filteredNotes(searchQuery: String = "", tag: String? = nil) -> [VideoNoteEntry] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return notes.filter { note in
            if let tag, !note.tags.contains(tag) {
                return false
            }
            if query.isEmpty { return true }
            let haystack = notesSearchCache[note.id] ?? Self.noteSearchKey(for: note)
            return haystack.contains(query)
        }
    }

    /// Refreshes Today/Yesterday/Earlier bucketing (e.g., when midnight passes while app stays open).
    public func refreshDateGrouping(now: Date = Date()) {
        updateDayBoundaries(now: now)
        rebuildHistoryDerivedCaches(now: now)
    }

    // MARK: - History

    /// O(1) fast-path progress update for an existing history entry during playback.
    public func updateProgress(
        id: String,
        positionSeconds: TimeInterval,
        durationSeconds: TimeInterval? = nil,
        lastPlayedAt: Date = Date()
    ) {
        guard let existingIndex = historyIndexByID[id] else { return }
        var updated = history[existingIndex]
        if positionSeconds.isFinite {
            updated.positionSeconds = max(0, positionSeconds)
        }
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 {
            updated.durationSeconds = durationSeconds
        }
        updated.lastPlayedAt = lastPlayedAt
        history[existingIndex] = updated
        historyByID[id] = updated
        historySearchCache[id] = Self.historySearchKey(for: updated)
        for sectionIndex in cachedDaySections.indices {
            if let itemIndex = cachedDaySections[sectionIndex].items.firstIndex(where: { $0.id == id }) {
                cachedDaySections[sectionIndex].items[itemIndex] = updated
                break
            }
        }
        let now = Date()
        if now.timeIntervalSince(lastHistorySaveAt) >= 0.2 {
            lastHistorySaveAt = now
            scheduleSave(history, key: Keys.history, fileName: "records_history.json")
        }
    }

    /// Fills a missing thumbnail URL on an existing history entry without modifying playback progress or recency.
    public func backfillThumbnailIfEmpty(id: String, thumbnailURLString: String) {
        let trimmed = thumbnailURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let existingIndex = historyIndexByID[id] else { return }
        let current = history[existingIndex]
        if let existing = current.thumbnailURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty {
            return
        }
        var updated = current
        updated.thumbnailURLString = trimmed
        history[existingIndex] = updated
        historyByID[id] = updated
        for sectionIndex in cachedDaySections.indices {
            if let itemIndex = cachedDaySections[sectionIndex].items.firstIndex(where: { $0.id == id }) {
                cachedDaySections[sectionIndex].items[itemIndex] = updated
                break
            }
        }
        scheduleSave(history, key: Keys.history, fileName: "records_history.json")
    }

    public func upsertHistory(_ entry: WatchHistoryEntry) {
        let now = Date()
        let todayStart = Calendar.current.startOfDay(for: now)
        if todayStart != cachedStartOfToday {
            updateDayBoundaries(now: now)
            rebuildDaySectionsOnly(now: now)
        }

        let searchKey = Self.historySearchKey(for: entry)
        historySearchCache[entry.id] = searchKey

        if let existingIdx = historyIndexByID[entry.id] {
            let oldEntry = history[existingIdx]
            let isNewestHead = history.count == 1 || entry.lastPlayedAt >= (history.first?.lastPlayedAt ?? .distantPast)

            if existingIdx == 0 && isNewestHead {
                // O(1) in-place update at head without array shifting or full day-bucket resort.
                history[0] = entry
                historyByID[entry.id] = entry
                if oldEntry.category != entry.category {
                    decrementCategoryCount(oldEntry.category)
                    incrementCategoryCount(entry.category)
                }
                if !incrementallyUpdateHeadDayBucket(entry) {
                    rebuildDaySectionsOnly(now: now)
                }
                scheduleSave(history, key: Keys.history, fileName: "records_history.json")
                return
            }

            // Existing entry moved to head (or chronological slot if backdated sync entry, B070).
            history.remove(at: existingIdx)
            let targetIdx = insertionIndex(for: entry.lastPlayedAt)
            history.insert(entry, at: targetIdx)
            let minChanged = min(existingIdx, targetIdx)
            let maxChanged = max(existingIdx, targetIdx)
            for idx in minChanged...maxChanged {
                historyIndexByID[history[idx].id] = idx
            }
            historyByID[entry.id] = entry
            if oldEntry.category != entry.category {
                decrementCategoryCount(oldEntry.category)
                incrementCategoryCount(entry.category)
            }
            if targetIdx == 0, incrementallyMoveToTodayHead(entry, previousDate: oldEntry.lastPlayedAt) {
                scheduleSave(history, key: Keys.history, fileName: "records_history.json")
                return
            }
            rebuildDaySectionsOnly(now: now)
            scheduleSave(history, key: Keys.history, fileName: "records_history.json")
            return
        }

        // New entry inserted in chronological order (fast O(1) check for head insertion).
        let targetIdx = insertionIndex(for: entry.lastPlayedAt)
        history.insert(entry, at: targetIdx)
        historyByID[entry.id] = entry
        for idx in targetIdx..<history.count {
            historyIndexByID[history[idx].id] = idx
        }
        incrementCategoryCount(entry.category)
        if targetIdx == 0 && entry.lastPlayedAt >= cachedStartOfToday {
            prependToTodayBucket(entry)
        } else {
            rebuildDaySectionsOnly(now: now)
        }
        scheduleSave(history, key: Keys.history, fileName: "records_history.json")
    }

    public func removeHistory(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        history.removeAll { ids.contains($0.id) }
        for id in ids {
            historySearchCache.removeValue(forKey: id)
        }
        rebuildHistoryIndexesAndCaches()
        scheduleSave(history, key: Keys.history, fileName: "records_history.json")
    }

    public func clearAllHistory() {
        guard !history.isEmpty else { return }
        history.removeAll()
        historyIndexByID.removeAll()
        historyByID.removeAll()
        historySearchCache.removeAll()
        cachedDaySections = []
        cachedCategoryCounts = [.all: 0, .video: 0, .image: 0, .audio: 0]
        scheduleSave(history, key: Keys.history, fileName: "records_history.json")
    }

    // MARK: - Favorites

    public func addFavorite(_ favorite: FolderFavoriteEntry) {
        if let existingIdx = favoritesIndexByID[favorite.id] {
            favorites.remove(at: existingIdx)
        }
        favorites.insert(favorite, at: 0)
        favoritesSearchCache[favorite.id] = Self.favoriteSearchKey(for: favorite)
        rebuildFavoritesIndex()
        scheduleSave(favorites, key: Keys.favorites, fileName: "records_favorites.json")
    }

    public func removeFavorites(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        favorites.removeAll { ids.contains($0.id) }
        for id in ids {
            favoritesSearchCache.removeValue(forKey: id)
        }
        rebuildFavoritesIndex()
        scheduleSave(favorites, key: Keys.favorites, fileName: "records_favorites.json")
    }

    // MARK: - Video Notes (P12)

    public func addNote(
        mediaID: String,
        mediaTitle: String,
        timestampSeconds: TimeInterval,
        content: String,
        tags: [String] = []
    ) {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let note = VideoNoteEntry(
            mediaID: mediaID,
            mediaTitle: mediaTitle,
            timestampSeconds: timestampSeconds,
            content: trimmed,
            tags: tags
        )
        notes.insert(note, at: 0)
        notesSearchCache[note.id] = Self.noteSearchKey(for: note)
        rebuildNotesIndexAndTags()
        scheduleSave(notes, key: Keys.notes, fileName: "records_notes.json")
    }

    public func updateNote(id: String, content: String, tags: [String]? = nil) {
        guard let idx = notesIndexByID[id] else { return }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        notes[idx].content = trimmed
        let tagsChanged: Bool
        if let tags {
            let normalized = VideoNoteEntry.normalizeTags(tags)
            tagsChanged = (normalized != notes[idx].tags)
            notes[idx].tags = normalized
        } else {
            tagsChanged = false
        }
        notes[idx].updatedAt = Date()
        notesSearchCache[id] = Self.noteSearchKey(for: notes[idx])
        if tagsChanged {
            rebuildAllNoteTags()
        }
        scheduleSave(notes, key: Keys.notes, fileName: "records_notes.json")
    }

    public func removeNotes(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        notes.removeAll { ids.contains($0.id) }
        for id in ids {
            notesSearchCache.removeValue(forKey: id)
        }
        rebuildNotesIndexAndTags()
        scheduleSave(notes, key: Keys.notes, fileName: "records_notes.json")
    }

    /// Exports video notes (optionally scoped to a single mediaID) as structured Markdown (P12).
    public func exportNotesMarkdown(forMediaID mediaID: String? = nil) -> String {
        let filtered = mediaID.map { id in notes.filter { $0.mediaID == id } } ?? notes
        guard !filtered.isEmpty else {
            return "# 视频笔记\n\n暂无笔记记录。\n"
        }

        var grouped: [String: [VideoNoteEntry]] = [:]
        var orderedTitles: [String] = []
        for note in filtered {
            if grouped[note.mediaTitle] == nil {
                orderedTitles.append(note.mediaTitle)
            }
            grouped[note.mediaTitle, default: []].append(note)
        }

        var lines: [String] = ["# 视频笔记", ""]
        for title in orderedTitles {
            lines.append("## \(title)")
            let entries = (grouped[title] ?? []).sorted { $0.timestampSeconds < $1.timestampSeconds }
            for entry in entries {
                let tagSuffix = entry.tags.isEmpty
                    ? ""
                    : " " + entry.tags.map { "#\($0)" }.joined(separator: " ")
                lines.append("- **[\(entry.formattedTimestamp)]** \(entry.content)\(tagSuffix)")
            }
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Unmatched Files

    public func addUnmatchedFile(_ file: UnmatchedMediaFile) {
        let compositeKey = "\(file.sourceName)::\(file.relativePath)"
        guard unmatchedKeySet.insert(compositeKey).inserted else { return }
        unmatchedIndexByID[file.id] = unmatchedFiles.count
        unmatchedFiles.append(file)
        scheduleSave(unmatchedFiles, key: Keys.unmatched, fileName: "records_unmatched.json")
    }

    public func resolveUnmatchedFile(id: String, title: String, tmdbID: String?) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }
        let trimmedTMDB = tmdbID?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let idx = unmatchedIndexByID[id], unmatchedFiles.indices.contains(idx) {
            let file = unmatchedFiles.remove(at: idx)
            unmatchedKeySet.remove("\(file.sourceName)::\(file.relativePath)")
            rebuildUnmatchedIndex()
            let override = ResolvedMediaOverride(
                id: file.id,
                relativePath: file.relativePath,
                sourceName: file.sourceName,
                resolvedTitle: trimmedTitle,
                tmdbID: (trimmedTMDB?.isEmpty == false) ? trimmedTMDB : nil
            )
            resolvedOverrides["\(file.sourceName)::\(file.relativePath)"] = override
            scheduleSave(unmatchedFiles, key: Keys.unmatched, fileName: "records_unmatched.json")
            scheduleSave(resolvedOverrides, key: Keys.overrides, fileName: "records_overrides.json")
        }
    }

    public func resetLocalLibraryIndex() {
        unmatchedFiles.removeAll()
        unmatchedIndexByID.removeAll()
        unmatchedKeySet.removeAll()
        resolvedOverrides.removeAll()
        scheduleSave(unmatchedFiles, key: Keys.unmatched, fileName: "records_unmatched.json")
        scheduleSave(resolvedOverrides, key: Keys.overrides, fileName: "records_overrides.json")
    }

    /// Bulk-replaces records from an imported backup snapshot while keeping indexes consistent (N078).
    public func restoreFromBackup(
        history: [WatchHistoryEntry],
        favorites: [FolderFavoriteEntry],
        notes: [VideoNoteEntry]
    ) {
        self.history = history.sorted { $0.lastPlayedAt > $1.lastPlayedAt }
        self.favorites = favorites.sorted { $0.addedAt > $1.addedAt }
        self.notes = notes.sorted { $0.updatedAt > $1.updatedAt }
        rebuildAllIndexesAndCaches()
        scheduleSave(self.history, key: Keys.history, fileName: "records_history.json")
        scheduleSave(self.favorites, key: Keys.favorites, fileName: "records_favorites.json")
        scheduleSave(self.notes, key: Keys.notes, fileName: "records_notes.json")
    }

    /// Awaits all pending debounced background writes.
    public func flushPersistence() async {
        await persistence.flush(key: Keys.history)
        await persistence.flush(key: Keys.favorites)
        await persistence.flush(key: Keys.notes)
        await persistence.flush(key: Keys.unmatched)
        await persistence.flush(key: Keys.overrides)
    }

    // MARK: - Private Indexing & Caches

    private func insertionIndex(for date: Date) -> Int {
        guard let first = history.first else { return 0 }
        if date >= first.lastPlayedAt { return 0 }
        var low = 0
        var high = history.count
        while low < high {
            let mid = low + (high - low) / 2
            if history[mid].lastPlayedAt > date {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    private func updateDayBoundaries(now: Date) {
        let cal = Calendar.current
        cachedStartOfToday = cal.startOfDay(for: now)
        cachedStartOfYesterday = cal.date(byAdding: .day, value: -1, to: cachedStartOfToday) ?? cachedStartOfToday
    }

    private func incrementallyUpdateHeadDayBucket(_ entry: WatchHistoryEntry) -> Bool {
        guard entry.lastPlayedAt >= cachedStartOfToday,
              !cachedDaySections.isEmpty,
              cachedDaySections[0].id == "today",
              cachedDaySections[0].items.first?.id == entry.id else {
            return false
        }
        cachedDaySections[0].items[0] = entry
        return true
    }

    private func incrementallyMoveToTodayHead(_ entry: WatchHistoryEntry, previousDate: Date) -> Bool {
        guard entry.lastPlayedAt >= cachedStartOfToday else { return false }
        let oldBucketID: String
        if previousDate >= cachedStartOfToday {
            oldBucketID = "today"
        } else if previousDate >= cachedStartOfYesterday {
            oldBucketID = "yesterday"
        } else {
            oldBucketID = "earlier"
        }
        var sections = cachedDaySections
        if let sectionIdx = sections.firstIndex(where: { $0.id == oldBucketID }) {
            sections[sectionIdx].items.removeAll { $0.id == entry.id }
            if sections[sectionIdx].items.isEmpty {
                sections.remove(at: sectionIdx)
            }
        }
        if let todayIdx = sections.firstIndex(where: { $0.id == "today" }) {
            sections[todayIdx].items.insert(entry, at: 0)
        } else {
            sections.insert(HistoryDaySection(id: "today", title: "今天", items: [entry]), at: 0)
        }
        cachedDaySections = sections
        return true
    }

    private func prependToTodayBucket(_ entry: WatchHistoryEntry) {
        var sections = cachedDaySections
        if !sections.isEmpty, sections[0].id == "today" {
            sections[0].items.insert(entry, at: 0)
        } else {
            sections.insert(HistoryDaySection(id: "today", title: "今天", items: [entry]), at: 0)
        }
        cachedDaySections = sections
    }

    private func rebuildAllIndexesAndCaches() {
        updateDayBoundaries(now: Date())
        rebuildHistoryIndexesAndCaches()
        rebuildFavoritesIndex()
        rebuildNotesIndexAndTags()
        rebuildUnmatchedIndex()
        unmatchedKeySet = Set(unmatchedFiles.map { "\($0.sourceName)::\($0.relativePath)" })
    }

    private func rebuildHistoryIndexesAndCaches() {
        var idxMap: [String: Int] = [:]
        var entryMap: [String: WatchHistoryEntry] = [:]
        var searchMap: [String: String] = [:]
        idxMap.reserveCapacity(history.count)
        entryMap.reserveCapacity(history.count)
        searchMap.reserveCapacity(history.count)
        for (idx, item) in history.enumerated() {
            idxMap[item.id] = idx
            entryMap[item.id] = item
            searchMap[item.id] = Self.historySearchKey(for: item)
        }
        historyIndexByID = idxMap
        historyByID = entryMap
        historySearchCache = searchMap
        rebuildHistoryDerivedCaches()
    }

    private func rebuildHistoryDerivedCaches(now: Date = Date()) {
        var counts: [MediaRecordCategory: Int] = [.all: history.count, .video: 0, .image: 0, .audio: 0]
        for item in history {
            counts[item.category, default: 0] += 1
        }
        cachedCategoryCounts = counts
        rebuildDaySectionsOnly(now: now)
    }

    private func rebuildDaySectionsOnly(now: Date = Date()) {
        updateDayBoundaries(now: now)
        let startOfToday = cachedStartOfToday
        let startOfYesterday = cachedStartOfYesterday

        var today: [WatchHistoryEntry] = []
        var yesterday: [WatchHistoryEntry] = []
        var earlier: [WatchHistoryEntry] = []

        for item in history {
            if item.lastPlayedAt >= startOfToday {
                today.append(item)
            } else if item.lastPlayedAt >= startOfYesterday {
                yesterday.append(item)
            } else {
                earlier.append(item)
            }
        }

        var sections: [HistoryDaySection] = []
        if !today.isEmpty {
            sections.append(HistoryDaySection(id: "today", title: "今天", items: today))
        }
        if !yesterday.isEmpty {
            sections.append(HistoryDaySection(id: "yesterday", title: "昨天", items: yesterday))
        }
        if !earlier.isEmpty {
            sections.append(HistoryDaySection(id: "earlier", title: "更早", items: earlier))
        }
        cachedDaySections = sections
    }

    private func incrementCategoryCount(_ category: MediaRecordCategory) {
        cachedCategoryCounts[.all, default: 0] += 1
        if category != .all {
            cachedCategoryCounts[category, default: 0] += 1
        }
    }

    private func decrementCategoryCount(_ category: MediaRecordCategory) {
        cachedCategoryCounts[.all] = max(0, (cachedCategoryCounts[.all] ?? 0) - 1)
        if category != .all {
            cachedCategoryCounts[category] = max(0, (cachedCategoryCounts[category] ?? 0) - 1)
        }
    }

    private func rebuildFavoritesIndex() {
        var map: [String: Int] = [:]
        var searchMap: [String: String] = [:]
        map.reserveCapacity(favorites.count)
        searchMap.reserveCapacity(favorites.count)
        for (idx, item) in favorites.enumerated() {
            map[item.id] = idx
            searchMap[item.id] = Self.favoriteSearchKey(for: item)
        }
        favoritesIndexByID = map
        favoritesSearchCache = searchMap
    }

    private func rebuildNotesIndexAndTags() {
        var map: [String: Int] = [:]
        var searchMap: [String: String] = [:]
        map.reserveCapacity(notes.count)
        searchMap.reserveCapacity(notes.count)
        for (idx, item) in notes.enumerated() {
            map[item.id] = idx
            searchMap[item.id] = Self.noteSearchKey(for: item)
        }
        notesIndexByID = map
        notesSearchCache = searchMap
        rebuildAllNoteTags()
    }

    private func rebuildUnmatchedIndex() {
        var map: [String: Int] = [:]
        map.reserveCapacity(unmatchedFiles.count)
        for (idx, item) in unmatchedFiles.enumerated() {
            map[item.id] = idx
        }
        unmatchedIndexByID = map
    }

    private func rebuildAllNoteTags() {
        var set: Set<String> = []
        for note in notes {
            for tag in note.tags {
                set.insert(tag)
            }
        }
        allNoteTags = set.sorted()
    }

    private static func historySearchKey(for entry: WatchHistoryEntry) -> String {
        "\(entry.fileName)\u{0}\(entry.title)\u{0}\(entry.sourceName)".lowercased()
    }

    private static func favoriteSearchKey(for fav: FolderFavoriteEntry) -> String {
        "\(fav.title)\u{0}\(fav.path)\u{0}\(fav.sourceName)".lowercased()
    }

    private static func noteSearchKey(for note: VideoNoteEntry) -> String {
        let tagsJoined = note.tags.joined(separator: " ")
        return "\(note.mediaTitle)\u{0}\(note.content)\u{0}\(tagsJoined)".lowercased()
    }

    private func scheduleSave<T: Encodable & Sendable>(_ value: T, key: String, fileName: String) {
        let targetURL = storageDirectory?.appendingPathComponent(fileName)
        let actor = persistence
        if let targetURL {
            // Zero-MainActor-I/O atomic file persistence on background actor (B069).
            Task {
                await actor.scheduleSave(value, key: key, fileURL: targetURL, onEncoded: nil)
            }
        } else {
            // Fallback for custom ephemeral UserDefaults suites without a storage directory.
            Task { [weak self] in
                await actor.scheduleSave(value, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in
                        self?.defaults.set(data, forKey: key)
                    }
                }
            }
        }
    }
}
