import Foundation

public struct PlozzDebugLogEntry: Codable, Hashable, Identifiable, Sendable {
    public var id: Int { seq }
    public let seq: Int
    public let timestamp: Date
    public let category: String
    public let level: String
    public let message: String
    public let meta: [String: String]

    public init(
        seq: Int,
        timestamp: Date,
        category: String,
        level: String,
        message: String,
        meta: [String: String] = [:]
    ) {
        self.seq = seq
        self.timestamp = timestamp
        self.category = category
        self.level = level
        self.message = message
        self.meta = meta
    }
}

public actor PlozzDebugLogStore {
    public static let shared = PlozzDebugLogStore()
    private var buffer: [PlozzDebugLogEntry] = []
    private var nextSequence = 1
    public private(set) var pushTargetURL: URL?

    public init() {}

    public func setPushTargetURL(_ url: URL?) {
        pushTargetURL = url
    }

    public func currentPushTargetURL() -> URL? {
        pushTargetURL
    }

    public func record(
        category: String,
        level: String = "info",
        message: String,
        meta: [String: String] = [:]
    ) {
        let entry = PlozzDebugLogEntry(
            seq: nextSequence,
            timestamp: Date(),
            category: category,
            level: level,
            message: Self.redact(message),
            meta: Self.redactMeta(meta)
        )
        nextSequence += 1
        buffer.append(entry)
        if buffer.count > 1000 {
            buffer.removeFirst(buffer.count - 1000)
        }
        guard let target = pushTargetURL else { return }
        let body = Self.makeEncoder().encodeOrNil(entry)
        Task {
            var request = URLRequest(url: target)
            request.httpMethod = "POST"
            request.timeoutInterval = 5
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
            _ = try? await URLSession.shared.data(for: request)
        }
    }

    public func entries(since: Int = 0, beforeSeq: Int? = nil, category: String? = nil, limit: Int = 200) -> [PlozzDebugLogEntry] {
        let clampedLimit = max(0, min(limit, 500))
        return Array(
            buffer
                .filter { entry in
                    guard entry.seq > since else { return false }
                    if let beforeSeq, entry.seq >= beforeSeq { return false }
                    if let category, entry.category != category { return false }
                    return true
                }
                .suffix(clampedLimit)
        )
    }

    public func sequenceBounds() -> (earliest: Int, latest: Int, total: Int) {
        (buffer.first?.seq ?? 0, buffer.last?.seq ?? 0, buffer.count)
    }

    public func clear() {
        buffer.removeAll()
    }

    public func exportText(limit: Int = 500) -> String {
        let formatter = ISO8601DateFormatter()
        return buffer.suffix(max(0, limit)).map { entry in
            let ts = formatter.string(from: entry.timestamp)
            if entry.meta.isEmpty {
                return "[\(entry.seq)] \(ts) [\(entry.category)/\(entry.level)] \(entry.message)"
            }
            let metaText = entry.meta
                .sorted(by: { $0.key < $1.key })
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: " ")
            return "[\(entry.seq)] \(ts) [\(entry.category)/\(entry.level)] \(entry.message) | \(metaText)"
        }.joined(separator: "\n")
    }

    public func exportJSONData(since: Int = 0, category: String? = nil, limit: Int = 500) -> Data {
        Self.makeEncoder().encodeOrNil(entries(since: since, category: category, limit: limit)) ?? Data("[]".utf8)
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static let redactionRules: [(pattern: String, template: String)] = [
        (#"(?i)(BDUSS|STOKEN|__pus|__puus|ctoken|bdstoken|bdclnd|access_token|refresh_token|randsk|passcode|pwd|share_pwd)(\s*[=:]\s*)([\"']?)([^;\s&,\"'}]+)"#, "$1$2$3[REDACTED]"),
        (#"(?i)(Bearer)\s+[A-Za-z0-9._~+/-]+=*"#, "$1 [REDACTED]"),
        (#"(?i)(Authorization\"?\s*:\s*\"?)([^\",}\s]+)"#, "$1[REDACTED]"),
        (#"(?i)(Cookie):\s*[^\r\n]+"#, "$1: [REDACTED]")
    ]

    private static func redact(_ value: String) -> String {
        var result = value
        for rule in redactionRules {
            guard let regex = try? NSRegularExpression(pattern: rule.pattern) else { continue }
            result = regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: rule.template
            )
        }
        return result
    }

    private static func redactMeta(_ meta: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in meta {
            let normalizedKey = key.lowercased().filter { $0.isLetter || $0.isNumber }
            let sensitive = ["cookie", "authorization", "bduss", "stoken", "pus", "puus", "bdstoken", "bdclnd", "accesstoken", "refreshtoken", "randsk", "passcode", "sharepwd", "password", "token"]
                .contains { normalizedKey.contains($0) }
            result[key] = sensitive ? "[REDACTED]" : redact(value)
        }
        return result
    }
}

private extension JSONEncoder {
    func encodeOrNil<T: Encodable>(_ value: T) -> Data? {
        try? encode(value)
    }
}

public func plozzDebugLog(_ category: String, _ message: String, meta: [String: String] = [:]) {
    Task { await PlozzDebugLogStore.shared.record(category: category, message: message, meta: meta) }
}

public func plozzDebugLog(_ category: String, level: String, _ message: String, meta: [String: String] = [:]) {
    Task { await PlozzDebugLogStore.shared.record(category: category, level: level, message: message, meta: meta) }
}

public extension Notification.Name {
    static let plozzCloudAccountsDidChange = Notification.Name("PlozzCloudAccountsDidChange")
    static let plozzRequestAddNativeSource = Notification.Name("PlozzRequestAddNativeSource")
}
