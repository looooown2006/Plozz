import Foundation
import CryptoKit

public struct PanProgressiveSearchUpdate: Sendable {
    public let query: String
    public let items: [PanSearchResultItem]
    public let sourceStatuses: [PanSearchSourceStatus]
    public let completedCount: Int
    public let totalCount: Int
    public let elapsedMs: Int
    public let fromCache: Bool
    public let isFinished: Bool
}

public struct PanSearchCacheHit: Sendable {
    public let response: PanAggregatedSearchResponse
    public let isFresh: Bool
}

/// Actor-isolated LRU and atomic disk snapshots. Time is injectable for deterministic expiry tests.
public actor PanSearchResultCache {
    public static let shared = PanSearchResultCache()

    private struct Entry: Codable {
        let key: String
        let storedAt: Date
        let response: PanAggregatedSearchResponse
    }

    private var entries: [String: Entry] = [:]
    private var recency: [String] = []
    private let directory: URL?
    private let now: @Sendable () -> Date
    private let freshTTL: TimeInterval
    private let staleTTL: TimeInterval
    private let diskTTL: TimeInterval

    public init(
        directory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("PlozzPanSearchCache", isDirectory: true),
        freshTTL: TimeInterval = 600,
        staleTTL: TimeInterval = 3600,
        diskTTL: TimeInterval = 7200,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.freshTTL = freshTTL
        self.staleTTL = staleTTL
        self.diskTTL = diskTTL
        self.now = now
    }

    public func lookup(key: String) -> PanSearchCacheHit? {
        if let entry = entries[key] {
            let age = now().timeIntervalSince(entry.storedAt)
            if age < staleTTL {
                touch(key)
                return PanSearchCacheHit(response: entry.response, isFresh: age < freshTTL)
            }
            entries[key] = nil
            recency.removeAll { $0 == key }
        }
        guard let file = fileURL(key),
              let data = try? Data(contentsOf: file),
              let entry = try? JSONDecoder().decode(Entry.self, from: data), entry.key == key else { return nil }
        let age = now().timeIntervalSince(entry.storedAt)
        guard age < diskTTL else {
            try? FileManager.default.removeItem(at: file)
            return nil
        }
        if age < staleTTL { insert(entry) }
        return PanSearchCacheHit(response: entry.response, isFresh: age < freshTTL)
    }

    public func store(key: String, response: PanAggregatedSearchResponse) {
        guard !response.items.isEmpty else { return }
        let entry = Entry(key: key, storedAt: now(), response: response)
        insert(entry)
        guard let directory, let file = fileURL(key) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(entry)
            try data.write(to: file, options: .atomic)
            pruneDisk(directory)
        } catch {
            // Cache persistence is optional. The valid in-memory result remains available.
        }
    }

    public func clearAll() {
        entries.removeAll()
        recency.removeAll()
        guard let directory else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    private func touch(_ key: String) {
        recency.removeAll { $0 == key }
        recency.append(key)
    }

    private func insert(_ entry: Entry) {
        entries[entry.key] = entry
        touch(entry.key)
        if recency.count > 64 { entries[recency.removeFirst()] = nil }
    }

    private func fileURL(_ key: String) -> URL? {
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory?.appendingPathComponent(digest + ".json")
    }

    private func pruneDisk(_ directory: URL) {
        let manager = FileManager.default
        let files = (try? manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        let dated = files.filter { $0.pathExtension == "json" }.map { file in
            (file, (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }.sorted { $0.1 > $1.1 }
        for (index, entry) in dated.enumerated() where index >= 128 || now().timeIntervalSince(entry.1) >= diskTTL {
            try? manager.removeItem(at: entry.0)
        }
    }
}

public struct PanSourceHealthSnapshot: Sendable {
    public var ewmaLatencyMs: Double = 0
    public var successCount: Int = 0
    public var failureCount: Int = 0
    public var totalHits: Int = 0
    public var consecutiveFailures: Int = 0
    public var cooldownUntil: Date?
}

public actor PanSourceHealthTracker {
    public static let shared = PanSourceHealthTracker()
    private var records: [String: PanSourceHealthSnapshot] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    public func record(_ status: PanSearchSourceStatus) {
        var health = snapshot(for: status.id)
        let samples = health.successCount + health.failureCount
        health.ewmaLatencyMs = samples == 0 ? Double(status.elapsedMs)
            : 0.3 * Double(status.elapsedMs) + 0.7 * health.ewmaLatencyMs
        if status.succeeded {
            health.successCount += 1
            health.totalHits += status.resultCount
            health.consecutiveFailures = 0
            health.cooldownUntil = nil
        } else {
            health.failureCount += 1
            health.consecutiveFailures += 1
            if health.consecutiveFailures >= 2 { health.cooldownUntil = now().addingTimeInterval(180) }
        }
        records[status.id] = health
    }

    public func snapshot(for sourceID: String) -> PanSourceHealthSnapshot {
        var health = records[sourceID] ?? PanSourceHealthSnapshot()
        if let until = health.cooldownUntil, until <= now() { health.cooldownUntil = nil }
        return health
    }

    public func isCoolingDown(sourceID: String) -> Bool {
        snapshot(for: sourceID).cooldownUntil != nil
    }

    public func resetAll() { records.removeAll() }
}
