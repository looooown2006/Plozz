import Foundation
import CryptoKit
import MediaTransportCore

// MARK: - N006: Cloud Duplicate-File Finder

/// Group of duplicate files detected across one or more cloud drive accounts.
public struct CloudDriveDuplicateGroup: Hashable, Identifiable, Sendable {
    public struct Item: Hashable, Sendable {
        public let accountID: String
        public let provider: CloudDriveProvider
        public let entry: RemoteFileEntry

        public init(accountID: String, provider: CloudDriveProvider, entry: RemoteFileEntry) {
            self.accountID = accountID
            self.provider = provider
            self.entry = entry
        }
    }

    public let id: String
    public let matchBasis: String
    public let fileSizeBytes: Int64
    public let items: [Item]

    public var reclaimableBytes: Int64 {
        guard items.count > 1 else { return 0 }
        return fileSizeBytes * Int64(items.count - 1)
    }

    public init(id: String, matchBasis: String, fileSizeBytes: Int64, items: [Item]) {
        self.id = id
        self.matchBasis = matchBasis
        self.fileSizeBytes = max(0, fileSizeBytes)
        self.items = items
    }
}

/// Finds duplicate cloud files in O(N) using strong ETag/MD5 fingerprints with `(size, normalizedName)` fallback (N006).
public enum CloudDriveDuplicateFinder {
    public static func findDuplicates(
        in items: [CloudDriveDuplicateGroup.Item],
        minimumSizeBytes: Int64 = 1024
    ) -> [CloudDriveDuplicateGroup] {
        var buckets: [String: (basis: String, size: Int64, items: [CloudDriveDuplicateGroup.Item])] = [:]
        var seenItemKeys: Set<String> = []
        buckets.reserveCapacity(items.count / 2)
        seenItemKeys.reserveCapacity(items.count)

        for item in items where item.entry.kind == .file {
            let identityKey = "\(item.accountID)\u{0}\(item.entry.relativePath)"
            guard seenItemKeys.insert(identityKey).inserted else { continue }
            let size = item.entry.size ?? 0
            guard size >= minimumSizeBytes else { continue }
            let key: String
            let basis: String
            if let etag = item.entry.strongETag?.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")), !etag.isEmpty {
                key = "etag|\(size)|\(etag.lowercased())"
                basis = "ETag/MD5 + 大小"
            } else {
                key = "name|\(size)|\(item.entry.name.lowercased())"
                basis = "文件名 + 大小"
            }
            if var existing = buckets[key] {
                existing.items.append(item)
                buckets[key] = existing
            } else {
                buckets[key] = (basis, size, [item])
            }
        }

        return buckets.compactMap { key, bucket in
            guard bucket.items.count > 1 else { return nil }
            return CloudDriveDuplicateGroup(
                id: key,
                matchBasis: bucket.basis,
                fileSizeBytes: bucket.size,
                items: bucket.items
            )
        }.sorted { lhs, rhs in
            if lhs.reclaimableBytes != rhs.reclaimableBytes {
                return lhs.reclaimableBytes > rhs.reclaimableBytes
            }
            return lhs.items.count > rhs.items.count
        }
    }
}

// MARK: - N007: Cloud Directory Bookmarks

/// Pinned folder bookmark across any of the 7 connected cloud drives.
public struct CloudDriveBookmark: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let accountID: String
    public let provider: CloudDriveProvider
    public let relativePath: String
    public var title: String
    public var tags: [String]
    public var visitCount: Int
    public let createdAt: Date
    public var lastVisitedAt: Date?

    public init(
        id: UUID = UUID(),
        accountID: String,
        provider: CloudDriveProvider,
        relativePath: String,
        title: String,
        tags: [String] = [],
        visitCount: Int = 0,
        createdAt: Date = Date(),
        lastVisitedAt: Date? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.provider = provider
        self.relativePath = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.title = title
        self.tags = tags
        self.visitCount = max(0, visitCount)
        self.createdAt = createdAt
        self.lastVisitedAt = lastVisitedAt
    }
}

private final class BookmarkDefaultsBox: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) { self.defaults = defaults }
}

/// Persistent actor managing pinned cloud directory bookmarks across all providers (N007).
public actor CloudDriveBookmarkStore {
    public static let shared = CloudDriveBookmarkStore()

    private let defaultsBox: BookmarkDefaultsBox
    private let storageKey = "plozz.clouddrive.bookmarks.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaultsBox = BookmarkDefaultsBox(defaults)
    }

    public func allBookmarks() -> [CloudDriveBookmark] {
        guard let data = defaultsBox.defaults.data(forKey: storageKey),
              let list = try? JSONDecoder().decode([CloudDriveBookmark].self, from: data) else {
            return []
        }
        return list
    }

    public func bookmarks(for accountID: String) -> [CloudDriveBookmark] {
        allBookmarks().filter { $0.accountID == accountID }
    }

    @discardableResult
    public func addOrUpdate(_ bookmark: CloudDriveBookmark) -> CloudDriveBookmark {
        var list = allBookmarks()
        if let idx = list.firstIndex(where: {
            $0.accountID == bookmark.accountID && $0.relativePath == bookmark.relativePath
        }) {
            var existing = list[idx]
            existing.title = bookmark.title
            existing.tags = bookmark.tags
            list[idx] = existing
            persist(list)
            return existing
        }
        list.insert(bookmark, at: 0)
        persist(list)
        return bookmark
    }

    public func recordVisit(id: UUID) {
        var list = allBookmarks()
        guard let idx = list.firstIndex(where: { $0.id == id }) else { return }
        list[idx].visitCount += 1
        list[idx].lastVisitedAt = Date()
        persist(list)
    }

    public func remove(id: UUID) {
        var list = allBookmarks()
        list.removeAll { $0.id == id }
        persist(list)
    }

    private func persist(_ list: [CloudDriveBookmark]) {
        if let encoded = try? JSONEncoder().encode(list) {
            defaultsBox.defaults.set(encoded, forKey: storageKey)
        }
    }
}

// MARK: - N008: Cloud Batch Rename / Move Planner & Executor

/// Single rename operation planned by `CloudDriveBatchFileManager`.
public struct CloudDriveBatchRenameItem: Hashable, Sendable {
    public let originalRelativePath: String
    public let originalName: String
    public let proposedName: String
    public let hasConflict: Bool

    public init(
        originalRelativePath: String,
        originalName: String,
        proposedName: String,
        hasConflict: Bool
    ) {
        self.originalRelativePath = originalRelativePath
        self.originalName = originalName
        self.proposedName = proposedName
        self.hasConflict = hasConflict
    }
}

/// Rule describing how to transform filenames in a batch rename operation.
public enum CloudDriveRenameRule: Hashable, Sendable {
    case replace(pattern: String, replacement: String, isRegex: Bool)
    case addPrefix(String)
    case addSuffixBeforeExtension(String)
    case sequential(prefix: String, startIndex: Int, padWidth: Int)
}

/// Plans conflict-checked batch renames and executes rename/move/delete batches against mutable cloud backends (N008).
public enum CloudDriveBatchFileManager {
    public static func planBatchRename(
        entries: [RemoteFileEntry],
        rule: CloudDriveRenameRule
    ) -> [CloudDriveBatchRenameItem] {
        var proposedNames: [String] = []
        proposedNames.reserveCapacity(entries.count)

        let compiledRegex: NSRegularExpression?
        if case .replace(let pattern, _, true) = rule {
            compiledRegex = try? NSRegularExpression(pattern: pattern, options: [])
        } else {
            compiledRegex = nil
        }

        for (index, entry) in entries.enumerated() {
            let name = entry.name
            let transformed: String
            switch rule {
            case .replace(let pattern, let replacement, let isRegex):
                if isRegex, let regex = compiledRegex {
                    let range = NSRange(name.startIndex..<name.endIndex, in: name)
                    transformed = regex.stringByReplacingMatches(in: name, options: [], range: range, withTemplate: replacement)
                } else if !pattern.isEmpty {
                    transformed = name.replacingOccurrences(of: pattern, with: replacement)
                } else {
                    transformed = name
                }
            case .addPrefix(let prefix):
                transformed = prefix + name
            case .addSuffixBeforeExtension(let suffix):
                let url = URL(fileURLWithPath: name)
                let ext = url.pathExtension
                if ext.isEmpty {
                    transformed = name + suffix
                } else {
                    let stem = url.deletingPathExtension().lastPathComponent
                    transformed = "\(stem)\(suffix).\(ext)"
                }
            case .sequential(let prefix, let startIndex, let padWidth):
                let url = URL(fileURLWithPath: name)
                let ext = url.pathExtension
                let numStr = String(startIndex + index)
                let padded = numStr.count < padWidth
                    ? String(repeating: "0", count: padWidth - numStr.count) + numStr
                    : numStr
                transformed = ext.isEmpty ? "\(prefix)\(padded)" : "\(prefix)\(padded).\(ext)"
            }
            proposedNames.append(transformed)
        }

        var counts: [String: Int] = [:]
        for name in proposedNames {
            counts[name.lowercased(), default: 0] += 1
        }

        return zip(entries, proposedNames).map { entry, newName in
            let conflict = newName.isEmpty
                || newName.contains("/")
                || (counts[newName.lowercased()] ?? 0) > 1
            return CloudDriveBatchRenameItem(
                originalRelativePath: entry.relativePath,
                originalName: entry.name,
                proposedName: newName,
                hasConflict: conflict
            )
        }
    }

    /// Executes a conflict-free rename plan sequentially against any `CloudDriveMutableBackendClient` (e.g. `QuarkPanClient`).
    public static func executeRenamePlan(
        _ plan: [CloudDriveBatchRenameItem],
        client: any CloudDriveMutableBackendClient,
        rootPath: String = "/",
        tokens: CloudDriveTokens
    ) async throws -> [RemoteFileEntry] {
        var renamed: [RemoteFileEntry] = []
        for item in plan {
            try Task.checkCancellation()
            guard !item.hasConflict, item.proposedName != item.originalName else { continue }
            let updated = try await client.renameFile(
                relativePath: item.originalRelativePath,
                newName: item.proposedName,
                rootPath: rootPath,
                tokens: tokens
            )
            renamed.append(updated)
        }
        return renamed
    }
}

// MARK: - N009: CDN Mirror Auto-Failover Coordinator

/// Tracks per-host CDN health with circuit-breaker cooldowns and automatically fails over to healthy mirrors (N009).
public actor CloudDriveCDNFailoverCoordinator {
    public static let shared = CloudDriveCDNFailoverCoordinator()

    private struct HostHealth {
        var consecutiveFailures: Int = 0
        var lastLatencyMs: Double?
        var openUntil: Date?
    }

    private var healthByHost: [String: HostHealth] = [:]
    private let failureThreshold: Int
    private let cooldownSeconds: TimeInterval

    public init(failureThreshold: Int = 3, cooldownSeconds: TimeInterval = 60) {
        self.failureThreshold = max(1, failureThreshold)
        self.cooldownSeconds = max(5, cooldownSeconds)
    }

    public func recordSuccess(for url: URL, latencyMs: Double? = nil) {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return }
        var state = healthByHost[host] ?? HostHealth()
        state.consecutiveFailures = 0
        state.openUntil = nil
        if let latencyMs {
            state.lastLatencyMs = latencyMs
        }
        healthByHost[host] = state
    }

    public func recordFailure(for url: URL, now: Date = Date()) {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return }
        var state = healthByHost[host] ?? HostHealth()
        state.consecutiveFailures += 1
        if state.consecutiveFailures >= failureThreshold {
            state.openUntil = now.addingTimeInterval(cooldownSeconds)
        }
        healthByHost[host] = state
    }

    public func isCircuitOpen(for url: URL, now: Date = Date()) -> Bool {
        guard let host = url.host?.lowercased(),
              let openUntil = healthByHost[host]?.openUntil else {
            return false
        }
        return now < openUntil
    }

    /// Selects the highest-priority healthy mirror URL from `candidates`, falling back to the least-failed host if all are open.
    public func selectBestMirror(from candidates: [URL], now: Date = Date()) -> URL? {
        guard !candidates.isEmpty else { return nil }
        let healthy = candidates.filter { !isCircuitOpen(for: $0, now: now) }
        let pool = healthy.isEmpty ? candidates : healthy
        return pool.min { lhs, rhs in
            let lHost = lhs.host?.lowercased() ?? ""
            let rHost = rhs.host?.lowercased() ?? ""
            let lHealth = healthByHost[lHost]
            let rHealth = healthByHost[rHost]
            let lFails = lHealth?.consecutiveFailures ?? 0
            let rFails = rHealth?.consecutiveFailures ?? 0
            if lFails != rFails { return lFails < rFails }
            return (lHealth?.lastLatencyMs ?? 1000) < (rHealth?.lastLatencyMs ?? 1000)
        }
    }

    public func reset() {
        healthByHost.removeAll()
    }
}

// MARK: - N012: Cross-Cloud Transfer Planner

/// Action classification for a single file in a cross-cloud sync/transfer plan.
public enum CrossCloudTransferActionKind: String, Codable, Hashable, Sendable {
    case copyMissing
    case overwriteNewer
    case skipIdentical
}

/// Planned item inside a `CrossCloudTransferPlan`.
public struct CrossCloudTransferItem: Hashable, Sendable {
    public let relativePath: String
    public let sourceSizeBytes: Int64
    public let action: CrossCloudTransferActionKind

    public init(relativePath: String, sourceSizeBytes: Int64, action: CrossCloudTransferActionKind) {
        self.relativePath = relativePath
        self.sourceSizeBytes = max(0, sourceSizeBytes)
        self.action = action
    }
}

/// Complete diff & transfer cost estimate between two cloud accounts/folders (N012).
public struct CrossCloudTransferPlan: Hashable, Sendable {
    public let sourceAccountID: String
    public let destinationAccountID: String
    public let items: [CrossCloudTransferItem]
    public let totalBytesToTransfer: Int64
    public let estimatedDurationSeconds: TimeInterval?

    public var copyCount: Int { items.filter { $0.action == .copyMissing }.count }
    public var overwriteCount: Int { items.filter { $0.action == .overwriteNewer }.count }
    public var skippedCount: Int { items.filter { $0.action == .skipIdentical }.count }

    public init(
        sourceAccountID: String,
        destinationAccountID: String,
        items: [CrossCloudTransferItem],
        totalBytesToTransfer: Int64,
        estimatedDurationSeconds: TimeInterval?
    ) {
        self.sourceAccountID = sourceAccountID
        self.destinationAccountID = destinationAccountID
        self.items = items
        self.totalBytesToTransfer = max(0, totalBytesToTransfer)
        self.estimatedDurationSeconds = estimatedDurationSeconds
    }
}

/// Computes an O(N) diff plan for transferring or mirroring files between any two cloud accounts (N012).
public enum CrossCloudTransferPlanner {
    public static func buildPlan(
        sourceAccountID: String,
        destinationAccountID: String,
        sourceEntries: [RemoteFileEntry],
        destinationEntries: [RemoteFileEntry],
        estimatedThroughputBytesPerSecond: Double = 10 * 1024 * 1024
    ) -> CrossCloudTransferPlan {
        var destByPath: [String: RemoteFileEntry] = [:]
        destByPath.reserveCapacity(destinationEntries.count)
        for entry in destinationEntries where entry.kind == .file {
            destByPath[entry.relativePath] = entry
        }

        var items: [CrossCloudTransferItem] = []
        var bytesToTransfer: Int64 = 0

        for src in sourceEntries where src.kind == .file {
            let srcSize = src.size ?? 0
            if let existing = destByPath[src.relativePath] {
                let sameETag = (src.strongETag != nil && src.strongETag == existing.strongETag)
                let sameSize = (src.size != nil && src.size == existing.size)
                let srcNewer = (src.modifiedAt ?? .distantPast) > (existing.modifiedAt ?? .distantPast)

                if sameETag || (sameSize && !srcNewer) {
                    items.append(CrossCloudTransferItem(
                        relativePath: src.relativePath,
                        sourceSizeBytes: srcSize,
                        action: .skipIdentical
                    ))
                } else {
                    bytesToTransfer += srcSize
                    items.append(CrossCloudTransferItem(
                        relativePath: src.relativePath,
                        sourceSizeBytes: srcSize,
                        action: .overwriteNewer
                    ))
                }
            } else {
                bytesToTransfer += srcSize
                items.append(CrossCloudTransferItem(
                    relativePath: src.relativePath,
                    sourceSizeBytes: srcSize,
                    action: .copyMissing
                ))
            }
        }

        let eta = estimatedThroughputBytesPerSecond > 0
            ? Double(bytesToTransfer) / estimatedThroughputBytesPerSecond
            : nil
        return CrossCloudTransferPlan(
            sourceAccountID: sourceAccountID,
            destinationAccountID: destinationAccountID,
            items: items,
            totalBytesToTransfer: bytesToTransfer,
            estimatedDurationSeconds: eta
        )
    }
}

// MARK: - N013: `.strm` Media Library Generator

/// Single `.strm` file descriptor produced by `CloudDriveStrmGenerator`.
public struct CloudDriveStrmEntry: Hashable, Sendable {
    public let relativeStrmPath: String
    public let streamURLString: String
    public let sourceRelativePath: String

    public init(relativeStrmPath: String, streamURLString: String, sourceRelativePath: String) {
        self.relativeStrmPath = relativeStrmPath
        self.streamURLString = streamURLString
        self.sourceRelativePath = sourceRelativePath
    }
}

/// Generates Emby/Jellyfin/Plex/Infuse `.strm` libraries from cloud drive folder listings (N013).
public enum CloudDriveStrmGenerator {
    public static let defaultVideoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "ts", "m2ts", "flv", "wmv", "webm", "rmvb", "iso"
    ]

    /// Builds `.strm` entries for every matching media file using `baseURL` (e.g. `http://127.0.0.1:5244/d/quark`).
    public static func generateEntries(
        from entries: [RemoteFileEntry],
        baseURL: URL,
        allowedExtensions: Set<String> = defaultVideoExtensions
    ) -> [CloudDriveStrmEntry] {
        let baseStr = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let allowed = CharacterSet.urlPathAllowed
        var result: [CloudDriveStrmEntry] = []

        for entry in entries where entry.kind == .file {
            let ext = URL(fileURLWithPath: entry.name).pathExtension.lowercased()
            guard allowedExtensions.contains(ext) else { continue }

            let encodedPath = entry.relativePath
                .split(separator: "/")
                .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
                .joined(separator: "/")
            let streamURL = "\(baseStr)/\(encodedPath)"

            let strmPath = URL(fileURLWithPath: entry.relativePath)
                .deletingPathExtension()
                .path
                .trimmingCharacters(in: CharacterSet(charactersIn: "/")) + ".strm"
            result.append(CloudDriveStrmEntry(
                relativeStrmPath: strmPath,
                streamURLString: streamURL,
                sourceRelativePath: entry.relativePath
            ))
        }
        return result
    }

    /// Writes generated `.strm` files into `outputDirectory`, creating nested folders automatically.
    @discardableResult
    public static func writeToDisk(
        _ entries: [CloudDriveStrmEntry],
        outputDirectory: URL
    ) throws -> Int {
        let fm = FileManager.default
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        var written = 0
        for item in entries {
            let targetURL = outputDirectory.appendingPathComponent(item.relativeStrmPath)
            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((item.streamURLString + "\n").utf8).write(to: targetURL, options: .atomic)
            written += 1
        }
        return written
    }
}

// MARK: - N014: WebDAV Bridge Config Builder

/// Structured WebDAV / mount bridge configuration generated from any connected cloud account (N014).
public struct CloudDriveWebDAVBridgeConfig: Codable, Hashable, Sendable {
    public let accountID: String
    public let provider: CloudDriveProvider
    public let mountPath: String
    public let endpointURL: URL
    public let requiredHeaders: [String: String]
    public let driverName: String
    public let alistDriverJSON: String

    public init(
        accountID: String,
        provider: CloudDriveProvider,
        mountPath: String,
        endpointURL: URL,
        requiredHeaders: [String: String],
        driverName: String,
        alistDriverJSON: String
    ) {
        self.accountID = accountID
        self.provider = provider
        self.mountPath = mountPath
        self.endpointURL = endpointURL
        self.requiredHeaders = requiredHeaders
        self.driverName = driverName
        self.alistDriverJSON = alistDriverJSON
    }
}

/// Builds ready-to-import WebDAV / Alist bridge configurations for Quark Pan and all other cloud drives (N014).
public enum CloudDriveWebDAVBridgeBuilder {
    public static func buildConfig(
        account: CloudDriveAccount,
        tokens: CloudDriveTokens,
        bridgeHost: String = "127.0.0.1",
        bridgePort: Int = 5244,
        useTLS: Bool = false
    ) -> CloudDriveWebDAVBridgeConfig {
        let safeMount = "/" + account.displayName
            .replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = useTLS ? "https" : "http"
        let encodedMount = safeMount.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? safeMount
        let endpoint = URL(string: "\(scheme)://\(bridgeHost):\(bridgePort)/dav\(encodedMount)")
            ?? URL(string: "http://127.0.0.1:5244/dav")!

        let driver: String
        var headers: [String: String] = [:]
        var addition: [String: Any] = ["root_folder_path": account.rootPath]

        switch account.provider {
        case .quarkPan:
            driver = "Quark"
            headers["Referer"] = QuarkPanClient.defaultReferer
            headers["User-Agent"] = QuarkPanClient.requiredUserAgent
            if let cookie = tokens.cookieHeaderValue {
                headers["Cookie"] = cookie
                addition["cookie"] = cookie
            }
            addition["order_by"] = "name"
            addition["order_direction"] = "asc"
        case .baiduPan:
            driver = "BaiduNetdisk"
            headers["User-Agent"] = BaiduPanClient.requiredUserAgent
            headers["Referer"] = BaiduPanClient.defaultReferer
            addition["refresh_token"] = tokens.refreshToken ?? ""
            addition["client_id"] = tokens.clientID ?? ""
        case .cloud123:
            driver = "123PanOpen"
            addition["client_id"] = tokens.clientID ?? ""
        case .guangya:
            driver = "GuangyaCloud"
        case .oneDrive:
            driver = "Onedrive"
            addition["refresh_token"] = tokens.refreshToken ?? ""
        case .googleDrive:
            driver = "GoogleDrive"
            addition["refresh_token"] = tokens.refreshToken ?? ""
        case .dropbox:
            driver = "Dropbox"
            addition["refresh_token"] = tokens.refreshToken ?? ""
        }

        let payload: [String: Any] = [
            "mount_path": safeMount,
            "driver": driver,
            "addition": addition
        ]
        let jsonData = (try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        let jsonText = String(data: jsonData, encoding: .utf8) ?? "{}"

        return CloudDriveWebDAVBridgeConfig(
            accountID: account.id,
            provider: account.provider,
            mountPath: safeMount,
            endpointURL: endpoint,
            requiredHeaders: headers,
            driverName: driver,
            alistDriverJSON: jsonText
        )
    }
}

// MARK: - N015: Cloud Quota Alert Monitor

/// Severity level for a cloud storage quota warning.
public enum CloudDriveQuotaAlertSeverity: String, Codable, Hashable, Sendable {
    case normal
    case warning
    case critical
}

/// Structured alert emitted when a cloud account exceeds configured storage utilization thresholds (N015).
public struct CloudDriveQuotaAlert: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let provider: CloudDriveProvider
    public let accountID: String?
    public let severity: CloudDriveQuotaAlertSeverity
    public let usedRatio: Double
    public let freeBytes: Int64
    public let message: String

    public init(
        provider: CloudDriveProvider,
        accountID: String?,
        severity: CloudDriveQuotaAlertSeverity,
        usedRatio: Double,
        freeBytes: Int64,
        message: String
    ) {
        self.id = "\(provider.rawValue)::\(accountID ?? "default")"
        self.provider = provider
        self.accountID = accountID
        self.severity = severity
        self.usedRatio = usedRatio
        self.freeBytes = freeBytes
        self.message = message
    }
}

/// Evaluates `CloudDriveQuotaInfo` snapshots against warning/critical thresholds (N015).
public struct CloudDriveQuotaAlertMonitor: Sendable {
    public let warningThreshold: Double
    public let criticalThreshold: Double

    public init(warningThreshold: Double = 0.80, criticalThreshold: Double = 0.95) {
        self.warningThreshold = max(0.1, min(0.99, warningThreshold))
        self.criticalThreshold = max(self.warningThreshold, min(1.0, criticalThreshold))
    }

    public func evaluate(_ quotas: [CloudDriveQuotaInfo]) -> [CloudDriveQuotaAlert] {
        quotas.compactMap { quota in
            guard quota.totalBytes > 0 else { return nil }
            let ratio = quota.usedRatio
            let pct = Int((ratio * 100).rounded())
            if ratio >= criticalThreshold {
                return CloudDriveQuotaAlert(
                    provider: quota.provider,
                    accountID: quota.accountID,
                    severity: .critical,
                    usedRatio: ratio,
                    freeBytes: quota.freeBytes,
                    message: "\(quota.provider.displayName) 容量告急（已用 \(pct)%）"
                )
            }
            if ratio >= warningThreshold {
                return CloudDriveQuotaAlert(
                    provider: quota.provider,
                    accountID: quota.accountID,
                    severity: .warning,
                    usedRatio: ratio,
                    freeBytes: quota.freeBytes,
                    message: "\(quota.provider.displayName) 容量偏高（已用 \(pct)%）"
                )
            }
            return nil
        }.sorted { $0.usedRatio > $1.usedRatio }
    }
}

// MARK: - N017: Cloud File Checksum / ETag Verifier

/// Result of verifying a local file against a cloud file's ETag / MD5 / SHA-256 digest (N017).
public struct CloudDriveChecksumVerificationResult: Hashable, Sendable {
    public let algorithm: String
    public let expectedDigest: String
    public let computedDigest: String
    public let matches: Bool
    public let verifiedBytes: Int64

    public init(
        algorithm: String,
        expectedDigest: String,
        computedDigest: String,
        matches: Bool,
        verifiedBytes: Int64
    ) {
        self.algorithm = algorithm
        self.expectedDigest = expectedDigest
        self.computedDigest = computedDigest
        self.matches = matches
        self.verifiedBytes = verifiedBytes
    }
}

/// Streaming constant-memory MD5 & SHA-256 verifier for downloaded cloud files (N017).
public enum CloudDriveChecksumVerifier {
    /// Streams a file in 1 MB chunks and computes its lowercase hex MD5 digest.
    public static func computeMD5(fileURL: URL) throws -> (hex: String, byteCount: Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        var total: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    /// Streams a file in 1 MB chunks and computes its lowercase hex SHA-256 digest.
    public static func computeSHA256(fileURL: URL) throws -> (hex: String, byteCount: Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            total += Int64(chunk.count)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    /// Verifies `fileURL` against a cloud `strongETag` or hex digest (auto-detecting 32-hex MD5 vs 64-hex SHA-256).
    public static func verify(fileURL: URL, expectedETagOrHash: String) throws -> CloudDriveChecksumVerificationResult {
        let normalized = expectedETagOrHash
            .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            .lowercased()
        if normalized.count == 64 {
            let (computed, bytes) = try computeSHA256(fileURL: fileURL)
            return CloudDriveChecksumVerificationResult(
                algorithm: "SHA-256",
                expectedDigest: normalized,
                computedDigest: computed,
                matches: computed == normalized,
                verifiedBytes: bytes
            )
        } else {
            let (computed, bytes) = try computeMD5(fileURL: fileURL)
            return CloudDriveChecksumVerificationResult(
                algorithm: "MD5",
                expectedDigest: normalized,
                computedDigest: computed,
                matches: computed == normalized,
                verifiedBytes: bytes
            )
        }
    }
}
