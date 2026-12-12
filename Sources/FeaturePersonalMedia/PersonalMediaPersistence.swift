import Foundation

/// Background actor responsible for off-MainActor JSON encoding and atomic file writes
/// with per-key debouncing and monotonic version guards so stale writes can never overwrite newer state.
public actor PersonalMediaPersistenceActor {
    public static let shared = PersonalMediaPersistenceActor()

    private var pendingTasks: [String: Task<Void, Never>] = [:]
    private var pendingWork: [String: (version: UInt64, work: @Sendable () async -> Void)] = [:]
    private var latestVersionByKey: [String: UInt64] = [:]
    private var activeCommitVersionByKey: [String: UInt64] = [:]

    public init() {}

    /// Default application support directory for atomic JSON persistence.
    public nonisolated static func defaultStorageDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PlozzPersonalMedia", isDirectory: true)
    }

    /// Schedules a debounced off-MainActor JSON encode and optional atomic disk write.
    /// Any previous pending write for the same `key` is coalesced, and monotonically versioned
    /// to prevent out-of-order stale overwrites when a callback suspends (B068).
    public func scheduleSave<T: Encodable & Sendable>(
        _ value: T,
        key: String,
        fileURL: URL? = nil,
        debounceNanoseconds: UInt64 = 150_000_000,
        onEncoded: (@Sendable (Data) async -> Void)? = nil
    ) {
        pendingTasks[key]?.cancel()

        let version = (latestVersionByKey[key] ?? 0) &+ 1
        latestVersionByKey[key] = version

        let work: @Sendable () async -> Void = { [weak self] in
            let encoder = JSONEncoder()
            guard let data = try? encoder.encode(value) else { return }
            guard let self, await self.isVersionCurrent(version, forKey: key) else { return }
            if let fileURL {
                Self.writeAtomically(data, to: fileURL)
            }
            if let onEncoded {
                guard await self.isVersionCurrent(version, forKey: key) else { return }
                await onEncoded(data)
            }
        }

        pendingWork[key] = (version, work)

        if debounceNanoseconds == 0 {
            pendingTasks[key] = Task {
                await self.commitPending(forKey: key, expectedVersion: version)
            }
            return
        }

        pendingTasks[key] = Task {
            do {
                try await Task.sleep(nanoseconds: debounceNanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self.commitPending(forKey: key, expectedVersion: version)
        }
    }

    /// Immediately executes and awaits a pending debounced save for `key`.
    public func flush(key: String) async {
        pendingTasks[key]?.cancel()
        pendingTasks[key] = nil
        if let pending = pendingWork.removeValue(forKey: key) {
            activeCommitVersionByKey[key] = pending.version
            await pending.work()
        }
    }

    /// Immediately executes and awaits all pending debounced saves across all keys.
    public func flushAll() async {
        let tasks = pendingTasks.values
        pendingTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
        let entries = Array(pendingWork)
        pendingWork.removeAll()
        for (key, pending) in entries {
            activeCommitVersionByKey[key] = pending.version
            await pending.work()
        }
    }

    private func isVersionCurrent(_ version: UInt64, forKey key: String) -> Bool {
        latestVersionByKey[key] == version
    }

    private func commitPending(forKey key: String, expectedVersion: UInt64) async {
        guard latestVersionByKey[key] == expectedVersion else { return }
        pendingTasks[key] = nil
        guard let pending = pendingWork[key], pending.version == expectedVersion else { return }
        pendingWork.removeValue(forKey: key)
        activeCommitVersionByKey[key] = expectedVersion
        await pending.work()
    }

    private nonisolated static func writeAtomically(_ data: Data, to url: URL) {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try? data.write(to: url, options: .atomic)
    }

    /// Loads a `Decodable` value from atomic file storage first, falling back to legacy `UserDefaults` data.
    public nonisolated static func loadInitial<T: Decodable>(
        fileURL: URL?,
        legacyData: Data?
    ) -> T? {
        let decoder = JSONDecoder()
        if let fileURL,
           let diskData = try? Data(contentsOf: fileURL),
           !diskData.isEmpty,
           let decoded = try? decoder.decode(T.self, from: diskData) {
            return decoded
        }
        if let legacyData,
           !legacyData.isEmpty,
           let decoded = try? decoder.decode(T.self, from: legacyData) {
            return decoded
        }
        return nil
    }
}
