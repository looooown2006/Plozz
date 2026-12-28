import Foundation

struct HomeShowcaseSnapshotRecord: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let fileName: String
    let relativePath: String
    let sourceLabel: String
    let badgeText: String
    let metaLine: String
    let overview: String?
    let categoryRawValue: String
    let byteSize: Int64
    var posterURLString: String?
    var backdropURLString: String?
    let releaseDate: String?
    let richOverview: String?
    let originKind: String
    let originAccountID: String
    let originFileID: String?
    let originStablePath: String?

    static func isSafePersistableArtworkURL(_ urlString: String?) -> Bool {
        guard let urlString,
              !urlString.isEmpty,
              !urlString.unicodeScalars.contains(where: {
                  CharacterSet.whitespacesAndNewlines.contains($0)
                      || CharacterSet.controlCharacters.contains($0)
              }),
              !urlString.contains("\\"),
              let components = URLComponents(string: urlString),
              components.scheme?.lowercased() == "https",
              let host = components.host,
              !host.isEmpty,
              components.user == nil,
              components.password == nil,
              components.fragment == nil,
              components.url != nil
        else {
            return false
        }

        return !SnapshotCredentialFilter.containsSensitiveQuery(
            components.percentEncodedQuery ?? ""
        )
    }

    fileprivate var hasSafeMetadata: Bool {
        guard originKind == "fnos" || originKind == "local" || originKind == "cloud" else {
            return false
        }
        let fields: [String?] = [
            id, title, fileName, relativePath, sourceLabel, badgeText, metaLine,
            overview, categoryRawValue, releaseDate, richOverview, originKind,
            originAccountID, originFileID, originStablePath
        ]
        return !fields.compactMap { $0 }.contains {
            SnapshotCredentialFilter.containsCredentialMaterial($0)
        }
    }
}

struct HomeShowcaseSnapshotPayload: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let sourceSignature: String
    let savedAt: TimeInterval
    let items: [HomeShowcaseSnapshotRecord]
}

actor HomeShowcaseSnapshotStore {
    static let shared = HomeShowcaseSnapshotStore()
    static let schemaVersion = 1

    private let directoryURL: URL
    private let snapshotURL: URL
    private let maxItems: Int
    private let maxBytes: Int

    init(directoryURL: URL? = nil, maxItems: Int = 36, maxBytes: Int = 512 * 1024) {
        let fileManager = FileManager.default
        let cachesURL = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let directory = directoryURL
            ?? cachesURL.appendingPathComponent("PlozzHomeShowcase", isDirectory: true)

        self.directoryURL = directory
        self.snapshotURL = directory.appendingPathComponent("v1_snapshot.json")
        self.maxItems = max(0, maxItems)
        self.maxBytes = max(0, maxBytes)
    }

    static func sourceSignature(
        cloudIDs: [String],
        localIDs: [String],
        fnOSIDs: [String]
    ) -> String {
        var hash: UInt64 = 0xcbf29ce484222325

        func appendByte(_ byte: UInt8) {
            hash = (hash ^ UInt64(byte)) &* 0x100000001b3
        }

        func appendCount(_ count: Int) {
            var value = UInt64(count)
            for _ in 0..<8 {
                appendByte(UInt8(truncatingIfNeeded: value))
                value >>= 8
            }
        }

        for group in [cloudIDs, localIDs, fnOSIDs] {
            let sorted = group.map { Array($0.utf8) }.sorted {
                $0.lexicographicallyPrecedes($1)
            }
            appendCount(sorted.count)
            for id in sorted {
                appendCount(id.count)
                for byte in id {
                    appendByte(byte)
                }
            }
        }

        return "v1-\(String(hash, radix: 16))"
    }

    func load(
        expectedSignature: String,
        maxAge: TimeInterval = 7 * 24 * 3600,
        now: Date = Date()
    ) -> [HomeShowcaseSnapshotRecord]? {
        guard maxBytes > 0,
              maxAge >= 0,
              let values = try? snapshotURL.resourceValues(forKeys: [.fileSizeKey]),
              let fileSize = values.fileSize,
              fileSize > 0,
              fileSize <= maxBytes,
              let data = try? Data(contentsOf: snapshotURL),
              data.count <= maxBytes,
              let payload = try? JSONDecoder().decode(
                  HomeShowcaseSnapshotPayload.self,
                  from: data
              ),
              payload.schemaVersion == Self.schemaVersion,
              payload.sourceSignature == expectedSignature,
              !SnapshotCredentialFilter.containsCredentialMaterial(payload.sourceSignature),
              payload.items.count <= maxItems
        else {
            return nil
        }

        let age = now.timeIntervalSince1970 - payload.savedAt
        guard age.isFinite, age >= 0, age <= maxAge,
              payload.items.allSatisfy({ record in
                  record.hasSafeMetadata
                      && (record.posterURLString == nil
                          || HomeShowcaseSnapshotRecord.isSafePersistableArtworkURL(
                              record.posterURLString
                          ))
                      && (record.backdropURLString == nil
                          || HomeShowcaseSnapshotRecord.isSafePersistableArtworkURL(
                              record.backdropURLString
                          ))
              })
        else {
            return nil
        }

        return payload.items
    }

    func save(
        records: [HomeShowcaseSnapshotRecord],
        sourceSignature: String,
        now: Date = Date()
    ) {
        let savedAt = now.timeIntervalSince1970
        guard maxBytes > 0, savedAt.isFinite,
              !SnapshotCredentialFilter.containsCredentialMaterial(sourceSignature)
        else {
            return
        }

        var items: [HomeShowcaseSnapshotRecord] = []
        items.reserveCapacity(min(maxItems, records.count))

        for var record in records {
            guard items.count < maxItems else { break }
            guard record.hasSafeMetadata else { continue }

            if !HomeShowcaseSnapshotRecord.isSafePersistableArtworkURL(record.posterURLString) {
                record.posterURLString = nil
            }
            if !HomeShowcaseSnapshotRecord.isSafePersistableArtworkURL(record.backdropURLString) {
                record.backdropURLString = nil
            }
            items.append(record)
        }

        let encoder = JSONEncoder()
        while true {
            let payload = HomeShowcaseSnapshotPayload(
                schemaVersion: Self.schemaVersion,
                sourceSignature: sourceSignature,
                savedAt: savedAt,
                items: items
            )
            guard let data = try? encoder.encode(payload) else { return }

            if data.count <= maxBytes {
                do {
                    try FileManager.default.createDirectory(
                        at: directoryURL,
                        withIntermediateDirectories: true
                    )
                    try data.write(to: snapshotURL, options: .atomic)
                } catch {
                    // Best-effort cache write.
                }
                return
            }

            guard !items.isEmpty else { return }
            items.removeLast()
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: snapshotURL)
    }
}

private enum SnapshotCredentialFilter {
    private static let sensitiveKeys: Set<String> = [
        "sig", "sign", "signature", "signed", "token", "auth", "expires", "expiry",
        "xosssignature", "dlink", "st", "authorization", "proxyauthorization",
        "cookie", "setcookie", "apikey", "accesskey", "accesskeyid",
        "awsaccesskeyid", "credential", "credentials", "password", "sessionid",
        "policy", "keypairid", "bearer", "secret", "hdnea", "hdnts"
    ]

    private static func isSensitiveKey(_ key: Substring) -> Bool {
        let normalized = String(decoding: key.lowercased().utf8.filter {
            (97...122).contains($0) || (48...57).contains($0)
        }, as: UTF8.self)

        return sensitiveKeys.contains(normalized)
            || normalized.contains("token")
            || normalized.contains("signature")
            || normalized.hasPrefix("oauth")
            || normalized.hasPrefix("xamz")
            || normalized.hasPrefix("xgoog")
            || normalized.hasPrefix("xoss")
            || normalized.hasPrefix("xms")
    }

    static func containsSensitiveQuery(_ query: String) -> Bool {
        var current = query
        for _ in 0..<8 {
            for part in current.split(whereSeparator: {
                $0 == "&" || $0 == ";" || $0 == "?" || $0 == "#"
            }) {
                let key = part.prefix { $0 != "=" }
                if isSensitiveKey(key) { return true }
            }
            let decoded = percentDecode(current)
            if decoded == current { return false }
            current = decoded
        }
        return true
    }

    static func containsCredentialMaterial(_ value: String) -> Bool {
        let pattern = #"(?i)(?:\b(?:cookie|set-cookie|(?:proxy-)?authorization|(?:access|refresh|id)[_-]?token|token|api[_-]?key|password)\s*[:=]|\bbearer\s+\S+|https?://[^/\s?#]*@|\beyJ[a-z0-9_-]+\.[a-z0-9_-]+\.[a-z0-9_-]+\b)"#
        var current = value
        for _ in 0..<8 {
            if current.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
            if let queryStart = current.firstIndex(where: { $0 == "?" || $0 == "#" }),
               containsSensitiveQuery(String(current[current.index(after: queryStart)...])) {
                return true
            }
            let decoded = percentDecode(current)
            if decoded == current { return false }
            current = decoded
        }
        return true
    }

    private static func percentDecode(_ value: String) -> String {
        guard value.utf8.contains(37) else { return value }
        let source = Array(value.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(source.count)

        func hex(_ byte: UInt8) -> UInt8? {
            switch byte {
            case 48...57: return byte - 48
            case 65...70: return byte - 55
            case 97...102: return byte - 87
            default: return nil
            }
        }

        var index = 0
        while index < source.count {
            if source[index] == 37, source.count - index >= 3,
               let high = hex(source[index + 1]),
               let low = hex(source[index + 2]) {
                output.append((high << 4) | low)
                index += 3
            } else {
                output.append(source[index])
                index += 1
            }
        }
        return String(decoding: output, as: UTF8.self)
    }
}
