import Foundation
import CryptoKit
import MediaTransportCore

/// Deterministic SHA-256 credential fingerprint used for cache/flight keys without storing raw secrets
/// or relying on process-randomized `String.hashValue` (fixes B020).
enum CloudDriveCredentialFingerprint {
    static func make(for tokens: CloudDriveTokens) -> String {
        let cookiePart = tokens.cookieHeaderValue ?? ""
        let payload = "\(tokens.accessToken)|\(cookiePart)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

/// Validates server-returned direct download URLs to ensure only HTTP/HTTPS schemes are fetched (fixes B021).
enum CloudDriveURLValidator {
    static func validateDownloadURL(_ raw: String, provider: String, requireHTTPS: Bool = false) throws -> URL {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              (requireHTTPS ? scheme == "https" : (scheme == "https" || scheme == "http")),
              let host = url.host,
              !host.isEmpty else {
            throw MediaTransportError.protocolViolation(reason: "invalid \(provider) download URL")
        }
        return url
    }
}

/// Centralized redirect header preservation policy shared by `CloudDriveRedirectPreservingDelegate`
/// and `BoundedRangeTaskRunner` (fixes B001, B002).
///
/// Preserves `User-Agent`, `Referer`, `Range`, `Accept`, `Accept-Encoding` across CDN redirects,
/// preserves `Cookie` safely across same-host or trusted cloud CDN parent domains (HTTPS-only),
/// and prevents HTTPS-to-HTTP downgrade leakage of `Authorization` and `Cookie`.
public enum CloudDriveRedirectHeaderPolicy {
    private static let preservedHeaders = [
        "User-Agent",
        "Referer",
        "Range",
        "Accept",
        "Accept-Encoding"
    ]

    /// Trusted parent domains whose CDN redirect hops require forwarding the session `Cookie` over HTTPS.
    private static let trustedCookieRedirectDomains = [
        "quark.cn",
        "uc.cn",
        "myquark.cn",
        "baidu.com",
        "baidupcs.com",
        "123pan.com",
        "123pan.cn",
        "guangya.cloud"
    ]

    public static func apply(original: URLRequest, redirected: URLRequest) -> URLRequest {
        var mutated = redirected
        for header in preservedHeaders {
            if let value = original.value(forHTTPHeaderField: header), !value.isEmpty {
                if mutated.value(forHTTPHeaderField: header) == nil || header == "User-Agent" || header == "Referer" {
                    mutated.setValue(value, forHTTPHeaderField: header)
                }
            }
        }

        let origScheme = original.url?.scheme?.lowercased()
        let newScheme = mutated.url?.scheme?.lowercased()
        let origHost = original.url?.host?.lowercased()
        let newHost = mutated.url?.host?.lowercased()
        let origPort = effectivePort(for: original.url)
        let newPort = effectivePort(for: mutated.url)

        let sameOrigin = (origScheme != nil && origScheme == newScheme)
            && (origHost != nil && origHost == newHost)
            && (origPort == newPort)

        // Forward Authorization ONLY on exact same (scheme, host, port); strip otherwise (fixes Codex credential audit).
        if sameOrigin {
            if let auth = original.value(forHTTPHeaderField: "Authorization"),
               mutated.value(forHTTPHeaderField: "Authorization") == nil {
                mutated.setValue(auth, forHTTPHeaderField: "Authorization")
            }
        } else {
            mutated.setValue(nil, forHTTPHeaderField: "Authorization")
        }

        // Forward Cookie ONLY over HTTPS->HTTPS to exact same origin or trusted cloud CDN parent domains; strip otherwise.
        if origScheme == "https",
           newScheme == "https",
           let origHost,
           let newHost,
           (sameOrigin || shouldPreserveCookie(fromHost: origHost, toHost: newHost)) {
            if let cookie = original.value(forHTTPHeaderField: "Cookie"), !cookie.isEmpty,
               mutated.value(forHTTPHeaderField: "Cookie")?.isEmpty != false {
                mutated.setValue(cookie, forHTTPHeaderField: "Cookie")
            }
        } else {
            mutated.setValue(nil, forHTTPHeaderField: "Cookie")
        }

        return mutated
    }

    private static func effectivePort(for url: URL?) -> Int? {
        guard let url else { return nil }
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    public static func shouldPreserveCookie(fromHost: String, toHost: String) -> Bool {
        let a = fromHost.lowercased()
        let b = toHost.lowercased()
        if a == b { return true }
        for domain in trustedCookieRedirectDomains {
            let suffix = "." + domain
            let aMatches = a == domain || a.hasSuffix(suffix)
            let bMatches = b == domain || b.hasSuffix(suffix)
            if aMatches && bMatches {
                return true
            }
        }
        // Quark Pan API (`drive-pc.quark.cn`) frequently 302-redirects to Alibaba/UC CDN (`*.uc.cn`, `*.quark.cn`).
        let isQuarkOrigin = a == "quark.cn" || a.hasSuffix(".quark.cn") || a == "uc.cn" || a.hasSuffix(".uc.cn")
        let isQuarkCDN = b == "quark.cn" || b.hasSuffix(".quark.cn") || b == "uc.cn" || b.hasSuffix(".uc.cn")
        if isQuarkOrigin && isQuarkCDN {
            return true
        }
        // Baidu Pan (`pan.baidu.com`, `d.pcs.baidu.com`) 302-redirects to PCS CDN (`*.baidupcs.com`).
        let isBaiduOrigin = a == "baidu.com" || a.hasSuffix(".baidu.com") || a == "baidupcs.com" || a.hasSuffix(".baidupcs.com")
        let isBaiduCDN = b == "baidu.com" || b.hasSuffix(".baidu.com") || b == "baidupcs.com" || b.hasSuffix(".baidupcs.com")
        if isBaiduOrigin && isBaiduCDN {
            return true
        }
        return false
    }
}

/// Shared HTTP/2 connection-pooled `URLSession` instances tuned for cloud API metadata and range streaming.
public final class CloudDriveHTTPPool: Sendable {
    public static let shared = CloudDriveHTTPPool()

    /// Connection-pooled HTTP/2 session for JSON metadata / OAuth / listing requests.
    public let apiSession: URLSession

    /// Connection-pooled HTTP/2 session for high-throughput Range media streaming & downloads.
    /// Preserves custom `User-Agent`, `Referer`, `Range`, and trusted `Cookie` headers across CDN 301/302/307/308 redirects.
    public let streamingSession: URLSession

    private let redirectDelegate: CloudDriveRedirectPreservingDelegate

    public init(maxConnectionsPerHost: Int = 12) {
        let redirectDelegate = CloudDriveRedirectPreservingDelegate()
        self.redirectDelegate = redirectDelegate

        let apiConfig = URLSessionConfiguration.ephemeral
        apiConfig.httpMaximumConnectionsPerHost = max(4, maxConnectionsPerHost)
        apiConfig.httpShouldUsePipelining = true
        apiConfig.timeoutIntervalForRequest = 15
        apiConfig.timeoutIntervalForResource = 45
        apiConfig.waitsForConnectivity = false
        apiConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        apiConfig.urlCache = nil
        apiConfig.httpCookieStorage = nil
        apiConfig.httpShouldSetCookies = false
        self.apiSession = URLSession(configuration: apiConfig, delegate: redirectDelegate, delegateQueue: nil)

        let streamConfig = URLSessionConfiguration.ephemeral
        streamConfig.httpMaximumConnectionsPerHost = max(6, maxConnectionsPerHost)
        streamConfig.httpShouldUsePipelining = true
        streamConfig.timeoutIntervalForRequest = 20
        streamConfig.timeoutIntervalForResource = 300
        streamConfig.waitsForConnectivity = false
        streamConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        streamConfig.urlCache = nil
        streamConfig.httpCookieStorage = nil
        streamConfig.httpShouldSetCookies = false
        self.streamingSession = URLSession(configuration: streamConfig, delegate: redirectDelegate, delegateQueue: nil)
    }

    deinit {
        // Release strong URLSession -> delegate retain cycles on non-singleton pool instances (fixes B006).
        apiSession.finishTasksAndInvalidate()
        streamingSession.finishTasksAndInvalidate()
    }
}

/// Preserves critical cloud CDN headers (`User-Agent`, `Referer`, `Range`, trusted `Cookie`) across HTTP redirects
/// (essential for Quark Pan & Baidu Pan CDN 302 redirects where Foundation drops custom headers).
public final class CloudDriveRedirectPreservingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public override init() {
        super.init()
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let original = task.originalRequest else {
            completionHandler(request)
            return
        }
        completionHandler(CloudDriveRedirectHeaderPolicy.apply(original: original, redirected: request))
    }
}

/// Unified retry & exponential backoff policy for all cloud drive providers.
public struct CloudDriveRetryPolicy: Hashable, Sendable {
    public let maxAttempts: Int
    public let baseDelaySeconds: TimeInterval
    public let maxDelaySeconds: TimeInterval
    public let jitterFraction: Double

    public static let `default` = CloudDriveRetryPolicy(
        maxAttempts: 3,
        baseDelaySeconds: 0.25,
        maxDelaySeconds: 4.0,
        jitterFraction: 0.2
    )

    public init(
        maxAttempts: Int = 3,
        baseDelaySeconds: TimeInterval = 0.25,
        maxDelaySeconds: TimeInterval = 4.0,
        jitterFraction: Double = 0.2
    ) {
        self.maxAttempts = max(0, maxAttempts)
        self.baseDelaySeconds = max(0.01, baseDelaySeconds)
        self.maxDelaySeconds = max(baseDelaySeconds, maxDelaySeconds)
        self.jitterFraction = min(0.5, max(0.0, jitterFraction))
    }

    public func shouldRetry(_ error: MediaTransportError) -> Bool {
        switch error {
        case .resourceBusy, .timeout:
            return true
        case .transport(let code):
            return code == 408
                || code == 429
                || (500...599).contains(code)
                || code == NSURLErrorNetworkConnectionLost
                || code == NSURLErrorCannotConnectToHost
                || code == NSURLErrorDNSLookupFailed
                || code == NSURLErrorTimedOut
                || code == NSURLErrorNotConnectedToInternet
        default:
            return false
        }
    }

    public func delayNanoseconds(forAttempt attempt: Int, retryAfterHeader: String? = nil) -> UInt64 {
        if let retryAfterHeader, let seconds = Self.parseRetryAfterSeconds(retryAfterHeader), seconds > 0 {
            let clamped = min(maxDelaySeconds * 2, seconds)
            return UInt64(clamped * 1_000_000_000)
        }
        let exponential = baseDelaySeconds * pow(2.0, Double(max(0, attempt - 1)))
        let capped = min(maxDelaySeconds, exponential)
        let jitter = jitterFraction > 0 ? Double.random(in: -jitterFraction...jitterFraction) * capped : 0
        let finalSeconds = max(0.01, capped + jitter)
        return UInt64(finalSeconds * 1_000_000_000)
    }

    /// Parses both delta-seconds and RFC 7231 IMF-fixdate `Retry-After` header values (fixes B003).
    static func parseRetryAfterSeconds(_ header: String, now: Date = Date()) -> TimeInterval? {
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let numeric = Double(trimmed), numeric.isFinite {
            return max(0, numeric)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: trimmed) {
            return max(0, date.timeIntervalSince(now))
        }
        return nil
    }
}

/// Unified HTTP execution, error mapping, and retry helper shared by all 7 cloud storage clients.
public enum CloudDriveHTTPExecutor {
    public static func mapTransportError(_ error: Error) -> MediaTransportError {
        if let transportError = error as? MediaTransportError {
            return transportError
        }
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .cancelled:
                return .cancelled
            case .timedOut:
                return .timeout
            case .userAuthenticationRequired, .userCancelledAuthentication:
                return .authentication(reason: "HTTP authentication required")
            default:
                return .transport(code: urlError.errorCode)
            }
        }
        return .transport(code: (error as NSError).code)
    }

    public static func performData(
        request: URLRequest,
        session: URLSession,
        providerName: String,
        retryPolicy: CloudDriveRetryPolicy = .default
    ) async throws -> (Data, HTTPURLResponse) {
        let canRetryRequest = Set(["GET", "HEAD", "PUT", "DELETE", "OPTIONS"])
            .contains((request.httpMethod ?? "GET").uppercased())
        var attempt = 0
        while true {
            do {
                try Task.checkCancellation()
                let (data, response): (Data, URLResponse)
                do {
                    (data, response) = try await session.data(for: request)
                } catch {
                    throw mapTransportError(error)
                }

                guard let http = response as? HTTPURLResponse else {
                    throw MediaTransportError.protocolViolation(reason: "non-HTTP \(providerName) response")
                }

                switch http.statusCode {
                case 200...299:
                    try Task.checkCancellation()
                    return (data, http)
                case 401:
                    throw MediaTransportError.authentication(reason: "\(providerName) token expired")
                case 403:
                    throw MediaTransportError.authentication(reason: "\(providerName) access forbidden")
                case 404:
                    throw MediaTransportError.transport(code: 404)
                case 408:
                    if canRetryRequest && attempt < retryPolicy.maxAttempts {
                        attempt += 1
                        try await sleepRespectingCancellation(retryPolicy.delayNanoseconds(forAttempt: attempt))
                        continue
                    }
                    throw MediaTransportError.timeout
                case 429:
                    let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
                    if canRetryRequest && attempt < retryPolicy.maxAttempts {
                        attempt += 1
                        try await sleepRespectingCancellation(retryPolicy.delayNanoseconds(forAttempt: attempt, retryAfterHeader: retryAfter))
                        continue
                    }
                    throw MediaTransportError.resourceBusy
                case 500...599:
                    if canRetryRequest && attempt < retryPolicy.maxAttempts {
                        attempt += 1
                        try await sleepRespectingCancellation(retryPolicy.delayNanoseconds(forAttempt: attempt))
                        continue
                    }
                    throw MediaTransportError.transport(code: http.statusCode)
                default:
                    throw MediaTransportError.transport(code: http.statusCode)
                }
            } catch let error as MediaTransportError {
                // Retry transient network errors matching CloudDriveRetryPolicy for idempotent methods (fixes B003, B004).
                let isNetworkRetryable: Bool
                switch error {
                case .timeout:
                    isNetworkRetryable = true
                case .transport(let code):
                    isNetworkRetryable = code == NSURLErrorNetworkConnectionLost
                        || code == NSURLErrorNotConnectedToInternet
                        || code == NSURLErrorTimedOut
                        || code == NSURLErrorCannotConnectToHost
                        || code == NSURLErrorDNSLookupFailed
                default:
                    isNetworkRetryable = false
                }
                guard isNetworkRetryable, canRetryRequest, attempt < retryPolicy.maxAttempts else {
                    throw error
                }
                attempt += 1
                try await sleepRespectingCancellation(retryPolicy.delayNanoseconds(forAttempt: attempt))
            } catch {
                throw mapTransportError(error)
            }
        }
    }

    public static func performJSON(
        request: URLRequest,
        session: URLSession,
        providerName: String,
        retryPolicy: CloudDriveRetryPolicy = .default
    ) async throws -> ([String: Any], HTTPURLResponse) {
        let (data, http) = try await performData(
            request: request,
            session: session,
            providerName: providerName,
            retryPolicy: retryPolicy
        )
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw MediaTransportError.protocolViolation(reason: "invalid JSON from \(providerName)")
        }
        return (json, http)
    }

    public static func sleepRespectingCancellation(_ nanoseconds: UInt64) async throws {
        do {
            try await Task.sleep(nanoseconds: nanoseconds)
        } catch is CancellationError {
            throw MediaTransportError.cancelled
        }
    }
}

/// Single-flight request coalescer that deduplicates concurrent identical async calls.
/// Cancelling one waiter does not cancel other waiters sharing the same in-flight request;
/// the underlying task is cancelled only when every waiter cancels.
/// Flights are removed deterministically upon completion so subsequent callers never join stale tasks (fixes B005).
public actor CloudDriveRequestCoalescer<Key: Hashable & Sendable, Value: Sendable> {
    private struct Flight {
        let id: UUID
        let task: Task<Value, Error>
        var waiterCount: Int
    }

    private var flights: [Key: Flight] = [:]

    public init() {}

    public func run(
        key: Key,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        let flightID: UUID
        let task: Task<Value, Error>
        if var existing = flights[key] {
            existing.waiterCount += 1
            flights[key] = existing
            flightID = existing.id
            task = existing.task
        } else {
            let newID = UUID()
            let newTask = Task<Value, Error> {
                defer {
                    Task { await self.completeFlight(for: key, id: newID) }
                }
                return try await operation()
            }
            flights[key] = Flight(id: newID, task: newTask, waiterCount: 1)
            flightID = newID
            task = newTask
        }

        let releaseGate = CoalescerReleaseGate()
        do {
            let value = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                if releaseGate.tryMarkReleased() {
                    Task { await self.releaseWaiter(for: key, id: flightID, cancelled: true) }
                }
            }
            if releaseGate.tryMarkReleased() {
                releaseWaiter(for: key, id: flightID, cancelled: false)
            }
            if Task.isCancelled {
                throw MediaTransportError.cancelled
            }
            return value
        } catch {
            if releaseGate.tryMarkReleased() {
                releaseWaiter(for: key, id: flightID, cancelled: error is CancellationError)
            }
            if error is CancellationError {
                throw MediaTransportError.cancelled
            }
            throw error
        }
    }

    private func completeFlight(for key: Key, id: UUID) {
        if flights[key]?.id == id {
            flights.removeValue(forKey: key)
        }
    }

    private func releaseWaiter(for key: Key, id: UUID, cancelled: Bool) {
        guard var flight = flights[key], flight.id == id else { return }
        flight.waiterCount -= 1
        if flight.waiterCount <= 0 {
            flights.removeValue(forKey: key)
            if cancelled {
                flight.task.cancel()
            }
        } else {
            flights[key] = flight
        }
    }
}

private final class CoalescerReleaseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false

    func tryMarkReleased() -> Bool {
        lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
    }
}

/// Recursive directory size & item count summary across any cloud storage provider (P02).
public struct CloudDriveDirectoryStats: Hashable, Sendable {
    public let relativePath: String
    public let fileCount: Int
    public let directoryCount: Int
    public let totalBytes: Int64
    public let maxDepthReached: Int
    public let truncatedByDepthLimit: Bool
    public let extensionBreakdown: [String: Int]

    public init(
        relativePath: String,
        fileCount: Int,
        directoryCount: Int,
        totalBytes: Int64,
        maxDepthReached: Int,
        truncatedByDepthLimit: Bool,
        extensionBreakdown: [String: Int]
    ) {
        self.relativePath = relativePath
        self.fileCount = fileCount
        self.directoryCount = directoryCount
        self.totalBytes = totalBytes
        self.maxDepthReached = maxDepthReached
        self.truncatedByDepthLimit = truncatedByDepthLimit
        self.extensionBreakdown = extensionBreakdown
    }
}

/// Bounded-concurrency recursive directory counter for all 7 cloud storage providers.
public enum CloudDriveDirectoryCounter {
    public static func count(
        client: any CloudDriveBackendClient,
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens,
        maxDepth: Int = 8,
        maxConcurrency: Int = 4
    ) async throws -> CloudDriveDirectoryStats {
        let startPath = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let boundedDepth = max(0, maxDepth)
        let concurrency = max(1, min(12, maxConcurrency))

        var fileCount = 0
        var directoryCount = 0
        var totalBytes: Int64 = 0
        var maxDepthReached = 0
        var truncated = false
        var extCounts: [String: Int] = [:]

        var currentLevel: [(path: String, depth: Int)] = [(startPath, 0)]
        var visited: Set<String> = [startPath]

        while !currentLevel.isEmpty {
            try Task.checkCancellation()
            var nextLevel: [(path: String, depth: Int)] = []

            var index = 0
            while index < currentLevel.count {
                let batchEnd = min(currentLevel.count, index + concurrency)
                let batch = Array(currentLevel[index..<batchEnd])
                index = batchEnd

                let batchResults = try await withThrowingTaskGroup(
                    of: (depth: Int, entries: [RemoteFileEntry]).self
                ) { group in
                    for item in batch {
                        group.addTask {
                            try Task.checkCancellation()
                            let entries = try await client.list(
                                relativePath: item.path,
                                rootPath: rootPath,
                                tokens: tokens
                            )
                            return (item.depth, entries)
                        }
                    }
                    var collected: [(depth: Int, entries: [RemoteFileEntry])] = []
                    for try await result in group {
                        collected.append(result)
                    }
                    return collected
                }

                for (depth, entries) in batchResults {
                    if depth > maxDepthReached {
                        maxDepthReached = depth
                    }
                    for entry in entries {
                        if entry.kind == .directory {
                            directoryCount += 1
                            if depth < boundedDepth {
                                if visited.insert(entry.relativePath).inserted {
                                    nextLevel.append((entry.relativePath, depth + 1))
                                }
                            } else {
                                truncated = true
                            }
                        } else {
                            fileCount += 1
                            totalBytes += entry.size ?? 0
                            let ext = URL(fileURLWithPath: entry.name).pathExtension.lowercased()
                            if !ext.isEmpty {
                                extCounts[ext, default: 0] += 1
                            }
                        }
                    }
                }
            }
            currentLevel = nextLevel
        }

        return CloudDriveDirectoryStats(
            relativePath: startPath,
            fileCount: fileCount,
            directoryCount: directoryCount,
            totalBytes: totalBytes,
            maxDepthReached: maxDepthReached,
            truncatedByDepthLimit: truncated,
            extensionBreakdown: extCounts
        )
    }
}
