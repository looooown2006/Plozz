import Foundation

/// Background actor responsible for off-MainActor JSON encoding and atomic file writes
/// with per-key debouncing so high-frequency playback/settings updates never stall the UI.
public actor PersonalMediaPersistenceActor {
    public static let shared = PersonalMediaPersistenceActor()

    private var pendingTasks: [String: Task<Void, Never>] = [:]
    private var pendingWork: [String: @Sendable () async -> Void] = [:]

    public init() {}

    /// Default application support directory for atomic JSON persistence.
    public nonisolated static func defaultStorageDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("PlozzPersonalMedia", isDirectory: true)
    }

    /// Schedules a debounced off-MainActor JSON encode and optional atomic disk write.
    /// Any previous pending write for the same `key` is coalesced.
    public func scheduleSave<T: Encodable & Sendable>(
        _ value: T,
        key: String,
        fileURL: URL? = nil,
        debounceNanoseconds: UInt64 = 150_000_000,
        onEncoded: (@Sendable (Data) async -> Void)? = nil
    ) {
        pendingTasks[key]?.cancel()

        let work: @Sendable () async -> Void = {
            let encoder = JSONEncoder()
            guard let data = try? encoder.encode(value) else { return }
            if let fileURL {
                Self.writeAtomically(data, to: fileURL)
            }
            if let onEncoded {
                await onEncoded(data)
            }
        }

        pendingWork[key] = work

        if debounceNanoseconds == 0 {
            pendingTasks[key] = Task {
                await self.commitPending(forKey: key)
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
            await self.commitPending(forKey: key)
        }
    }

    /// Immediately executes and awaits a pending debounced save for `key`.
    public func flush(key: String) async {
        pendingTasks[key]?.cancel()
        pendingTasks[key] = nil
        if let work = pendingWork.removeValue(forKey: key) {
            await work()
        }
    }

    /// Immediately executes and awaits all pending debounced saves across all keys.
    public func flushAll() async {
        let tasks = pendingTasks.values
        pendingTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
        let works = Array(pendingWork.values)
        pendingWork.removeAll()
        for work in works {
            await work()
        }
    }

    private func commitPending(forKey key: String) async {
        pendingTasks[key] = nil
        if let work = pendingWork.removeValue(forKey: key) {
            await work()
        }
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
           let decoded = try? decoder.decode(T.self, from: diskData) {
            return decoded
        }
        if let legacyData,
           let decoded = try? decoder.decode(T.self, from: legacyData) {
            return decoded
        }
        return nil
    }
}
