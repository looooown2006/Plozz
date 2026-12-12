#if os(iOS)
import Foundation
import Network
import UIKit
#if canImport(CoreSpotlight)
import CoreSpotlight
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

// MARK: - N087: SpotlightMediaIndexBridge

/// Portable CoreSpotlight descriptor for watched, favorite, or cloud media entries.
public struct SpotlightMediaRecord: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let sourceName: String
    public let keywords: [String]
    public let deepLinkURL: URL?
    public let lastInteractedAt: Date

    public init(
        id: String,
        title: String,
        subtitle: String = "",
        sourceName: String = "",
        keywords: [String] = [],
        deepLinkURL: URL? = nil,
        lastInteractedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.sourceName = sourceName
        self.keywords = keywords
        self.deepLinkURL = deepLinkURL
        self.lastInteractedAt = lastInteractedAt
    }

    public var spotlightIdentifier: String {
        "com.thatcube.plozz.media.\(id)"
    }
}

/// Bridges personal media watch history, favorites, and cloud titles into CoreSpotlight
/// while keeping an in-memory bounded snapshot for deterministic testing and incremental diffs.
public final class SpotlightMediaIndexBridge: @unchecked Sendable {
    public static let shared = SpotlightMediaIndexBridge()
    public static let domainIdentifier = "com.thatcube.plozz.personal-media"

    private let lock = NSLock()
    private var indexedRecords: [String: SpotlightMediaRecord] = [:]
    private var commitGeneration: UInt64 = 0
    private let maxIndexedCount: Int

    public init(maxIndexedCount: Int = 250) {
        self.maxIndexedCount = max(1, maxIndexedCount)
    }

    /// Normalizes and bounds records by recency so Spotlight indexing stays fast and small.
    public func prepareBatch(from records: [SpotlightMediaRecord]) -> [SpotlightMediaRecord] {
        var deduped: [String: SpotlightMediaRecord] = [:]
        deduped.reserveCapacity(records.count)
        for record in records {
            let trimmedTitle = record.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !record.id.isEmpty, !trimmedTitle.isEmpty else { continue }
            if let existing = deduped[record.id], existing.lastInteractedAt >= record.lastInteractedAt {
                continue
            }
            deduped[record.id] = record
        }
        let sorted = deduped.values.sorted { lhs, rhs in
            if lhs.lastInteractedAt == rhs.lastInteractedAt {
                return lhs.id < rhs.id
            }
            return lhs.lastInteractedAt > rhs.lastInteractedAt
        }
        return Array(sorted.prefix(maxIndexedCount))
    }

    /// Replaces the CoreSpotlight domain with `records` (deleting removed items even when empty) and updates the local mirror (fixes IOS-01).
    @discardableResult
    public func indexRecords(_ records: [SpotlightMediaRecord], commitToSystem: Bool = true) async -> Int {
        let prepared = prepareBatch(from: records)
        let myGen: UInt64 = lock.withLock {
            commitGeneration &+= 1
            return commitGeneration
        }
        if !commitToSystem {
            lock.withLock {
                guard commitGeneration == myGen else { return }
                indexedRecords.removeAll(keepingCapacity: true)
                for item in prepared {
                    indexedRecords[item.id] = item
                }
            }
            return prepared.count
        }
        #if canImport(CoreSpotlight)
        do {
            // Delete previous domain entries first so cleared/deleted watch history never lingers in Spotlight.
            try await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier])
            if !prepared.isEmpty {
                let searchableItems: [CSSearchableItem] = prepared.map { record in
                    let attributes = Self.makeAttributeSet(for: record)
                    return CSSearchableItem(
                        uniqueIdentifier: record.spotlightIdentifier,
                        domainIdentifier: Self.domainIdentifier,
                        attributeSet: attributes
                    )
                }
                try await CSSearchableIndex.default().indexSearchableItems(searchableItems)
            }
            lock.withLock {
                guard commitGeneration == myGen else { return }
                indexedRecords.removeAll(keepingCapacity: true)
                for item in prepared {
                    indexedRecords[item.id] = item
                }
            }
            return prepared.count
        } catch {
            return lock.withLock { indexedRecords.count }
        }
        #else
        lock.withLock {
            guard commitGeneration == myGen else { return }
            indexedRecords.removeAll(keepingCapacity: true)
            for item in prepared {
                indexedRecords[item.id] = item
            }
        }
        return prepared.count
        #endif
    }

    /// Removes specific media IDs from both the local mirror and CoreSpotlight.
    public func removeRecords(ids: [String], commitToSystem: Bool = true) async {
        guard !ids.isEmpty else { return }
        let identifiers = ids.map { "com.thatcube.plozz.media.\($0)" }
        lock.withLock {
            for id in ids {
                indexedRecords.removeValue(forKey: id)
            }
        }
        guard commitToSystem else { return }
        #if canImport(CoreSpotlight)
        try? await CSSearchableIndex.default().deleteSearchableItems(withIdentifiers: identifiers)
        #endif
    }

    /// Clears all Plozz personal-media Spotlight items.
    public func clearAll(commitToSystem: Bool = true) async {
        lock.withLock {
            indexedRecords.removeAll()
        }
        guard commitToSystem else { return }
        #if canImport(CoreSpotlight)
        try? await CSSearchableIndex.default().deleteSearchableItems(withDomainIdentifiers: [Self.domainIdentifier])
        #endif
    }

    /// Extracts the underlying media ID from a CoreSpotlight activity identifier.
    public static func mediaID(fromSpotlightIdentifier identifier: String) -> String? {
        let prefix = "com.thatcube.plozz.media."
        guard identifier.hasPrefix(prefix) else { return nil }
        let id = String(identifier.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }

    public func currentSnapshot() -> [SpotlightMediaRecord] {
        lock.withLock {
            indexedRecords.values.sorted { $0.lastInteractedAt > $1.lastInteractedAt }
        }
    }

    #if canImport(CoreSpotlight)
    private static func makeAttributeSet(for record: SpotlightMediaRecord) -> CSSearchableItemAttributeSet {
        #if canImport(UniformTypeIdentifiers)
        let attributes = CSSearchableItemAttributeSet(contentType: UTType.movie)
        #else
        let attributes = CSSearchableItemAttributeSet(itemContentType: "public.movie")
        #endif
        attributes.title = record.title
        attributes.contentDescription = record.subtitle.isEmpty ? record.sourceName : "\(record.sourceName) · \(record.subtitle)"
        var mergedKeywords = record.keywords
        if !record.sourceName.isEmpty {
            mergedKeywords.append(record.sourceName)
        }
        attributes.keywords = mergedKeywords
        attributes.contentURL = record.deepLinkURL
        attributes.lastUsedDate = record.lastInteractedAt
        return attributes
    }
    #endif
}

// MARK: - N088: ContinueWatchingWidgetSnapshotStore

/// Single item serialized for WidgetKit "Continue Watching" timelines.
public struct WidgetContinueWatchingItem: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let sourceName: String
    public let progress: Double
    public let remainingLabel: String
    public let deepLinkURL: URL?
    public let updatedAt: Date

    public init(
        id: String,
        title: String,
        subtitle: String = "",
        sourceName: String = "",
        progress: Double,
        remainingLabel: String = "",
        deepLinkURL: URL? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.sourceName = sourceName
        self.progress = progress.isFinite ? min(1.0, max(0.0, progress)) : 0.0
        self.remainingLabel = remainingLabel
        self.deepLinkURL = deepLinkURL
        self.updatedAt = updatedAt
    }
}

/// Versioned JSON payload written to the shared App Group container for WidgetKit extensions.
public struct ContinueWatchingWidgetSnapshot: Sendable, Codable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let generatedAt: Date
    public let profileName: String
    public let items: [WidgetContinueWatchingItem]

    public init(
        schemaVersion: Int = ContinueWatchingWidgetSnapshot.currentSchemaVersion,
        generatedAt: Date = Date(),
        profileName: String = "默认",
        items: [WidgetContinueWatchingItem] = []
    ) {
        self.schemaVersion = schemaVersion
        self.generatedAt = generatedAt
        self.profileName = profileName
        self.items = items
    }
}

/// AppGroup-safe atomic JSON snapshot store for WidgetKit Continue Watching timelines.
public final class ContinueWatchingWidgetSnapshotStore: @unchecked Sendable {
    public static let defaultAppGroupID = "group.com.thatcube.Plozz"
    public static let defaultFileName = "continue-watching-widget.json"
    public static let shared = ContinueWatchingWidgetSnapshotStore()

    private let lock = NSLock()
    private let fileURL: URL
    private let maxItems: Int

    public init(
        appGroupIdentifier: String = ContinueWatchingWidgetSnapshotStore.defaultAppGroupID,
        fallbackDirectory: URL? = nil,
        fileName: String = ContinueWatchingWidgetSnapshotStore.defaultFileName,
        maxItems: Int = 8
    ) {
        self.maxItems = max(1, maxItems)
        let baseDirectory: URL
        if let fallbackDirectory {
            baseDirectory = fallbackDirectory
        } else if let groupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) {
            baseDirectory = groupURL.appendingPathComponent("WidgetSnapshots", isDirectory: true)
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            baseDirectory = caches.appendingPathComponent("PlozzWidgetSnapshots", isDirectory: true)
        }
        self.fileURL = baseDirectory.appendingPathComponent(fileName)
    }

    @discardableResult
    public func save(
        items: [WidgetContinueWatchingItem],
        profileName: String = "默认",
        generatedAt: Date = Date()
    ) throws -> ContinueWatchingWidgetSnapshot {
        let bounded = Array(items.prefix(maxItems))
        let snapshot = ContinueWatchingWidgetSnapshot(
            generatedAt: generatedAt,
            profileName: profileName,
            items: bounded
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(snapshot)

        try lock.withLock {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        }
        return snapshot
    }

    public func load() -> ContinueWatchingWidgetSnapshot? {
        lock.withLock {
            guard let data = try? Data(contentsOf: fileURL) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(ContinueWatchingWidgetSnapshot.self, from: data)
        }
    }

    public func clear() {
        lock.withLock {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }
}

// MARK: - N089: MediaHandoffActivityBridge

/// Structured Handoff payload transferred between iPhone, iPad, and Mac via `NSUserActivity`.
public struct MediaHandoffPayload: Sendable, Codable, Equatable {
    public let mediaID: String
    public let title: String
    public let mediaURL: URL?
    public let positionSeconds: TimeInterval
    public let durationSeconds: TimeInterval
    public let sourceName: String
    public let sourceKind: String
    public let httpHeaders: [String: String]

    public init(
        mediaID: String,
        title: String,
        mediaURL: URL? = nil,
        positionSeconds: TimeInterval = 0,
        durationSeconds: TimeInterval = 0,
        sourceName: String = "",
        sourceKind: String = "plozz",
        httpHeaders: [String: String] = [:]
    ) {
        self.mediaID = mediaID
        self.title = title
        self.mediaURL = mediaURL
        self.positionSeconds = positionSeconds.isFinite ? max(0, positionSeconds) : 0
        self.durationSeconds = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        self.sourceName = sourceName
        self.sourceKind = sourceKind
        self.httpHeaders = httpHeaders
    }
}

/// Builds and parses `NSUserActivity` payloads for cross-device Handoff playback continuity.
public enum MediaHandoffActivityBridge {
    public static let playbackActivityType = "com.thatcube.plozz.handoff.playback"
    public static let browseActivityType = "com.thatcube.plozz.handoff.browse"

    private static let allowedSchemes: Set<String> = ["http", "https", "rtsp", "rtmp"]
    private static let payloadKey = "plozz.handoff.payload.v1"

    public static func makePlaybackActivity(for payload: MediaHandoffPayload) -> NSUserActivity {
        let activity = NSUserActivity(activityType: playbackActivityType)
        activity.title = payload.title
        activity.isEligibleForHandoff = true
        activity.isEligibleForSearch = false
        activity.isEligibleForPublicIndexing = false

        var info: [AnyHashable: Any] = [
            "mediaID": payload.mediaID,
            "title": payload.title,
            "positionSeconds": payload.positionSeconds,
            "durationSeconds": payload.durationSeconds,
            "sourceName": payload.sourceName,
            "sourceKind": payload.sourceKind
        ]
        if let url = payload.mediaURL,
           let scheme = url.scheme?.lowercased(),
           allowedSchemes.contains(scheme) {
            info["mediaURL"] = url.absoluteString
        }
        // Never leak raw Cookie/Authorization headers over unencrypted Handoff dictionary;
        // retain only benign playback hints like User-Agent and Referer.
        let safeHeaders = sanitizeHeadersForHandoff(payload.httpHeaders)
        if !safeHeaders.isEmpty {
            info["httpHeaders"] = safeHeaders
        }
        if let encoded = try? JSONEncoder().encode(MediaHandoffPayload(
            mediaID: payload.mediaID,
            title: payload.title,
            mediaURL: payload.mediaURL,
            positionSeconds: payload.positionSeconds,
            durationSeconds: payload.durationSeconds,
            sourceName: payload.sourceName,
            sourceKind: payload.sourceKind,
            httpHeaders: safeHeaders
        )) {
            info[payloadKey] = encoded
        }
        activity.userInfo = info
        activity.requiredUserInfoKeys = ["mediaID", "title"]
        return activity
    }

    public static func parsePlaybackActivity(_ activity: NSUserActivity) -> MediaHandoffPayload? {
        guard activity.activityType == playbackActivityType,
              let userInfo = activity.userInfo else {
            return nil
        }
        if let data = userInfo[payloadKey] as? Data,
           let decoded = try? JSONDecoder().decode(MediaHandoffPayload.self, from: data) {
            return validated(decoded)
        }
        guard let mediaID = userInfo["mediaID"] as? String, !mediaID.isEmpty,
              let title = userInfo["title"] as? String, !title.isEmpty else {
            return nil
        }
        let rawURL = (userInfo["mediaURL"] as? String).flatMap(URL.init(string:))
        let position = (userInfo["positionSeconds"] as? Double) ?? 0
        let duration = (userInfo["durationSeconds"] as? Double) ?? 0
        let sourceName = (userInfo["sourceName"] as? String) ?? ""
        let sourceKind = (userInfo["sourceKind"] as? String) ?? "plozz"
        let headers = (userInfo["httpHeaders"] as? [String: String]) ?? [:]
        return validated(MediaHandoffPayload(
            mediaID: mediaID,
            title: title,
            mediaURL: rawURL,
            positionSeconds: position,
            durationSeconds: duration,
            sourceName: sourceName,
            sourceKind: sourceKind,
            httpHeaders: headers
        ))
    }

    private static func validated(_ payload: MediaHandoffPayload) -> MediaHandoffPayload? {
        guard !payload.mediaID.isEmpty, !payload.title.isEmpty else { return nil }
        let safeURL: URL?
        if let url = payload.mediaURL,
           let scheme = url.scheme?.lowercased(),
           allowedSchemes.contains(scheme) {
            safeURL = url
        } else {
            safeURL = nil
        }
        return MediaHandoffPayload(
            mediaID: payload.mediaID,
            title: payload.title,
            mediaURL: safeURL,
            positionSeconds: payload.positionSeconds,
            durationSeconds: payload.durationSeconds,
            sourceName: payload.sourceName,
            sourceKind: payload.sourceKind,
            httpHeaders: sanitizeHeadersForHandoff(payload.httpHeaders)
        )
    }

    private static func sanitizeHeadersForHandoff(_ headers: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in headers {
            let lower = key.lowercased()
            if lower == "user-agent" || lower == "referer" {
                result[key] = value
            }
        }
        return result
    }
}

// MARK: - N090: AppShortcutIntentsCatalog

/// Metadata descriptor for an iOS App Shortcuts / Siri Shortcuts action.
public struct AppShortcutIntentDescriptor: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let systemImageName: String
    public let suggestedPhrases: [String]
    public let deepLinkURLString: String

    public init(
        id: String,
        title: String,
        subtitle: String,
        systemImageName: String,
        suggestedPhrases: [String],
        deepLinkURLString: String
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImageName = systemImageName
        self.suggestedPhrases = suggestedPhrases
        self.deepLinkURLString = deepLinkURLString
    }

    public var deepLinkURL: URL? {
        URL(string: deepLinkURLString)
    }
}

/// Catalog of structured App Shortcuts intents exposed for Continue Watching,
/// Quark Share Save, Wi-Fi Transfer, and Sleep Timer.
public enum AppShortcutIntentsCatalog {
    public static let continueWatching = AppShortcutIntentDescriptor(
        id: "com.thatcube.plozz.intent.continueWatching",
        title: "继续观看",
        subtitle: "立即恢复上次未看完的影片",
        systemImageName: "play.circle.fill",
        suggestedPhrases: ["用 Plozz 继续观看", "继续播放上次视频"],
        deepLinkURLString: "plozz://tab/records"
    )

    public static let quarkShareSave = AppShortcutIntentDescriptor(
        id: "com.thatcube.plozz.intent.quarkShareSave",
        title: "夸克分享转存",
        subtitle: "解析剪贴板夸克分享链接并转存到网盘",
        systemImageName: "cloud.bolt.fill",
        suggestedPhrases: ["用 Plozz 转存夸克链接", "保存夸克网盘分享"],
        deepLinkURLString: "plozz://quark/save"
    )

    public static let wifiTransfer = AppShortcutIntentDescriptor(
        id: "com.thatcube.plozz.intent.wifiTransfer",
        title: "Wi-Fi 传片",
        subtitle: "启动局域网网页传输服务导入视频",
        systemImageName: "wifi",
        suggestedPhrases: ["打开 Plozz Wi-Fi 传片", "启动局域网传片"],
        deepLinkURLString: "plozz://wifi"
    )

    public static let sleepTimer = AppShortcutIntentDescriptor(
        id: "com.thatcube.plozz.intent.sleepTimer",
        title: "设置睡眠定时",
        subtitle: "30 分钟后自动渐弱并暂停播放",
        systemImageName: "moon.zzz.fill",
        suggestedPhrases: ["给 Plozz 设个睡眠定时", "30 分钟后停止播放"],
        deepLinkURLString: "plozz://sleep?minutes=30"
    )

    public static let allIntents: [AppShortcutIntentDescriptor] = [
        continueWatching,
        quarkShareSave,
        wifiTransfer,
        sleepTimer
    ]

    public static func intent(id: String) -> AppShortcutIntentDescriptor? {
        allIntents.first { $0.id == id }
    }
}

// MARK: - N091: FeatureFlagRegistry

/// Runtime feature toggles controlling experimental or resource-sensitive personal media subsystems.
public enum PlozzFeatureFlag: String, CaseIterable, Sendable, Codable, Identifiable {
    case aiFrameInterpolation = "ai_frame_interpolation"
    case quarkCDNMirrorFailover = "quark_cdn_mirror_failover"
    case cloudL2DiskChunkCache = "cloud_l2_disk_chunk_cache"
    case danmakuBurstFolding = "danmaku_burst_folding"
    case adaptiveCellularPrefetch = "adaptive_cellular_prefetch"
    case spotlightAutoIndexing = "spotlight_auto_indexing"
    case handoffContinuity = "handoff_continuity"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .aiFrameInterpolation: "AI 智能补帧"
        case .quarkCDNMirrorFailover: "夸克高速节点自动容灾"
        case .cloudL2DiskChunkCache: "云盘二级磁盘分块缓存"
        case .danmakuBurstFolding: "高能弹幕自动折叠"
        case .adaptiveCellularPrefetch: "蜂窝网络自适应预加载"
        case .spotlightAutoIndexing: "系统聚焦搜索索引"
        case .handoffContinuity: "接力跨设备续播"
        }
    }

    public var defaultValue: Bool {
        switch self {
        case .aiFrameInterpolation: false
        case .quarkCDNMirrorFailover: true
        case .cloudL2DiskChunkCache: true
        case .danmakuBurstFolding: true
        case .adaptiveCellularPrefetch: true
        case .spotlightAutoIndexing: true
        case .handoffContinuity: true
        }
    }
}

/// Thread-safe runtime feature flag store backed by `UserDefaults`.
public final class FeatureFlagRegistry: @unchecked Sendable {
    public static let shared = FeatureFlagRegistry()

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let keyPrefix: String
    private var cache: [PlozzFeatureFlag: Bool] = [:]

    public init(defaults: UserDefaults = .standard, keyPrefix: String = "plozz.ff.v1.") {
        self.defaults = defaults
        self.keyPrefix = keyPrefix
        for flag in PlozzFeatureFlag.allCases {
            let key = keyPrefix + flag.rawValue
            if defaults.object(forKey: key) != nil {
                cache[flag] = defaults.bool(forKey: key)
            } else {
                cache[flag] = flag.defaultValue
            }
        }
    }

    public func isEnabled(_ flag: PlozzFeatureFlag) -> Bool {
        lock.withLock {
            cache[flag] ?? flag.defaultValue
        }
    }

    public func setEnabled(_ enabled: Bool, for flag: PlozzFeatureFlag) {
        lock.withLock {
            cache[flag] = enabled
        }
        defaults.set(enabled, forKey: keyPrefix + flag.rawValue)
    }

    public func resetToDefaults() {
        lock.withLock {
            for flag in PlozzFeatureFlag.allCases {
                cache[flag] = flag.defaultValue
            }
        }
        for flag in PlozzFeatureFlag.allCases {
            defaults.removeObject(forKey: keyPrefix + flag.rawValue)
        }
    }

    public func snapshot() -> [PlozzFeatureFlag: Bool] {
        lock.withLock { cache }
    }
}

// MARK: - N092: PerformanceTelemetryRingBuffer

/// Single immutable telemetry sample captured in O(1) without heap allocation per slot.
public struct PerformanceTelemetrySample: Sendable, Codable, Equatable {
    public let timestamp: TimeInterval
    public let fps: Double
    public let frameTimeMs: Double
    public let memoryFootprintMB: Double
    public let cacheHitRate: Double

    public init(
        timestamp: TimeInterval,
        fps: Double,
        frameTimeMs: Double,
        memoryFootprintMB: Double,
        cacheHitRate: Double
    ) {
        self.timestamp = timestamp.isFinite ? timestamp : 0
        self.fps = fps.isFinite ? max(0, fps) : 0
        self.frameTimeMs = frameTimeMs.isFinite ? max(0, frameTimeMs) : 0
        self.memoryFootprintMB = memoryFootprintMB.isFinite ? max(0, memoryFootprintMB) : 0
        self.cacheHitRate = cacheHitRate.isFinite ? min(1, max(0, cacheHitRate)) : 0
    }
}

/// Aggregated statistics summary produced from `PerformanceTelemetryRingBuffer`.
public struct PerformanceTelemetrySummary: Sendable, Codable, Equatable {
    public let sampleCount: Int
    public let averageFPS: Double
    public let minFPS: Double
    public let p95FrameTimeMs: Double
    public let peakMemoryMB: Double
    public let averageCacheHitRate: Double
}

/// Fixed-capacity O(1) circular ring buffer for live FPS/frame-time/memory/cache-hit telemetry
/// with deterministic JSON diagnostic export.
public final class PerformanceTelemetryRingBuffer: @unchecked Sendable {
    public static let shared = PerformanceTelemetryRingBuffer(capacity: 300)

    private let lock = NSLock()
    private let capacity: Int
    private var storage: [PerformanceTelemetrySample]
    private var writeIndex: Int = 0
    private var countStored: Int = 0

    public init(capacity: Int = 300) {
        let safeCap = max(1, capacity)
        self.capacity = safeCap
        let placeholder = PerformanceTelemetrySample(
            timestamp: 0, fps: 0, frameTimeMs: 0, memoryFootprintMB: 0, cacheHitRate: 0
        )
        self.storage = Array(repeating: placeholder, count: safeCap)
    }

    /// O(1) append overwriting the oldest sample once capacity is reached.
    public func append(_ sample: PerformanceTelemetrySample) {
        lock.withLock {
            storage[writeIndex] = sample
            writeIndex = (writeIndex + 1) % capacity
            if countStored < capacity {
                countStored += 1
            }
        }
    }

    public var count: Int {
        lock.withLock { countStored }
    }

    public func samplesChronological() -> [PerformanceTelemetrySample] {
        lock.withLock {
            guard countStored > 0 else { return [] }
            if countStored < capacity {
                return Array(storage[0..<countStored])
            }
            var result: [PerformanceTelemetrySample] = []
            result.reserveCapacity(capacity)
            result.append(contentsOf: storage[writeIndex..<capacity])
            result.append(contentsOf: storage[0..<writeIndex])
            return result
        }
    }

    public func summary() -> PerformanceTelemetrySummary {
        let items = samplesChronological()
        guard !items.isEmpty else {
            return PerformanceTelemetrySummary(
                sampleCount: 0,
                averageFPS: 0,
                minFPS: 0,
                p95FrameTimeMs: 0,
                peakMemoryMB: 0,
                averageCacheHitRate: 0
            )
        }
        var fpsSum = 0.0
        var minFPS = Double.greatestFiniteMagnitude
        var peakMemory = 0.0
        var hitRateSum = 0.0
        var frameTimes: [Double] = []
        frameTimes.reserveCapacity(items.count)

        for item in items {
            fpsSum += item.fps
            if item.fps < minFPS { minFPS = item.fps }
            if item.memoryFootprintMB > peakMemory { peakMemory = item.memoryFootprintMB }
            hitRateSum += item.cacheHitRate
            frameTimes.append(item.frameTimeMs)
        }
        frameTimes.sort()
        let p95Index = min(frameTimes.count - 1, Int(Double(frameTimes.count - 1) * 0.95))

        return PerformanceTelemetrySummary(
            sampleCount: items.count,
            averageFPS: fpsSum / Double(items.count),
            minFPS: minFPS == .greatestFiniteMagnitude ? 0 : minFPS,
            p95FrameTimeMs: frameTimes[p95Index],
            peakMemoryMB: peakMemory,
            averageCacheHitRate: hitRateSum / Double(items.count)
        )
    }

    public func exportDiagnosticJSON() throws -> Data {
        struct ExportEnvelope: Codable {
            let exportedAt: Date
            let summary: PerformanceTelemetrySummary
            let samples: [PerformanceTelemetrySample]
        }
        let envelope = ExportEnvelope(
            exportedAt: Date(),
            summary: summary(),
            samples: samplesChronological()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(envelope)
    }

    public func clear() {
        lock.withLock {
            writeIndex = 0
            countStored = 0
        }
    }
}

// MARK: - N093: MemoryPressureCoordinator

/// Severity level for coordinated cache eviction across photo, chunk, and danmaku subsystems.
public enum MemoryPressureLevel: String, Sendable, Equatable {
    case warning
    case critical
}

/// Central iOS memory-warning fan-out coordinator clearing registered caches cleanly on demand
/// or when `UIApplication.didReceiveMemoryWarningNotification` fires.
public final class MemoryPressureCoordinator: @unchecked Sendable {
    public static let shared = MemoryPressureCoordinator()

    private let lock = NSLock()
    private var handlers: [UUID: @Sendable (MemoryPressureLevel) -> Void] = [:]
    private var warningCount: Int = 0
    private var lastEventAt: Date?
    private var observerToken: NSObjectProtocol?

    public init(observeSystemNotifications: Bool = true) {
        if observeSystemNotifications {
            observerToken = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.trigger(level: .warning)
            }
        }
    }

    deinit {
        if let token = observerToken {
            NotificationCenter.default.removeObserver(token)
        }
    }

    @discardableResult
    public func registerHandler(_ handler: @escaping @Sendable (MemoryPressureLevel) -> Void) -> UUID {
        let token = UUID()
        lock.withLock {
            handlers[token] = handler
        }
        return token
    }

    public func unregisterHandler(_ token: UUID) {
        lock.withLock {
            handlers.removeValue(forKey: token)
        }
    }

    @discardableResult
    public func trigger(level: MemoryPressureLevel = .warning) -> Int {
        let snapshot: [@Sendable (MemoryPressureLevel) -> Void] = lock.withLock {
            warningCount += 1
            lastEventAt = Date()
            return Array(handlers.values)
        }
        for handler in snapshot {
            handler(level)
        }
        return snapshot.count
    }

    public func stats() -> (warningCount: Int, registeredHandlers: Int, lastEventAt: Date?) {
        lock.withLock {
            (warningCount, handlers.count, lastEventAt)
        }
    }
}

// MARK: - N094: AdaptiveNetworkQualityPolicy

/// Simplified network path characteristics used for pure, testable prefetch policy tuning.
public struct NetworkPathSnapshot: Sendable, Equatable {
    public enum InterfaceKind: String, Sendable, Equatable {
        case offline
        case wifi
        case wiredEthernet
        case cellular
        case other
    }

    public let interface: InterfaceKind
    public let isExpensive: Bool
    public let isConstrained: Bool

    public init(
        interface: InterfaceKind,
        isExpensive: Bool = false,
        isConstrained: Bool = false
    ) {
        self.interface = interface
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }

    public init(path: NWPath) {
        if path.status != .satisfied {
            self.interface = .offline
        } else if path.usesInterfaceType(.wiredEthernet) {
            self.interface = .wiredEthernet
        } else if path.usesInterfaceType(.wifi) {
            self.interface = .wifi
        } else if path.usesInterfaceType(.cellular) {
            self.interface = .cellular
        } else {
            self.interface = .other
        }
        self.isExpensive = path.isExpensive
        self.isConstrained = path.isConstrained
    }
}

/// Output policy governing cloud chunk prefetching, download parallelism, and next-episode pre-caching.
public struct AdaptivePrefetchRecommendation: Sendable, Equatable {
    public let prefetchChunkCount: Int
    public let maxConcurrentDownloadSegments: Int
    public let chunkSizeBytes: Int
    public let allowNextEpisodePreload: Bool
    public let allowBackgroundDownloads: Bool
    public let profileLabel: String

    public init(
        prefetchChunkCount: Int,
        maxConcurrentDownloadSegments: Int,
        chunkSizeBytes: Int,
        allowNextEpisodePreload: Bool,
        allowBackgroundDownloads: Bool,
        profileLabel: String
    ) {
        self.prefetchChunkCount = prefetchChunkCount
        self.maxConcurrentDownloadSegments = maxConcurrentDownloadSegments
        self.chunkSizeBytes = chunkSizeBytes
        self.allowNextEpisodePreload = allowNextEpisodePreload
        self.allowBackgroundDownloads = allowBackgroundDownloads
        self.profileLabel = profileLabel
    }
}

/// Evaluates `NWPathMonitor` updates into deterministic cloud/local prefetch & download policies.
public final class AdaptiveNetworkQualityPolicy: @unchecked Sendable {
    public static let shared = AdaptiveNetworkQualityPolicy()

    private let lock = NSLock()
    private var currentPath = NetworkPathSnapshot(interface: .wifi)
    private var currentRecommendation = AdaptiveNetworkQualityPolicy.recommendation(
        for: NetworkPathSnapshot(interface: .wifi)
    )
    private var monitor: NWPathMonitor?

    public init() {}

    deinit {
        stopMonitoring()
    }

    public static func recommendation(
        for path: NetworkPathSnapshot,
        allowCellularPrefetch: Bool = true
    ) -> AdaptivePrefetchRecommendation {
        switch path.interface {
        case .offline:
            return AdaptivePrefetchRecommendation(
                prefetchChunkCount: 0,
                maxConcurrentDownloadSegments: 0,
                chunkSizeBytes: 256 * 1024,
                allowNextEpisodePreload: false,
                allowBackgroundDownloads: false,
                profileLabel: "离线模式"
            )
        case .wiredEthernet:
            return AdaptivePrefetchRecommendation(
                prefetchChunkCount: 6,
                maxConcurrentDownloadSegments: 6,
                chunkSizeBytes: 2 * 1024 * 1024,
                allowNextEpisodePreload: true,
                allowBackgroundDownloads: true,
                profileLabel: "高速有线"
            )
        case .wifi:
            if path.isConstrained {
                return AdaptivePrefetchRecommendation(
                    prefetchChunkCount: 2,
                    maxConcurrentDownloadSegments: 2,
                    chunkSizeBytes: 512 * 1024,
                    allowNextEpisodePreload: false,
                    allowBackgroundDownloads: false,
                    profileLabel: "Wi-Fi 低数据模式"
                )
            }
            return AdaptivePrefetchRecommendation(
                prefetchChunkCount: 4,
                maxConcurrentDownloadSegments: 4,
                chunkSizeBytes: 1024 * 1024,
                allowNextEpisodePreload: true,
                allowBackgroundDownloads: true,
                profileLabel: "Wi-Fi 极速"
            )
        case .cellular:
            if path.isConstrained || !allowCellularPrefetch {
                return AdaptivePrefetchRecommendation(
                    prefetchChunkCount: 1,
                    maxConcurrentDownloadSegments: 1,
                    chunkSizeBytes: 256 * 1024,
                    allowNextEpisodePreload: false,
                    allowBackgroundDownloads: false,
                    profileLabel: "蜂窝省流"
                )
            }
            return AdaptivePrefetchRecommendation(
                prefetchChunkCount: 2,
                maxConcurrentDownloadSegments: 2,
                chunkSizeBytes: 512 * 1024,
                allowNextEpisodePreload: false,
                allowBackgroundDownloads: false,
                profileLabel: "蜂窝均衡"
            )
        case .other:
            return AdaptivePrefetchRecommendation(
                prefetchChunkCount: path.isExpensive ? 1 : 3,
                maxConcurrentDownloadSegments: path.isExpensive ? 1 : 3,
                chunkSizeBytes: 512 * 1024,
                allowNextEpisodePreload: !path.isExpensive && !path.isConstrained,
                allowBackgroundDownloads: !path.isExpensive && !path.isConstrained,
                profileLabel: path.isExpensive ? "计费网络" : "标准网络"
            )
        }
    }

    public func startMonitoring(
        featureFlags: FeatureFlagRegistry = .shared
    ) {
        let newMonitor = NWPathMonitor()
        newMonitor.pathUpdateHandler = { [weak self] nwPath in
            guard let self else { return }
            let snapshot = NetworkPathSnapshot(path: nwPath)
            let allowCell = featureFlags.isEnabled(.adaptiveCellularPrefetch)
            let rec = Self.recommendation(for: snapshot, allowCellularPrefetch: allowCell)
            self.lock.withLock {
                self.currentPath = snapshot
                self.currentRecommendation = rec
            }
        }
        let previous = lock.withLock { () -> NWPathMonitor? in
            let old = monitor
            monitor = newMonitor
            return old
        }
        previous?.cancel()
        newMonitor.start(queue: DispatchQueue(label: "com.thatcube.plozz.network.policy", qos: .utility))
    }

    public func stopMonitoring() {
        let active = lock.withLock { () -> NWPathMonitor? in
            let old = monitor
            monitor = nil
            return old
        }
        active?.cancel()
    }

    public func snapshot() -> (path: NetworkPathSnapshot, recommendation: AdaptivePrefetchRecommendation) {
        lock.withLock { (currentPath, currentRecommendation) }
    }
}
#endif
