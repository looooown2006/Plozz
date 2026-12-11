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
        let safeSeconds = timestampSeconds.isFinite ? timestampSeconds : 0
        let total = max(0, Int(safeSeconds))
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
/// Uses O(1) ID indexes, cached pre-grouped day sections / category counts, and debounced off-MainActor atomic writes.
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
    private var unmatchedKeySet: Set<String> = []

    private let defaults: UserDefaults
    private let storageDirectory: URL?
    private let persistence: PersonalMediaPersistenceActor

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

    /// Returns cached Today/Yesterday/Earlier sections in O(1) when unfiltered,
    /// or computes filtered sections when category/query filters are active.
    public func groupedHistory(
        category: MediaRecordCategory = .all,
        searchQuery: String = ""
    ) -> [HistoryDaySection] {
        let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if category == .all && trimmedQuery.isEmpty {
            return cachedDaySections
        }

        var result: [HistoryDaySection] = []
        result.reserveCapacity(cachedDaySections.count)
        for section in cachedDaySections {
            let matching = section.items.filter { entry in
                let matchesCat = (category == .all || entry.category == category)
                guard matchesCat else { return false }
                if trimmedQuery.isEmpty { return true }
                return entry.fileName.localizedCaseInsensitiveContains(trimmedQuery)
                    || entry.title.localizedCaseInsensitiveContains(trimmedQuery)
                    || entry.sourceName.localizedCaseInsensitiveContains(trimmedQuery)
            }
            if !matching.isEmpty {
                result.append(HistoryDaySection(id: section.id, title: section.title, items: matching))
            }
        }
        return result
    }

    /// Refreshes Today/Yesterday/Earlier bucketing (e.g., when midnight passes while app stays open).
    public func refreshDateGrouping(now: Date = Date()) {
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
        upsertHistory(updated)
    }

    public func upsertHistory(_ entry: WatchHistoryEntry) {
        if let existingIdx = historyIndexByID[entry.id] {
            let oldEntry = history[existingIdx]
            if existingIdx == 0 {
                // O(1) in-place update at head without array shifting.
                history[0] = entry
                historyByID[entry.id] = entry
                if oldEntry.category != entry.category {
                    decrementCategoryCount(oldEntry.category)
                    incrementCategoryCount(entry.category)
                }
                let startOfToday = Calendar.current.startOfDay(for: Date())
                if !cachedDaySections.isEmpty,
                   cachedDaySections[0].id == "today",
                   cachedDaySections[0].items.first?.id == entry.id,
                   entry.lastPlayedAt >= startOfToday {
                    cachedDaySections[0].items[0] = entry
                } else {
                    rebuildDaySectionsOnly()
                }
                scheduleSave(history, key: Keys.history, fileName: "records_history.json")
                return
            } else {
                history.remove(at: existingIdx)
                history.insert(entry, at: 0)
                for idx in 0...existingIdx {
                    historyIndexByID[history[idx].id] = idx
                }
                historyByID[entry.id] = entry
                if oldEntry.category != entry.category {
                    decrementCategoryCount(oldEntry.category)
                    incrementCategoryCount(entry.category)
                }
                rebuildDaySectionsOnly()
                scheduleSave(history, key: Keys.history, fileName: "records_history.json")
                return
            }
        }

        // New entry inserted at head.
        history.insert(entry, at: 0)
        historyByID[entry.id] = entry
        for idx in history.indices {
            historyIndexByID[history[idx].id] = idx
        }
        incrementCategoryCount(entry.category)
        rebuildDaySectionsOnly()
        scheduleSave(history, key: Keys.history, fileName: "records_history.json")
    }

    public func removeHistory(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        history.removeAll { ids.contains($0.id) }
        rebuildHistoryIndexesAndCaches()
        scheduleSave(history, key: Keys.history, fileName: "records_history.json")
    }

    public func clearAllHistory() {
        guard !history.isEmpty else { return }
        history.removeAll()
        historyIndexByID.removeAll()
        historyByID.removeAll()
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
        rebuildFavoritesIndex()
        scheduleSave(favorites, key: Keys.favorites, fileName: "records_favorites.json")
    }

    public func removeFavorites(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        favorites.removeAll { ids.contains($0.id) }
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
        rebuildNotesIndexAndTags()
        scheduleSave(notes, key: Keys.notes, fileName: "records_notes.json")
    }

    public func updateNote(id: String, content: String, tags: [String]? = nil) {
        guard let idx = notesIndexByID[id] else { return }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        notes[idx].content = trimmed
        if let tags {
            notes[idx].tags = VideoNoteEntry.normalizeTags(tags)
        }
        notes[idx].updatedAt = Date()
        rebuildAllNoteTags()
        scheduleSave(notes, key: Keys.notes, fileName: "records_notes.json")
    }

    public func removeNotes(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        notes.removeAll { ids.contains($0.id) }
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
        unmatchedFiles.append(file)
        scheduleSave(unmatchedFiles, key: Keys.unmatched, fileName: "records_unmatched.json")
    }

    public func resolveUnmatchedFile(id: String, title: String, tmdbID: String?) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }
        let trimmedTMDB = tmdbID?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let idx = unmatchedFiles.firstIndex(where: { $0.id == id }) {
            let file = unmatchedFiles.remove(at: idx)
            unmatchedKeySet.remove("\(file.sourceName)::\(file.relativePath)")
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
        unmatchedKeySet.removeAll()
        resolvedOverrides.removeAll()
        scheduleSave(unmatchedFiles, key: Keys.unmatched, fileName: "records_unmatched.json")
        scheduleSave(resolvedOverrides, key: Keys.overrides, fileName: "records_overrides.json")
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

    private func rebuildAllIndexesAndCaches() {
        rebuildHistoryIndexesAndCaches()
        rebuildFavoritesIndex()
        rebuildNotesIndexAndTags()
        unmatchedKeySet = Set(unmatchedFiles.map { "\($0.sourceName)::\($0.relativePath)" })
    }

    private func rebuildHistoryIndexesAndCaches() {
        var idxMap: [String: Int] = [:]
        var entryMap: [String: WatchHistoryEntry] = [:]
        idxMap.reserveCapacity(history.count)
        entryMap.reserveCapacity(history.count)
        for (idx, item) in history.enumerated() {
            idxMap[item.id] = idx
            entryMap[item.id] = item
        }
        historyIndexByID = idxMap
        historyByID = entryMap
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
        let cal = Calendar.current
        let startOfToday = cal.startOfDay(for: now)
        let startOfYesterday = cal.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday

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
        map.reserveCapacity(favorites.count)
        for (idx, item) in favorites.enumerated() {
            map[item.id] = idx
        }
        favoritesIndexByID = map
    }

    private func rebuildNotesIndexAndTags() {
        var map: [String: Int] = [:]
        map.reserveCapacity(notes.count)
        for (idx, item) in notes.enumerated() {
            map[item.id] = idx
        }
        notesIndexByID = map
        rebuildAllNoteTags()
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

    private func scheduleSave<T: Encodable & Sendable>(_ value: T, key: String, fileName: String) {
        let targetURL = storageDirectory?.appendingPathComponent(fileName)
        let actor = persistence
        Task { [weak self] in
            await actor.scheduleSave(value, key: key, fileURL: targetURL) { [weak self] data in
                await MainActor.run { [weak self] in
                    self?.defaults.set(data, forKey: key)
                }
            }
        }
    }
}
