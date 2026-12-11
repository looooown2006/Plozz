import Foundation
import MediaTransportCore

/// Thread-safe box wrapping `UserDefaults` for recent search history persistence.
private final class SearchHistoryDefaultsBox: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }
}

/// A single ranked fuzzy search hit across indexed cloud drive folders (N01).
public struct CloudDriveSearchResult: Hashable, Identifiable, Sendable {
    public let id: String
    public let accountID: String
    public let provider: CloudDriveProvider
    public let entry: RemoteFileEntry
    public let score: Double
    public let parentPath: String

    public init(
        accountID: String,
        provider: CloudDriveProvider,
        entry: RemoteFileEntry,
        score: Double
    ) {
        self.id = "\(accountID)::\(entry.relativePath)"
        self.accountID = accountID
        self.provider = provider
        self.entry = entry
        self.score = score
        self.parentPath = parentRelativePath(of: entry.relativePath)
    }
}

/// Summary metrics for an account's cached search index (N01).
public struct CloudDriveSearchIndexStats: Hashable, Sendable {
    public let accountID: String
    public let indexedEntryCount: Int
    public let indexedDirectoryCount: Int
    public let indexedAt: Date

    public init(accountID: String, indexedEntryCount: Int, indexedDirectoryCount: Int, indexedAt: Date) {
        self.accountID = accountID
        self.indexedEntryCount = indexedEntryCount
        self.indexedDirectoryCount = indexedDirectoryCount
        self.indexedAt = indexedAt
    }
}

/// Cross-folder fuzzy filename search engine with cached per-account index & recent search history (N01).
public actor CloudDriveSearchEngine {
    public static let shared = CloudDriveSearchEngine()

    private struct IndexedRecord {
        let accountID: String
        let provider: CloudDriveProvider
        let entry: RemoteFileEntry
        let lowerName: String
        let lowerPath: String
    }

    private struct AccountIndex {
        let records: [IndexedRecord]
        let stats: CloudDriveSearchIndexStats
    }

    private let accountStore: CloudDriveAccountStore
    private let defaultsBox: SearchHistoryDefaultsBox
    private let historyKey = "plozz.clouddrive.search.history.v1"
    private let maxHistoryItems: Int
    private var indices: [String: AccountIndex] = [:]

    public init(
        accountStore: CloudDriveAccountStore = .shared,
        defaults: UserDefaults = .standard,
        maxHistoryItems: Int = 20
    ) {
        self.accountStore = accountStore
        self.defaultsBox = SearchHistoryDefaultsBox(defaults)
        self.maxHistoryItems = max(1, maxHistoryItems)
    }

    // MARK: - Indexing

    /// Crawls an account up to `maxDepth` with bounded concurrency and caches its filename index.
    @discardableResult
    public func indexAccount(
        _ account: CloudDriveAccount,
        client: (any CloudDriveBackendClient)? = nil,
        maxDepth: Int = 5,
        maxConcurrency: Int = 4
    ) async throws -> CloudDriveSearchIndexStats {
        guard let tokens = await accountStore.tokens(for: account.id) else {
            throw MediaTransportError.authentication(reason: "cloud drive credentials missing")
        }
        let backend = client ?? CloudDriveClientFactory.makeClient(for: account.provider)
        let boundedDepth = max(0, maxDepth)
        let concurrency = max(1, min(10, maxConcurrency))

        var allEntries: [RemoteFileEntry] = []
        var visitedDirs: Set<String> = [""]
        var dirCount = 1
        var currentLevel: [(path: String, depth: Int)] = [("", 0)]

        while !currentLevel.isEmpty {
            try Task.checkCancellation()
            var nextLevel: [(path: String, depth: Int)] = []
            var idx = 0
            while idx < currentLevel.count {
                let batchEnd = min(currentLevel.count, idx + concurrency)
                let batch = Array(currentLevel[idx..<batchEnd])
                idx = batchEnd

                let results = try await withThrowingTaskGroup(of: (Int, [RemoteFileEntry]).self) { group in
                    for item in batch {
                        group.addTask {
                            try Task.checkCancellation()
                            let entries = try await backend.list(
                                relativePath: item.path,
                                rootPath: account.rootPath,
                                tokens: tokens
                            )
                            return (item.depth, entries)
                        }
                    }
                    var collected: [(Int, [RemoteFileEntry])] = []
                    for try await r in group {
                        collected.append(r)
                    }
                    return collected
                }

                for (depth, entries) in results {
                    allEntries.append(contentsOf: entries)
                    for entry in entries where entry.kind == .directory && depth < boundedDepth {
                        if visitedDirs.insert(entry.relativePath).inserted {
                            dirCount += 1
                            nextLevel.append((entry.relativePath, depth + 1))
                        }
                    }
                }
            }
            currentLevel = nextLevel
        }

        return indexEntries(allEntries, for: account, directoryCount: dirCount)
    }

    /// Hydrates or replaces the cached search index for an account directly from pre-fetched entries.
    @discardableResult
    public func indexEntries(
        _ entries: [RemoteFileEntry],
        for account: CloudDriveAccount,
        directoryCount: Int? = nil
    ) -> CloudDriveSearchIndexStats {
        let records = entries.map { entry in
            IndexedRecord(
                accountID: account.id,
                provider: account.provider,
                entry: entry,
                lowerName: entry.name.lowercased(),
                lowerPath: entry.relativePath.lowercased()
            )
        }
        let dirCount = directoryCount ?? entries.filter { $0.kind == .directory }.count
        let stats = CloudDriveSearchIndexStats(
            accountID: account.id,
            indexedEntryCount: records.count,
            indexedDirectoryCount: dirCount,
            indexedAt: Date()
        )
        indices[account.id] = AccountIndex(records: records, stats: stats)
        return stats
    }

    public func indexStats(for accountID: String) -> CloudDriveSearchIndexStats? {
        indices[accountID]?.stats
    }

    public func invalidateIndex(accountID: String? = nil) {
        if let accountID {
            indices.removeValue(forKey: accountID)
        } else {
            indices.removeAll()
        }
    }

    // MARK: - Fuzzy Search

    /// Runs ranked fuzzy filename search across cached indices.
    public func search(
        query: String,
        accountIDs: Set<String>? = nil,
        onlyFiles: Bool = false,
        limit: Int = 50,
        recordHistory: Bool = true
    ) -> [CloudDriveSearchResult] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }

        if recordHistory {
            recordQuery(trimmed)
        }

        let lowerQuery = trimmed.lowercased()
        let tokens = lowerQuery
            .split(whereSeparator: { $0.isWhitespace || $0 == "." || $0 == "_" || $0 == "-" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return [] }

        var hits: [CloudDriveSearchResult] = []
        for (accountID, index) in indices {
            if let accountIDs, !accountIDs.contains(accountID) { continue }
            for record in index.records {
                if onlyFiles && record.entry.kind != .file { continue }
                let score = Self.fuzzyScore(
                    query: lowerQuery,
                    tokens: tokens,
                    name: record.lowerName,
                    path: record.lowerPath
                )
                if score > 0 {
                    hits.append(CloudDriveSearchResult(
                        accountID: record.accountID,
                        provider: record.provider,
                        entry: record.entry,
                        score: score
                    ))
                }
            }
        }

        hits.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 0.001 {
                return lhs.score > rhs.score
            }
            return lhs.entry.name.localizedStandardCompare(rhs.entry.name) == .orderedAscending
        }
        return hits.count > limit ? Array(hits.prefix(limit)) : hits
    }

    // MARK: - Recent Search History

    public func recentQueries() -> [String] {
        defaultsBox.defaults.stringArray(forKey: historyKey) ?? []
    }

    public func recordQuery(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var history = recentQueries()
        history.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        history.insert(trimmed, at: 0)
        if history.count > maxHistoryItems {
            history = Array(history.prefix(maxHistoryItems))
        }
        defaultsBox.defaults.set(history, forKey: historyKey)
    }

    public func removeRecentQuery(_ query: String) {
        var history = recentQueries()
        history.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
        defaultsBox.defaults.set(history, forKey: historyKey)
    }

    public func clearHistory() {
        defaultsBox.defaults.removeObject(forKey: historyKey)
    }

    // MARK: - Fuzzy Scoring Engine

    /// Computes a relevance score combining exact match, prefix match, multi-token match,
    /// and ordered fuzzy subsequence matching.
    public static func fuzzyScore(
        query: String,
        tokens: [String],
        name: String,
        path: String
    ) -> Double {
        if name == query {
            return 1000.0
        }
        if name.hasPrefix(query) {
            return 850.0 - Double(name.count - query.count) * 0.5
        }
        if let range = name.range(of: query) {
            let offset = name.distance(from: name.startIndex, to: range.lowerBound)
            return max(500.0, 720.0 - Double(offset) * 2.0)
        }

        // Multi-token AND match across filename & path.
        var matchedAllTokens = true
        var tokenScore = 0.0
        for token in tokens {
            if name.contains(token) {
                tokenScore += 180.0
            } else if path.contains(token) {
                tokenScore += 90.0
            } else if let subseqScore = subsequenceMatchScore(needle: token, haystack: name) {
                tokenScore += subseqScore
            } else {
                matchedAllTokens = false
                break
            }
        }
        if matchedAllTokens && tokenScore > 0 {
            return tokenScore
        }

        // Single-string fuzzy subsequence fallback on filename.
        return subsequenceMatchScore(needle: query, haystack: name) ?? 0.0
    }

    private static func subsequenceMatchScore(needle: String, haystack: String) -> Double? {
        guard !needle.isEmpty, needle.count <= haystack.count else { return nil }
        var nIdx = needle.startIndex
        var hIdx = haystack.startIndex
        var consecutive = 0
        var score = 0.0
        var prevWasBoundary = true

        while nIdx < needle.endIndex && hIdx < haystack.endIndex {
            let hc = haystack[hIdx]
            if hc == needle[nIdx] {
                consecutive += 1
                score += 12.0 + Double(consecutive) * 4.0 + (prevWasBoundary ? 10.0 : 0.0)
                nIdx = needle.index(after: nIdx)
            } else {
                consecutive = 0
            }
            prevWasBoundary = (hc == " " || hc == "." || hc == "_" || hc == "-" || hc == "/")
            hIdx = haystack.index(after: hIdx)
        }
        guard nIdx == needle.endIndex else { return nil }
        // Penalize long unrelated gaps.
        let compactness = Double(needle.count) / Double(max(1, haystack.count))
        return max(10.0, score * (0.4 + 0.6 * compactness))
    }
}
