import Foundation

struct CachedMetadataRecord: Codable, Sendable {
    enum Status: String, Codable, Sendable {
        case hit
        case negative
        case transientFailure
    }

    let schemaVersion: Int
    let posterURLString: String?
    let backdropURLString: String?
    let overview: String?
    let releaseDate: String?
    let isSeries: Bool
    let status: Status
    let expiresAt: TimeInterval

    func toMetadata() -> HomeMediaMetadata? {
        guard status == .hit else { return nil }
        let posterURL = posterURLString.flatMap(URL.init(string:))
        let backdropURL = backdropURLString.flatMap(URL.init(string:))
        guard posterURL != nil || backdropURL != nil else { return nil }
        return HomeMediaMetadata(
            posterURL: posterURL,
            backdropURL: backdropURL,
            overview: overview,
            releaseDate: releaseDate,
            isSeries: isSeries
        )
    }
}

actor MediaPosterMetadataDiskCache {
    static let shared = MediaPosterMetadataDiskCache()
    static let schemaVersion = 1

    private struct DiskFile: Codable {
        let schemaVersion: Int
        let entries: [String: CachedMetadataRecord]
        let lruKeys: [String]
    }

    private let directoryURL: URL
    private let fileURL: URL
    private let maxEntries: Int
    private let maxBytes: Int

    private var entries: [String: CachedMetadataRecord] = [:]
    private var lruKeys: [String] = []
    private var isLoaded = false
    private var isDirty = false
    private var pendingWrite: Task<Void, Never>?

    init(
        directoryURL: URL? = nil,
        maxEntries: Int = 512,
        maxBytes: Int = 2 * 1024 * 1024
    ) {
        let baseDirectory: URL
        if let directoryURL {
            baseDirectory = directoryURL
        } else {
            let cachesURL = FileManager.default.urls(
                for: .cachesDirectory,
                in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
            baseDirectory = cachesURL
                .appendingPathComponent("PlozzMediaPosterMetadata", isDirectory: true)
        }

        self.directoryURL = baseDirectory
        self.fileURL = baseDirectory.appendingPathComponent("v1_cache.json")
        self.maxEntries = max(1, maxEntries)
        self.maxBytes = max(1, maxBytes)
    }

    func loadIfNeeded() {
        guard !isLoaded else { return }
        isLoaded = true

        do {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                return
            }
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
               let fileSize = values.fileSize,
               fileSize > maxBytes {
                try? FileManager.default.removeItem(at: fileURL)
                return
            }

            let data = try Data(contentsOf: fileURL)
            guard data.count <= maxBytes else {
                try? FileManager.default.removeItem(at: fileURL)
                return
            }
            let diskFile = try JSONDecoder().decode(DiskFile.self, from: data)
            guard diskFile.schemaVersion == Self.schemaVersion else {
                try? FileManager.default.removeItem(at: fileURL)
                return
            }

            var loadedEntries: [String: CachedMetadataRecord] = [:]
            for (key, record) in diskFile.entries where record.schemaVersion == Self.schemaVersion {
                loadedEntries[key] = record
            }

            var loadedLRU = diskFile.lruKeys.filter { loadedEntries[$0] != nil }
            let knownKeys = Set(loadedLRU)
            loadedLRU.append(contentsOf: loadedEntries.keys.filter { !knownKeys.contains($0) }.sorted())

            entries = loadedEntries
            lruKeys = loadedLRU
            trimToEntryLimit()
        } catch {
            entries.removeAll()
            lruKeys.removeAll()
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    func entry(for key: String, now: Date = Date()) -> CachedMetadataRecord? {
        loadIfNeeded()

        guard let record = entries[key] else {
            return nil
        }

        guard record.expiresAt > now.timeIntervalSince1970 else {
            entries.removeValue(forKey: key)
            removeFromLRU(key)
            markDirtyAndScheduleWrite()
            return nil
        }

        moveToMostRecent(key)
        return record
    }

    func store(
        _ record: CachedMetadataRecord,
        for key: String,
        now: Date = Date()
    ) {
        loadIfNeeded()

        guard record.expiresAt > now.timeIntervalSince1970 else {
            entries.removeValue(forKey: key)
            removeFromLRU(key)
            markDirtyAndScheduleWrite()
            return
        }

        entries[key] = record
        moveToMostRecent(key)
        trimToEntryLimit()
        markDirtyAndScheduleWrite()
    }

    func flushNow() async {
        loadIfNeeded()
        pendingWrite?.cancel()
        pendingWrite = nil
        guard isDirty else { return }
        writeAtomically()
    }

    func removeAll() {
        pendingWrite?.cancel()
        pendingWrite = nil
        entries.removeAll()
        lruKeys.removeAll()
        isLoaded = true
        isDirty = false
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func markDirtyAndScheduleWrite() {
        isDirty = true
        pendingWrite?.cancel()
        pendingWrite = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(800))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.flushNow()
        }
    }

    private func writeAtomically() {
        guard isDirty else { return }

        do {
            try FileManager.default.createDirectory(
                at: directoryURL,
                withIntermediateDirectories: true
            )

            while true {
                let diskFile = DiskFile(
                    schemaVersion: Self.schemaVersion,
                    entries: entries,
                    lruKeys: lruKeys
                )
                let data = try JSONEncoder().encode(diskFile)

                if data.count <= maxBytes {
                    try data.write(to: fileURL, options: .atomic)
                    isDirty = false
                    return
                }
                if entries.isEmpty {
                    try? FileManager.default.removeItem(at: fileURL)
                    isDirty = false
                    return
                }

                let removalCount = max(1, Int(ceil(Double(lruKeys.count) * 0.25)))
                for _ in 0..<removalCount {
                    guard !lruKeys.isEmpty else { break }
                    let oldestKey = lruKeys.removeFirst()
                    entries.removeValue(forKey: oldestKey)
                }
            }
        } catch {
            isDirty = true
        }
    }

    private func trimToEntryLimit() {
        while lruKeys.count > maxEntries {
            let oldestKey = lruKeys.removeFirst()
            entries.removeValue(forKey: oldestKey)
            isDirty = true
        }
    }

    private func moveToMostRecent(_ key: String) {
        removeFromLRU(key)
        lruKeys.append(key)
    }

    private func removeFromLRU(_ key: String) {
        lruKeys.removeAll { $0 == key }
    }
}
