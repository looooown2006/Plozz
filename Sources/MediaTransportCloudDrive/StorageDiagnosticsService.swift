import Foundation
import MediaTransportCore

/// Classification of an account's stored OAuth token health (N04).
public enum TokenHealthStatus: String, Codable, Hashable, Sendable {
    case valid
    case expiringSoon
    case expiredRefreshable
    case expiredNoRefresh
    case missing
}

/// Comprehensive diagnostic report for a connected cloud storage account (N04).
public struct AccountDiagnosticReport: Codable, Hashable, Sendable {
    public let accountID: String
    public let provider: CloudDriveProvider
    public let displayName: String
    public let tokenHealth: TokenHealthStatus
    public let tokenExpiresInSeconds: TimeInterval?
    public let apiLatencyMs: Double?
    public let throughputBytesPerSecond: Double?
    public let isReachable: Bool
    /// Composite health score in `0...100`.
    public let overallScore: Int
    public let errorSummary: String?
    public let probedAt: Date

    public init(
        accountID: String,
        provider: CloudDriveProvider,
        displayName: String,
        tokenHealth: TokenHealthStatus,
        tokenExpiresInSeconds: TimeInterval? = nil,
        apiLatencyMs: Double? = nil,
        throughputBytesPerSecond: Double? = nil,
        isReachable: Bool,
        overallScore: Int,
        errorSummary: String? = nil,
        probedAt: Date = Date()
    ) {
        self.accountID = accountID
        self.provider = provider
        self.displayName = displayName
        self.tokenHealth = tokenHealth
        self.tokenExpiresInSeconds = tokenExpiresInSeconds
        self.apiLatencyMs = apiLatencyMs
        self.throughputBytesPerSecond = throughputBytesPerSecond
        self.isReachable = isReachable
        self.overallScore = max(0, min(100, overallScore))
        self.errorSummary = errorSummary
        self.probedAt = probedAt
    }
}

/// Latency, Range-capability, and throughput benchmark result for a CDN endpoint (N04).
public struct CDNEndpointScore: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let url: URL
    public let host: String
    public let ttfbMs: Double?
    public let throughputBytesPerSecond: Double?
    public let httpStatusCode: Int?
    public let supportsRange: Bool
    /// Composite endpoint quality score in `0...100` (higher is better).
    public let score: Int
    public let errorSummary: String?

    public init(
        url: URL,
        ttfbMs: Double? = nil,
        throughputBytesPerSecond: Double? = nil,
        httpStatusCode: Int? = nil,
        supportsRange: Bool = false,
        score: Int,
        errorSummary: String? = nil
    ) {
        self.id = url.absoluteString
        self.url = url
        self.host = url.host ?? url.absoluteString
        self.ttfbMs = ttfbMs
        self.throughputBytesPerSecond = throughputBytesPerSecond
        self.httpStatusCode = httpStatusCode
        self.supportsRange = supportsRange
        self.score = max(0, min(100, score))
        self.errorSummary = errorSummary
    }
}

/// Probes cloud account token health, API latency, Range throughput, and ranks CDN endpoints (N04).
public actor StorageDiagnosticsService {
    public static let shared = StorageDiagnosticsService()

    private let accountStore: CloudDriveAccountStore
    private let session: URLSession

    public init(
        accountStore: CloudDriveAccountStore = .shared,
        session: URLSession = CloudDriveHTTPPool.shared.streamingSession
    ) {
        self.accountStore = accountStore
        self.session = session
    }

    /// Evaluates stored OAuth token expiry and refreshability without performing network I/O.
    public nonisolated static func evaluateTokenHealth(
        _ tokens: CloudDriveTokens?,
        now: Date = Date()
    ) -> (status: TokenHealthStatus, expiresIn: TimeInterval?) {
        guard let tokens, !tokens.accessToken.isEmpty else {
            return (.missing, nil)
        }
        guard let expiresAt = tokens.expiresAt else {
            return (.valid, nil)
        }
        let remaining = expiresAt.timeIntervalSince(now)
        if remaining <= 60 {
            let canRefresh = (tokens.refreshToken?.isEmpty == false)
                || (tokens.clientID?.isEmpty == false && tokens.clientSecret?.isEmpty == false)
            return (canRefresh ? .expiredRefreshable : .expiredNoRefresh, remaining)
        }
        if remaining <= 3600 {
            return (.expiringSoon, remaining)
        }
        return (.valid, remaining)
    }

    /// Probes a single cloud drive account for token health, API round-trip latency, and optional Range throughput.
    public func probeAccount(
        _ account: CloudDriveAccount,
        sampleRemotePath: String? = nil,
        client: (any CloudDriveBackendClient)? = nil,
        probeBytes: Int = 256 * 1024
    ) async -> AccountDiagnosticReport {
        let tokens = await accountStore.tokens(for: account.id)
        let (tokenHealth, expiresIn) = Self.evaluateTokenHealth(tokens)

        guard let tokens else {
            return AccountDiagnosticReport(
                accountID: account.id,
                provider: account.provider,
                displayName: account.displayName,
                tokenHealth: .missing,
                isReachable: false,
                overallScore: 0,
                errorSummary: "缺少登录凭证"
            )
        }

        let backend = client ?? CloudDriveClientFactory.makeClient(for: account.provider)
        let apiStart = Date()
        var apiLatencyMs: Double?
        var throughput: Double?
        var reachable = false
        var errorSummary: String?

        do {
            _ = try await backend.fetchUserDisplayName(tokens: tokens)
            apiLatencyMs = Date().timeIntervalSince(apiStart) * 1000
            reachable = true

            if let sampleRemotePath, !sampleRemotePath.isEmpty {
                let descriptor = try await backend.resolveDownload(
                    relativePath: sampleRemotePath,
                    rootPath: account.rootPath,
                    tokens: tokens
                )
                let endpointScore = await probeCDNEndpoint(
                    url: descriptor.url,
                    headers: descriptor.headers,
                    probeBytes: probeBytes
                )
                throughput = endpointScore.throughputBytesPerSecond
            }
        } catch {
            errorSummary = error.localizedDescription
        }

        let score = Self.computeAccountScore(
            tokenHealth: tokenHealth,
            isReachable: reachable,
            latencyMs: apiLatencyMs,
            throughputBytesPerSecond: throughput
        )

        return AccountDiagnosticReport(
            accountID: account.id,
            provider: account.provider,
            displayName: account.displayName,
            tokenHealth: tokenHealth,
            tokenExpiresInSeconds: expiresIn,
            apiLatencyMs: apiLatencyMs,
            throughputBytesPerSecond: throughput,
            isReachable: reachable,
            overallScore: score,
            errorSummary: errorSummary
        )
    }

    /// Probes every connected cloud drive account concurrently.
    public func probeAllAccounts() async -> [AccountDiagnosticReport] {
        let accounts = await accountStore.accounts()
        return await withTaskGroup(of: AccountDiagnosticReport.self) { group in
            for account in accounts {
                group.addTask {
                    await self.probeAccount(account)
                }
            }
            var reports: [AccountDiagnosticReport] = []
            for await report in group {
                reports.append(report)
            }
            return reports.sorted { $0.overallScore > $1.overallScore }
        }
    }

    /// Benchmarks multiple candidate CDN endpoints concurrently and returns them ranked highest-score first.
    public func scoreCDNEndpoints(
        _ urls: [URL],
        headers: [String: String] = [:],
        probeBytes: Int = 256 * 1024
    ) async -> [CDNEndpointScore] {
        guard !urls.isEmpty else { return [] }
        let clampedProbe = max(16 * 1024, min(2 * 1024 * 1024, probeBytes))
        return await withTaskGroup(of: CDNEndpointScore.self) { group in
            for url in urls {
                group.addTask {
                    await self.probeCDNEndpoint(url: url, headers: headers, probeBytes: clampedProbe)
                }
            }
            var scores: [CDNEndpointScore] = []
            for await item in group {
                scores.append(item)
            }
            return scores.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return (lhs.ttfbMs ?? .infinity) < (rhs.ttfbMs ?? .infinity)
            }
        }
    }

    private func probeCDNEndpoint(
        url: URL,
        headers: [String: String],
        probeBytes: Int
    ) async -> CDNEndpointScore {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue("bytes=0-\(probeBytes - 1)", forHTTPHeaderField: "Range")

        let started = Date()
        do {
            let (data, response) = try await session.data(for: request)
            let elapsed = max(0.001, Date().timeIntervalSince(started))
            let ttfbMs = elapsed * 1000.0

            guard let http = response as? HTTPURLResponse else {
                return CDNEndpointScore(url: url, score: 0, errorSummary: "非 HTTP 响应")
            }

            let ok = (200...299).contains(http.statusCode)
            let supportsRange = http.statusCode == 206
                || (http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") == true)
            let bps = ok ? Double(data.count) / elapsed : 0
            let score = ok
                ? Self.computeCDNScore(ttfbMs: ttfbMs, throughputBytesPerSecond: bps, supportsRange: supportsRange)
                : 0

            return CDNEndpointScore(
                url: url,
                ttfbMs: ttfbMs,
                throughputBytesPerSecond: ok ? bps : nil,
                httpStatusCode: http.statusCode,
                supportsRange: supportsRange,
                score: score,
                errorSummary: ok ? nil : "HTTP \(http.statusCode)"
            )
        } catch {
            return CDNEndpointScore(
                url: url,
                score: 0,
                errorSummary: error.localizedDescription
            )
        }
    }

    public nonisolated static func computeAccountScore(
        tokenHealth: TokenHealthStatus,
        isReachable: Bool,
        latencyMs: Double?,
        throughputBytesPerSecond: Double?
    ) -> Int {
        guard isReachable else {
            return tokenHealth == .expiredRefreshable ? 25 : 0
        }
        var score = 40
        switch tokenHealth {
        case .valid: score += 25
        case .expiringSoon: score += 18
        case .expiredRefreshable: score += 12
        case .expiredNoRefresh, .missing: score += 0
        }
        if let latencyMs {
            if latencyMs <= 120 { score += 20 }
            else if latencyMs <= 300 { score += 15 }
            else if latencyMs <= 800 { score += 10 }
            else { score += 4 }
        }
        if let bps = throughputBytesPerSecond {
            let mbps = bps / (1024 * 1024)
            if mbps >= 20 { score += 15 }
            else if mbps >= 8 { score += 12 }
            else if mbps >= 2 { score += 8 }
            else if mbps > 0 { score += 4 }
        } else {
            score += 15
        }
        return min(100, max(0, score))
    }

    public nonisolated static func computeCDNScore(
        ttfbMs: Double,
        throughputBytesPerSecond: Double,
        supportsRange: Bool
    ) -> Int {
        var score = supportsRange ? 25 : 5
        // Latency component (up to 35 pts)
        if ttfbMs <= 80 { score += 35 }
        else if ttfbMs <= 200 { score += 28 }
        else if ttfbMs <= 500 { score += 18 }
        else if ttfbMs <= 1200 { score += 8 }

        // Throughput component (up to 40 pts)
        let mbps = throughputBytesPerSecond / (1024 * 1024)
        if mbps >= 30 { score += 40 }
        else if mbps >= 15 { score += 32 }
        else if mbps >= 5 { score += 22 }
        else if mbps >= 1 { score += 12 }
        else if mbps > 0 { score += 5 }

        return min(100, max(0, score))
    }
}
