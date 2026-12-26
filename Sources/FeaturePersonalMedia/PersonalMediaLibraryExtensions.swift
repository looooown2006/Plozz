import Foundation
import SwiftUI
import CoreUI

// MARK: - N069: UpNextQueueStore

public enum UpNextRepeatMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off = "顺序播放"
    case repeatAll = "列表循环"
    case repeatOne = "单集循环"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .off: return "text.line.first.and.arrowtriangle.forward"
        case .repeatAll: return "repeat"
        case .repeatOne: return "repeat.1"
        }
    }

    public var next: UpNextRepeatMode {
        switch self {
        case .off: return .repeatAll
        case .repeatAll: return .repeatOne
        case .repeatOne: return .off
        }
    }
}

/// Smart cross-source Up Next playback queue with drag reorder, repeat, and shuffle modes (N069).
@MainActor
public final class UpNextQueueStore: ObservableObject {
    public static let shared = UpNextQueueStore()

    @Published public private(set) var items: [DirectPlaybackItem] = []
    @Published public private(set) var currentIndex: Int = 0
    @Published public var repeatMode: UpNextRepeatMode = .off
    @Published public var isShuffleEnabled: Bool = false

    private var shuffledOrder: [Int] = []
    private var idSet: Set<String> = []

    public init() {}

    public var currentItem: DirectPlaybackItem? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    public func setQueue(_ newItems: [DirectPlaybackItem], startingAt index: Int = 0) {
        items = newItems
        idSet = Set(newItems.map(\.id))
        currentIndex = newItems.isEmpty ? 0 : max(0, min(newItems.count - 1, index))
        rebuildShuffleOrder()
    }

    public func enqueueNext(_ item: DirectPlaybackItem) {
        if idSet.contains(item.id) {
            remove(id: item.id)
        }
        let insertIdx = items.isEmpty ? 0 : min(items.count, currentIndex + 1)
        items.insert(item, at: insertIdx)
        idSet.insert(item.id)
        rebuildShuffleOrder()
    }

    public func enqueueEnd(_ item: DirectPlaybackItem) {
        if idSet.contains(item.id) {
            remove(id: item.id)
        }
        items.append(item)
        idSet.insert(item.id)
        rebuildShuffleOrder()
    }

    public func remove(id: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items.remove(at: idx)
        idSet.remove(id)
        if items.isEmpty {
            currentIndex = 0
        } else if idx < currentIndex {
            currentIndex -= 1
        } else if currentIndex >= items.count {
            currentIndex = items.count - 1
        }
        rebuildShuffleOrder()
    }

    public func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let activeID = currentItem?.id
        items.move(fromOffsets: source, toOffset: destination)
        if let activeID, let newIdx = items.firstIndex(where: { $0.id == activeID }) {
            currentIndex = newIdx
        }
        rebuildShuffleOrder()
    }

    public func toggleShuffle() {
        isShuffleEnabled.toggle()
        rebuildShuffleOrder()
    }

    /// Computes and advances to the next item respecting repeat & shuffle modes.
    @discardableResult
    public func advanceToNext() -> DirectPlaybackItem? {
        guard !items.isEmpty else { return nil }
        if repeatMode == .repeatOne {
            return currentItem
        }
        if isShuffleEnabled, !shuffledOrder.isEmpty {
            if let pos = shuffledOrder.firstIndex(of: currentIndex) {
                let nextPos = pos + 1
                if shuffledOrder.indices.contains(nextPos) {
                    currentIndex = shuffledOrder[nextPos]
                    return currentItem
                } else if repeatMode == .repeatAll {
                    rebuildShuffleOrder()
                    currentIndex = shuffledOrder.first ?? 0
                    return currentItem
                }
            }
            return nil
        }

        let nextIdx = currentIndex + 1
        if items.indices.contains(nextIdx) {
            currentIndex = nextIdx
            return currentItem
        } else if repeatMode == .repeatAll {
            currentIndex = 0
            return currentItem
        }
        return nil
    }

    public func clear() {
        items.removeAll()
        idSet.removeAll()
        shuffledOrder.removeAll()
        currentIndex = 0
    }

    private func rebuildShuffleOrder() {
        var indices = Array(items.indices)
        indices.shuffle()
        if let pos = indices.firstIndex(of: currentIndex), pos != 0 {
            indices.swapAt(0, pos)
        }
        shuffledOrder = indices
    }
}

/// Interactive sheet for inspecting, reordering, and toggling repeat/shuffle on the Up Next queue (N069).
public struct UpNextQueueSheetView: View {
    @ObservedObject private var store: UpNextQueueStore
    public var onSelectItem: (DirectPlaybackItem) -> Void
    @Environment(\.dismiss) private var dismiss

    public init(
        store: UpNextQueueStore = .shared,
        onSelectItem: @escaping (DirectPlaybackItem) -> Void = { _ in }
    ) {
        self.store = store
        self.onSelectItem = onSelectItem
    }

    public var body: some View {
        NavigationStack {
            List {
                modeSection
                queueItemsSection
            }
            .navigationTitle("待播列表（\(store.items.count)）")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if !store.items.isEmpty {
                    ToolbarItem(placement: .primaryAction) {
                        Button("清空", role: .destructive) { store.clear() }
                    }
                }
            }
        }
    }

    private var modeSection: some View {
        Section {
            HStack(spacing: 12) {
                Button {
                    store.repeatMode = store.repeatMode.next
                } label: {
                    Label(store.repeatMode.rawValue, systemImage: store.repeatMode.systemImage)
                }
                .buttonStyle(.bordered)

                Button {
                    store.toggleShuffle()
                } label: {
                    Label(store.isShuffleEnabled ? "随机开" : "随机关", systemImage: "shuffle")
                }
                .buttonStyle(.bordered)
                .tint(store.isShuffleEnabled ? .accentColor : .secondary)
            }
        }
    }

    private var queueItemsSection: some View {
        Section("队列") {
            if store.items.isEmpty {
                Text("暂无待播项目").foregroundStyle(.secondary)
            } else {
                ForEach(Array(store.items.enumerated()), id: \.element.id) { index, item in
                    Button {
                        onSelectItem(item)
                        dismiss()
                    } label: {
                        HStack {
                            if index == store.currentIndex {
                                Image(systemName: "play.fill")
                                    .foregroundStyle(Color.accentColor)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title).lineLimit(1).foregroundStyle(.primary)
                                Text(item.sourceName).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                }
                .onMove { source, destination in
                    store.move(fromOffsets: source, toOffset: destination)
                }
                .onDelete { offsets in
                    for idx in offsets where store.items.indices.contains(idx) {
                        store.remove(id: store.items[idx].id)
                    }
                }
            }
        }
    }
}

// MARK: - N070: CustomCollectionStore

public struct CollectionMediaRef: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public var sourceName: String
    public var sourceKind: String
    public var mediaURLString: String?
    public var addedAt: Date

    public init(
        id: String,
        title: String,
        sourceName: String,
        sourceKind: String = "cloud",
        mediaURLString: String? = nil,
        addedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.sourceName = sourceName
        self.sourceKind = sourceKind
        self.mediaURLString = mediaURLString
        self.addedAt = addedAt
    }
}

public struct SmartCollectionRule: Codable, Hashable, Sendable {
    public var keyword: String?
    public var sourceKind: String?
    public var onlyUnwatched: Bool

    public init(keyword: String? = nil, sourceKind: String? = nil, onlyUnwatched: Bool = false) {
        self.keyword = keyword
        self.sourceKind = sourceKind
        self.onlyUnwatched = onlyUnwatched
    }

    public func matches(_ entry: WatchHistoryEntry) -> Bool {
        if onlyUnwatched && entry.isCompleted { return false }
        if let kind = sourceKind, !kind.isEmpty, entry.sourceKind != kind { return false }
        if let keyword = keyword?.trimmingCharacters(in: .whitespacesAndNewlines), !keyword.isEmpty {
            return entry.title.localizedCaseInsensitiveContains(keyword)
                || entry.fileName.localizedCaseInsensitiveContains(keyword)
        }
        return true
    }
}

public struct CustomMediaCollection: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var systemImage: String
    public var items: [CollectionMediaRef]
    public var smartRule: SmartCollectionRule?
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        name: String,
        systemImage: String = "folder.badge.star",
        items: [CollectionMediaRef] = [],
        smartRule: SmartCollectionRule? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.systemImage = systemImage
        self.items = items
        self.smartRule = smartRule
        self.createdAt = createdAt
    }
}

/// Manages cross-source user playlists and smart favorites collections (N070).
@MainActor
public final class CustomCollectionStore: ObservableObject {
    public static let shared = CustomCollectionStore()

    @Published public private(set) var collections: [CustomMediaCollection] = []

    private var indexByID: [String: Int] = [:]
    private let defaults: UserDefaults
    private let persistence: PersonalMediaPersistenceActor
    private let fileURL: URL?
    private let storageKey = "plozz.pm.custom_collections.v1"

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.fileURL = storageDirectory.appendingPathComponent("custom_collections.json")
        } else if defaults === UserDefaults.standard {
            self.fileURL = PersonalMediaPersistenceActor.defaultStorageDirectory()
                .appendingPathComponent("custom_collections.json")
        } else {
            self.fileURL = nil
        }

        self.collections = PersonalMediaPersistenceActor.loadInitial(
            fileURL: self.fileURL,
            legacyData: defaults.data(forKey: storageKey)
        ) ?? []
        rebuildIndex()
    }

    @discardableResult
    public func createCollection(
        name: String,
        systemImage: String = "folder.badge.star",
        smartRule: SmartCollectionRule? = nil
    ) -> CustomMediaCollection? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let collection = CustomMediaCollection(name: trimmed, systemImage: systemImage, smartRule: smartRule)
        collections.insert(collection, at: 0)
        rebuildIndex()
        persist()
        return collection
    }

    public func addItem(_ ref: CollectionMediaRef, toCollectionID collectionID: String) {
        guard let idx = indexByID[collectionID], collections.indices.contains(idx) else { return }
        if !collections[idx].items.contains(where: { $0.id == ref.id }) {
            collections[idx].items.insert(ref, at: 0)
            persist()
        }
    }

    public func removeItem(itemID: String, fromCollectionID collectionID: String) {
        guard let idx = indexByID[collectionID], collections.indices.contains(idx) else { return }
        collections[idx].items.removeAll { $0.id == itemID }
        persist()
    }

    public func deleteCollection(id: String) {
        guard let idx = indexByID[id], collections.indices.contains(idx) else { return }
        collections.remove(at: idx)
        rebuildIndex()
        persist()
    }

    public func resolveSmartItems(
        for collection: CustomMediaCollection,
        history: [WatchHistoryEntry]
    ) -> [WatchHistoryEntry] {
        guard let rule = collection.smartRule else { return [] }
        return history.filter { rule.matches($0) }
    }

    public func replaceAll(_ imported: [CustomMediaCollection]) {
        collections = imported
        rebuildIndex()
        persist()
    }

    public func flushPersistence() async {
        await persistence.flush(key: storageKey)
    }

    private func rebuildIndex() {
        var map: [String: Int] = [:]
        map.reserveCapacity(collections.count)
        for (idx, item) in collections.enumerated() {
            map[item.id] = idx
        }
        indexByID = map
    }

    private func persist() {
        let snapshot = collections
        let key = storageKey
        let targetURL = fileURL
        let actor = persistence
        if let targetURL {
            Task { await actor.scheduleSave(snapshot, key: key, fileURL: targetURL, onEncoded: nil) }
        } else {
            Task { [weak self] in
                await actor.scheduleSave(snapshot, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in self?.defaults.set(data, forKey: key) }
                }
            }
        }
    }
}

public struct CustomCollectionsView: View {
    @ObservedObject private var store: CustomCollectionStore
    @State private var showingNewSheet = false
    @State private var draftName = ""

    public init(store: CustomCollectionStore = .shared) {
        self.store = store
    }

    public var body: some View {
        List {
            if store.collections.isEmpty {
                ContentUnavailableView("暂无片单", systemImage: "rectangle.stack.badge.plus", description: Text("点击右上角创建跨网盘与本地片单"))
            } else {
                ForEach(store.collections) { col in
                    HStack {
                        Label(col.name, systemImage: col.systemImage)
                        Spacer()
                        Text(col.smartRule != nil ? "智能" : "\(col.items.count) 项")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onDelete { offsets in
                    for idx in offsets where store.collections.indices.contains(idx) {
                        store.deleteCollection(id: store.collections[idx].id)
                    }
                }
            }
        }
        .navigationTitle("片单与收藏夹")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    draftName = ""
                    showingNewSheet = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .alert("新建片单", isPresented: $showingNewSheet) {
            TextField("片单名称", text: $draftName)
            Button("取消", role: .cancel) {}
            Button("创建") {
                _ = store.createCollection(name: draftName)
            }
        }
    }
}

// MARK: - N071: WatchAnalyticsEngine & WatchAnalyticsView

public struct WatchSourceStat: Identifiable, Hashable, Sendable {
    public var id: String { sourceName }
    public let sourceName: String
    public let itemCount: Int
    public let totalWatchedSeconds: TimeInterval

    public init(sourceName: String, itemCount: Int, totalWatchedSeconds: TimeInterval) {
        self.sourceName = sourceName
        self.itemCount = itemCount
        self.totalWatchedSeconds = totalWatchedSeconds
    }
}

public struct WatchAnalyticsSummary: Equatable, Sendable {
    public let totalItems: Int
    public let completedItems: Int
    public let totalWatchedSeconds: TimeInterval
    public let completionRate: Double
    public let dailyStreakDays: Int
    public let activeDaysCount: Int
    public let categoryBreakdown: [MediaRecordCategory: Int]
    public let topSources: [WatchSourceStat]

    public init(
        totalItems: Int = 0,
        completedItems: Int = 0,
        totalWatchedSeconds: TimeInterval = 0,
        completionRate: Double = 0,
        dailyStreakDays: Int = 0,
        activeDaysCount: Int = 0,
        categoryBreakdown: [MediaRecordCategory: Int] = [:],
        topSources: [WatchSourceStat] = []
    ) {
        self.totalItems = totalItems
        self.completedItems = completedItems
        self.totalWatchedSeconds = totalWatchedSeconds
        self.completionRate = completionRate
        self.dailyStreakDays = dailyStreakDays
        self.activeDaysCount = activeDaysCount
        self.categoryBreakdown = categoryBreakdown
        self.topSources = topSources
    }

    public var formattedTotalWatchTime: String {
        let totalMinutes = max(0, Int((totalWatchedSeconds / 60.0).rounded()))
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        if hours > 0 {
            return "\(hours) 小时 \(mins) 分钟"
        }
        return "\(mins) 分钟"
    }
}

/// Pure O(N) watch-history analytics engine computing watch time, streak, completion rate, and source breakdown (N071).
public enum WatchAnalyticsEngine {
    public static func analyze(
        history: [WatchHistoryEntry],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> WatchAnalyticsSummary {
        guard !history.isEmpty else { return WatchAnalyticsSummary() }

        var totalSeconds: TimeInterval = 0
        var completed = 0
        var categoryCounts: [MediaRecordCategory: Int] = [:]
        var sourceMap: [String: (count: Int, seconds: TimeInterval)] = [:]
        var activeDayStarts: Set<Date> = []

        for entry in history {
            let watched: TimeInterval
            if entry.isCompleted, entry.durationSeconds.isFinite, entry.durationSeconds > 0 {
                watched = entry.durationSeconds
            } else if entry.positionSeconds.isFinite, entry.positionSeconds > 0 {
                watched = entry.positionSeconds
            } else {
                watched = 0
            }
            totalSeconds += watched
            if entry.isCompleted { completed += 1 }
            categoryCounts[entry.category, default: 0] += 1

            let current = sourceMap[entry.sourceName] ?? (0, 0)
            sourceMap[entry.sourceName] = (current.count + 1, current.seconds + watched)

            activeDayStarts.insert(calendar.startOfDay(for: entry.lastPlayedAt))
        }

        // Compute consecutive daily streak ending today or yesterday.
        let todayStart = calendar.startOfDay(for: now)
        var streak = 0
        var probeDay = todayStart
        if !activeDayStarts.contains(probeDay),
           let yesterday = calendar.date(byAdding: .day, value: -1, to: todayStart),
           activeDayStarts.contains(yesterday) {
            probeDay = yesterday
        }
        while activeDayStarts.contains(probeDay) {
            streak += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: probeDay) else { break }
            probeDay = previous
        }

        let topSources = sourceMap.map {
            WatchSourceStat(sourceName: $0.key, itemCount: $0.value.count, totalWatchedSeconds: $0.value.seconds)
        }.sorted { lhs, rhs in
            if lhs.totalWatchedSeconds != rhs.totalWatchedSeconds {
                return lhs.totalWatchedSeconds > rhs.totalWatchedSeconds
            }
            return lhs.itemCount > rhs.itemCount
        }

        let completionRate = Double(completed) / Double(history.count)
        return WatchAnalyticsSummary(
            totalItems: history.count,
            completedItems: completed,
            totalWatchedSeconds: totalSeconds,
            completionRate: completionRate,
            dailyStreakDays: streak,
            activeDaysCount: activeDayStarts.count,
            categoryBreakdown: categoryCounts,
            topSources: Array(topSources.prefix(6))
        )
    }
}

/// Visual watch-statistics overview view (N071).
public struct WatchAnalyticsView: View {
    @ObservedObject private var recordsStore: PersonalMediaRecordsStore
    @State private var summary = WatchAnalyticsSummary()

    public init(recordsStore: PersonalMediaRecordsStore = .shared) {
        self.recordsStore = recordsStore
    }

    public var body: some View {
        List {
            overviewSection
            sourcesSection
            categorySection
        }
        .navigationTitle("观影统计")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear {
            summary = WatchAnalyticsEngine.analyze(history: recordsStore.history)
        }
        .onChange(of: recordsStore.history) { _, newHistory in
            summary = WatchAnalyticsEngine.analyze(history: newHistory)
        }
    }

    private var overviewSection: some View {
        Section("总览") {
            statRow(title: "累计观看时长", value: summary.formattedTotalWatchTime)
            statRow(title: "连续观影天数", value: "\(summary.dailyStreakDays) 天")
            statRow(title: "完播率", value: "\(Int((summary.completionRate * 100).rounded()))%")
            statRow(title: "已看完 / 总记录", value: "\(summary.completedItems) / \(summary.totalItems)")
        }
    }

    private var sourcesSection: some View {
        Section("常用片源") {
            if summary.topSources.isEmpty {
                Text("暂无观看数据").foregroundStyle(.secondary)
            } else {
                ForEach(summary.topSources) { src in
                    HStack {
                        Text(src.sourceName)
                        Spacer()
                        Text("\(src.itemCount) 部")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var categorySection: some View {
        Section("类型分布") {
            ForEach([MediaRecordCategory.video, .audio, .image]) { cat in
                statRow(title: cat.rawValue, value: "\(summary.categoryBreakdown[cat] ?? 0)")
            }
        }
    }

    private func statRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

// MARK: - N072: MediaProfileManager (Multi-Profile / Kids Mode)

public struct MediaUserProfile: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var avatarSymbol: String
    public var isKidsMode: Bool
    public var allowedSourceKinds: [String]
    public var maxDailyWatchMinutes: Int?

    public init(
        id: String = UUID().uuidString,
        name: String,
        avatarSymbol: String = "person.crop.circle.fill",
        isKidsMode: Bool = false,
        allowedSourceKinds: [String] = [],
        maxDailyWatchMinutes: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.avatarSymbol = avatarSymbol
        self.isKidsMode = isKidsMode
        self.allowedSourceKinds = allowedSourceKinds
        self.maxDailyWatchMinutes = maxDailyWatchMinutes
    }

    public static let defaultAdult = MediaUserProfile(
        id: "default-owner",
        name: "默认成员",
        avatarSymbol: "person.crop.circle.fill",
        isKidsMode: false
    )

    public static let defaultKids = MediaUserProfile(
        id: "default-kids",
        name: "儿童模式",
        avatarSymbol: "face.smiling.fill",
        isKidsMode: true,
        maxDailyWatchMinutes: 60
    )
}

/// Manages Multi-Profile and Kids-Mode content/storage filtering (N072).
@MainActor
public final class MediaProfileManager: ObservableObject {
    public static let shared = MediaProfileManager()

    @Published public private(set) var profiles: [MediaUserProfile]
    @Published public private(set) var activeProfileID: String

    private let defaults: UserDefaults
    private let persistence: PersonalMediaPersistenceActor
    private let fileURL: URL?
    private let storageKey = "plozz.pm.media_profiles.v1"

    private struct StoredState: Codable, Sendable {
        var profiles: [MediaUserProfile]
        var activeProfileID: String
    }

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.fileURL = storageDirectory.appendingPathComponent("media_profiles.json")
        } else if defaults === UserDefaults.standard {
            self.fileURL = PersonalMediaPersistenceActor.defaultStorageDirectory()
                .appendingPathComponent("media_profiles.json")
        } else {
            self.fileURL = nil
        }

        if let loaded: StoredState = PersonalMediaPersistenceActor.loadInitial(
            fileURL: self.fileURL,
            legacyData: defaults.data(forKey: storageKey)
        ), !loaded.profiles.isEmpty {
            self.profiles = loaded.profiles
            self.activeProfileID = loaded.activeProfileID
        } else {
            self.profiles = [.defaultAdult, .defaultKids]
            self.activeProfileID = MediaUserProfile.defaultAdult.id
        }
    }

    public var activeProfile: MediaUserProfile {
        profiles.first(where: { $0.id == activeProfileID }) ?? profiles.first ?? .defaultAdult
    }

    public var isKidsModeActive: Bool {
        activeProfile.isKidsMode
    }

    public func switchProfile(to id: String) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        activeProfileID = id
        persist()
    }

    @discardableResult
    public func addProfile(name: String, isKidsMode: Bool = false, maxDailyMinutes: Int? = nil) -> MediaUserProfile? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let profile = MediaUserProfile(
            name: trimmed,
            avatarSymbol: isKidsMode ? "face.smiling.fill" : "person.crop.circle.fill",
            isKidsMode: isKidsMode,
            maxDailyWatchMinutes: maxDailyMinutes
        )
        profiles.append(profile)
        persist()
        return profile
    }

    public func deleteProfile(id: String) {
        guard profiles.count > 1 else { return }
        profiles.removeAll { $0.id == id }
        if activeProfileID == id {
            activeProfileID = profiles[0].id
        }
        persist()
    }

    /// Evaluates whether a storage source / media title is visible under the active profile (N072).
    public func allowsItem(title: String, sourceKind: String) -> Bool {
        let profile = activeProfile
        if !profile.allowedSourceKinds.isEmpty && !profile.allowedSourceKinds.contains(sourceKind) {
            return false
        }
        if profile.isKidsMode {
            let lower = title.lowercased()
            let blockedKeywords = ["18+", "nsfw", "r-rated", "恐怖", "血腥", "私密"]
            if blockedKeywords.contains(where: { lower.contains($0) }) {
                return false
            }
        }
        return true
    }

    private func persist() {
        let snapshot = StoredState(profiles: profiles, activeProfileID: activeProfileID)
        let key = storageKey
        let targetURL = fileURL
        let actor = persistence
        if let targetURL {
            Task { await actor.scheduleSave(snapshot, key: key, fileURL: targetURL, onEncoded: nil) }
        } else {
            Task { [weak self] in
                await actor.scheduleSave(snapshot, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in self?.defaults.set(data, forKey: key) }
                }
            }
        }
    }
}

public struct MediaProfileSwitcherView: View {
    @Environment(\.themePalette) private var palette
    @ObservedObject private var manager: MediaProfileManager
    @State private var showingAdd = false
    @State private var draftName = ""
    @State private var draftKids = false

    public init(manager: MediaProfileManager = .shared) {
        self.manager = manager
    }

    public var body: some View {
        List {
            Section("当前成员") {
                ForEach(manager.profiles) { profile in
                    Button {
                        manager.switchProfile(to: profile.id)
                    } label: {
                        HStack {
                            Label(profile.name, systemImage: profile.avatarSymbol)
                                .foregroundStyle(.primary)
                            if profile.isKidsMode {
                                Text("儿童")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.green.opacity(0.18), in: Capsule())
                                    .foregroundStyle(.green)
                            }
                            Spacer()
                            if profile.id == manager.activeProfileID {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(palette.accent)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("多成员与儿童模式")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    draftName = ""
                    draftKids = false
                    showingAdd = true
                } label: {
                    Image(systemName: "person.badge.plus")
                }
            }
        }
        .sheet(isPresented: $showingAdd) {
            NavigationStack {
                Form {
                    TextField("成员名称", text: $draftName)
                    Toggle("启用儿童内容过滤", isOn: $draftKids)
                }
                .navigationTitle("添加成员")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { showingAdd = false }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("添加") {
                            _ = manager.addProfile(name: draftName, isKidsMode: draftKids)
                            showingAdd = false
                        }
                        .disabled(draftName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}

// MARK: - N080: PosterWallFilterBar

public enum PosterResolutionFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case all = "全部画质"
    case uhd4K = "4K"
    case fullHD1080p = "1080P"
    case hdrOrDV = "HDR / 杜比视界"

    public var id: String { rawValue }
}

public enum PosterWatchedFilter: String, Codable, CaseIterable, Identifiable, Sendable {
    case all = "全部状态"
    case unwatched = "未看"
    case watched = "已看完"

    public var id: String { rawValue }
}

public struct PosterWallFilterCriteria: Equatable, Hashable, Sendable {
    public var genre: String? = nil
    public var year: Int? = nil
    public var resolution: PosterResolutionFilter = .all
    public var sourceName: String? = nil
    public var watchedStatus: PosterWatchedFilter = .all

    public init(
        genre: String? = nil,
        year: Int? = nil,
        resolution: PosterResolutionFilter = .all,
        sourceName: String? = nil,
        watchedStatus: PosterWatchedFilter = .all
    ) {
        self.genre = genre
        self.year = year
        self.resolution = resolution
        self.sourceName = sourceName
        self.watchedStatus = watchedStatus
    }

    public var isDefault: Bool {
        genre == nil && year == nil && resolution == .all && sourceName == nil && watchedStatus == .all
    }
}

public struct PosterWallMediaItem: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let genres: [String]
    public let year: Int?
    public let resolutionTag: String?
    public let isHDR: Bool
    public let isDolbyVision: Bool
    public let sourceName: String
    public let isWatched: Bool

    public init(
        id: String,
        title: String,
        genres: [String] = [],
        year: Int? = nil,
        resolutionTag: String? = nil,
        isHDR: Bool = false,
        isDolbyVision: Bool = false,
        sourceName: String = "",
        isWatched: Bool = false
    ) {
        self.id = id
        self.title = title
        self.genres = genres
        self.year = year
        self.resolutionTag = resolutionTag
        self.isHDR = isHDR
        self.isDolbyVision = isDolbyVision
        self.sourceName = sourceName
        self.isWatched = isWatched
    }
}

public extension PosterWallFilterCriteria {
    func filter(_ items: [PosterWallMediaItem]) -> [PosterWallMediaItem] {
        guard !isDefault else { return items }
        return items.filter { item in
            if let genre, !item.genres.contains(where: { $0.caseInsensitiveCompare(genre) == .orderedSame }) {
                return false
            }
            if let year, item.year != year {
                return false
            }
            if let sourceName, item.sourceName != sourceName {
                return false
            }
            switch resolution {
            case .all:
                break
            case .uhd4K:
                let tag = item.resolutionTag?.uppercased() ?? ""
                if !tag.contains("4K") && !tag.contains("2160") { return false }
            case .fullHD1080p:
                let tag = item.resolutionTag?.uppercased() ?? ""
                if !tag.contains("1080") { return false }
            case .hdrOrDV:
                if !item.isHDR && !item.isDolbyVision { return false }
            }
            switch watchedStatus {
            case .all:
                break
            case .unwatched:
                if item.isWatched { return false }
            case .watched:
                if !item.isWatched { return false }
            }
            return true
        }
    }
}

/// Compact multi-facet filter bar for poster walls & libraries (N080).
public struct PosterWallFilterBar: View {
    @Environment(\.themePalette) private var palette
    @Binding public var criteria: PosterWallFilterCriteria
    public let availableGenres: [String]
    public let availableYears: [Int]
    public let availableSources: [String]

    public init(
        criteria: Binding<PosterWallFilterCriteria>,
        availableGenres: [String] = [],
        availableYears: [Int] = [],
        availableSources: [String] = []
    ) {
        self._criteria = criteria
        self.availableGenres = availableGenres
        self.availableYears = availableYears
        self.availableSources = availableSources
    }

    public var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                resolutionMenu
                watchedMenu
                if !availableGenres.isEmpty { genreMenu }
                if !availableYears.isEmpty { yearMenu }
                if !availableSources.isEmpty { sourceMenu }
                if !criteria.isDefault {
                    Button("重置") {
                        criteria = PosterWallFilterCriteria()
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    private var resolutionMenu: some View {
        Menu {
            ForEach(PosterResolutionFilter.allCases) { opt in
                Button(opt.rawValue) { criteria.resolution = opt }
            }
        } label: {
            chipLabel(criteria.resolution.rawValue, active: criteria.resolution != .all)
        }
    }

    private var watchedMenu: some View {
        Menu {
            ForEach(PosterWatchedFilter.allCases) { opt in
                Button(opt.rawValue) { criteria.watchedStatus = opt }
            }
        } label: {
            chipLabel(criteria.watchedStatus.rawValue, active: criteria.watchedStatus != .all)
        }
    }

    private var genreMenu: some View {
        Menu {
            Button("全部类型") { criteria.genre = nil }
            ForEach(availableGenres, id: \.self) { g in
                Button(g) { criteria.genre = g }
            }
        } label: {
            chipLabel(criteria.genre ?? "类型", active: criteria.genre != nil)
        }
    }

    private var yearMenu: some View {
        Menu {
            Button("全部年份") { criteria.year = nil }
            ForEach(availableYears, id: \.self) { y in
                Button("\(y)") { criteria.year = y }
            }
        } label: {
            chipLabel(criteria.year.map { "\($0)" } ?? "年份", active: criteria.year != nil)
        }
    }

    private var sourceMenu: some View {
        Menu {
            Button("全部来源") { criteria.sourceName = nil }
            ForEach(availableSources, id: \.self) { s in
                Button(s) { criteria.sourceName = s }
            }
        } label: {
            chipLabel(criteria.sourceName ?? "来源", active: criteria.sourceName != nil)
        }
    }

    private func chipLabel(_ title: String, active: Bool) -> some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "chevron.down").font(.caption2)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(active ? palette.accent : palette.fill, in: Capsule())
        .foregroundStyle(active ? palette.onAccent : palette.primaryText)
    }
}
