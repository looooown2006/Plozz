import Foundation
import CryptoKit
import Security
import MediaTransportCore
#if canImport(AuthenticationServices) && os(iOS)
import AuthenticationServices
#if canImport(UIKit)
import UIKit
#endif
#endif

/// Helper for parsing, validating, and packaging Cookie/QR credentials (e.g. Quark Pan `__pus`/`__puus`/`ctoken`)
/// into `CloudDriveTokens` alongside OAuth2 flows.
public enum CloudDriveCookieAuthHelper {
    /// Parses a raw HTTP `Cookie` string (`k1=v1; k2=v2`) into a clean dictionary.
    public static func parseCookieDictionary(_ rawCookie: String) -> [String: String] {
        var result: [String: String] = [:]
        let cleaned = rawCookie
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: ";")
        let strippedPrefix: String
        if cleaned.lowercased().hasPrefix("cookie:") {
            strippedPrefix = String(cleaned.dropFirst(7))
        } else {
            strippedPrefix = cleaned
        }
        for pair in strippedPrefix.split(separator: ";") {
            let trimmed = pair.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty && !value.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    /// Validates that a Quark Pan cookie string carries at least one essential session key (`__pus`, `__puus`, `ctoken`, `b-user-id`).
    public static func hasQuarkSessionKeys(_ rawCookie: String) -> Bool {
        let dict = parseCookieDictionary(rawCookie)
        let keys = Set(dict.keys)
        return keys.contains("__pus")
            || keys.contains("__puus")
            || keys.contains("ctoken")
            || keys.contains("b-user-id")
    }

    /// Packages a raw browser or QR-scanned Cookie string into `CloudDriveTokens` with normalized headers.
    public static func buildCookieTokens(
        provider: CloudDriveProvider,
        cookieString: String,
        expiresAt: Date? = nil,
        additionalHeaders: [String: String] = [:]
    ) -> CloudDriveTokens {
        let dict = parseCookieDictionary(cookieString)
        let normalizedCookie: String
        if dict.isEmpty {
            normalizedCookie = cookieString.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            normalizedCookie = dict.keys.sorted().map { "\($0)=\(dict[$0] ?? "")" }.joined(separator: "; ")
        }
        var headers = additionalHeaders
        for existingKey in Array(headers.keys) where existingKey.caseInsensitiveCompare("Cookie") == .orderedSame {
            headers.removeValue(forKey: existingKey)
        }
        headers["Cookie"] = normalizedCookie
        if provider == .quarkPan {
            if headers["Referer"]?.isEmpty != false {
                headers["Referer"] = QuarkPanClient.defaultReferer
            }
            if headers["User-Agent"]?.isEmpty != false {
                headers["User-Agent"] = QuarkPanClient.requiredUserAgent
            }
        }
        let primaryToken = dict["__puus"] ?? dict["__pus"] ?? dict["ctoken"] ?? normalizedCookie
        return CloudDriveTokens(
            accessToken: primaryToken,
            refreshToken: nil,
            expiresAt: expiresAt,
            clientID: nil,
            clientSecret: nil,
            extraHeaders: headers
        )
    }
}

/// Builds OAuth2 authorization requests, exchanges authorization codes, handles cookie/QR credentials, and refreshes tokens.
public struct CloudDriveOAuthClient: Sendable {
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy

    public init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default
    ) {
        self.session = session
        self.retryPolicy = retryPolicy
    }

    public struct PKCEPair: Sendable {
        public let verifier: String
        public let challenge: String

        public static func generate() -> PKCEPair {
            var bytes = [UInt8](repeating: 0, count: 32)
            let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
            if status != errSecSuccess {
                var rng = SystemRandomNumberGenerator()
                for index in bytes.indices {
                    bytes[index] = UInt8.random(in: 0...255, using: &rng)
                }
            }
            let verifier = Data(bytes).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            let digest = SHA256.hash(data: Data(verifier.utf8))
            let challenge = Data(digest).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return PKCEPair(verifier: verifier, challenge: challenge)
        }
    }

    /// Constructs the browser sign-in URL for a cloud drive provider.
    public func authorizationURL(
        config: CloudDriveOAuthConfig,
        state: String = UUID().uuidString,
        pkce: PKCEPair? = nil
    ) throws -> URL {
        if config.provider == .quarkPan && config.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return config.provider.authorizationEndpoint
        }
        let clientID = config.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty else {
            throw MediaTransportError.invalidInput(reason: "missing OAuth client ID")
        }
        guard let redirectURL = URL(string: config.redirectURI),
              let redirectScheme = redirectURL.scheme,
              !redirectScheme.isEmpty else {
            throw MediaTransportError.invalidInput(reason: "invalid OAuth redirect URI")
        }
        guard var components = URLComponents(url: config.provider.authorizationEndpoint, resolvingAgainstBaseURL: false) else {
            throw MediaTransportError.invalidInput(reason: "invalid OAuth authorization endpoint")
        }
        var items: [URLQueryItem] = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: config.redirectURI),
            URLQueryItem(name: "state", value: state)
        ]

        let scope = config.provider.defaultScopes.joined(separator: " ")
        if !scope.isEmpty {
            items.append(URLQueryItem(name: "scope", value: scope))
        }

        switch config.provider {
        case .baiduPan:
            items.append(URLQueryItem(name: "display", value: "mobile"))
            items.append(URLQueryItem(name: "qrcode", value: "1"))
        case .googleDrive:
            items.append(URLQueryItem(name: "access_type", value: "offline"))
            items.append(URLQueryItem(name: "prompt", value: "consent"))
        case .dropbox:
            items.append(URLQueryItem(name: "token_access_type", value: "offline"))
        default:
            break
        }

        if let pkce, config.provider != .baiduPan, config.provider != .quarkPan {
            items.append(URLQueryItem(name: "code_challenge", value: pkce.challenge))
            items.append(URLQueryItem(name: "code_challenge_method", value: "S256"))
        }

        components.queryItems = items
        guard let url = components.url else {
            throw MediaTransportError.invalidInput(reason: "unable to compose OAuth URL")
        }
        return url
    }

    /// Extracts the OAuth `code` parameter from the redirect callback URL.
    public func parseAuthorizationCode(from callbackURL: URL, expectedState: String? = nil) throws -> String {
        guard let scheme = callbackURL.scheme, !scheme.isEmpty,
              let components = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false) else {
            throw MediaTransportError.authentication(reason: "malformed OAuth callback URL")
        }
        let query = Dictionary(
            (components.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let value = item.value else { return nil }
                return (item.name, value)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        if let error = query["error"] {
            throw MediaTransportError.authentication(reason: "OAuth denied: \(error)")
        }
        if let expectedState {
            guard let returnedState = query["state"], returnedState == expectedState else {
                throw MediaTransportError.authentication(reason: "OAuth state mismatch")
            }
        }
        guard let code = query["code"], !code.isEmpty else {
            throw MediaTransportError.authentication(reason: "missing OAuth authorization code")
        }
        return code
    }

    /// Exchanges an authorization code for access + refresh tokens.
    public func exchangeCode(
        _ code: String,
        config: CloudDriveOAuthConfig,
        pkceVerifier: String? = nil
    ) async throws -> CloudDriveTokens {
        var params: [String: String] = [
            "grant_type": "authorization_code",
            "code": code,
            "client_id": config.clientID,
            "redirect_uri": config.redirectURI
        ]
        if let secret = config.clientSecret, !secret.isEmpty {
            params["client_secret"] = secret
        }
        if let pkceVerifier, config.provider != .baiduPan, config.provider != .quarkPan {
            params["code_verifier"] = pkceVerifier
        }
        return try await performTokenRequest(provider: config.provider, params: params, config: config)
    }

    /// Validates a Quark Pan Cookie string and returns normalized `CloudDriveTokens`.
    public func authenticateWithCookie(
        provider: CloudDriveProvider,
        cookieString: String,
        verifyRemotely: Bool = true
    ) async throws -> CloudDriveTokens {
        guard provider.supportsCookieAuth else {
            throw MediaTransportError.unsupportedCapability("\(provider.displayName) does not support cookie auth")
        }
        let tokens = CloudDriveCookieAuthHelper.buildCookieTokens(
            provider: provider,
            cookieString: cookieString
        )
        guard tokens.cookieHeaderValue?.isEmpty == false else {
            throw MediaTransportError.invalidInput(reason: "cookie string is empty")
        }
        if verifyRemotely && provider == .quarkPan {
            let client = QuarkPanClient(session: session, retryPolicy: retryPolicy)
            _ = try await client.fetchMemberInfo(tokens: tokens)
        }
        return tokens
    }

    /// Exchanges client credentials for 123 Cloud Drive open API access token.
    public func requestClientCredentialsToken(
        provider: CloudDriveProvider,
        clientID: String,
        clientSecret: String,
        preservedHeaders: [String: String] = [:]
    ) async throws -> CloudDriveTokens {
        var request = URLRequest(url: provider.tokenEndpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Platform")
        let body: [String: String] = [
            "clientID": clientID,
            "clientSecret": clientSecret
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, _) = try await CloudDriveHTTPExecutor.performData(
            request: request,
            session: session,
            providerName: provider.displayName,
            retryPolicy: retryPolicy
        )
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        if let code = (json["code"] as? NSNumber)?.intValue, code != 0 {
            let message = (json["message"] as? String) ?? "error \(code)"
            throw MediaTransportError.authentication(reason: "\(provider.displayName) auth failed: \(message)")
        }
        let payload = (json["data"] as? [String: Any]) ?? json
        guard let accessToken = payload["accessToken"] as? String ?? payload["access_token"] as? String,
              !accessToken.isEmpty else {
            throw MediaTransportError.authentication(reason: "missing access token in \(provider.displayName) response")
        }
        let expiresAt: Date
        if let expiredAtString = payload["expiredAt"] as? String,
           let parsedDate = Self.parseISO8601Date(expiredAtString) {
            expiresAt = parsedDate
        } else {
            let expiresIn = (payload["expires_in"] as? NSNumber)?.doubleValue ?? 86400 * 7
            expiresAt = Date().addingTimeInterval(expiresIn)
        }
        return CloudDriveTokens(
            accessToken: accessToken,
            refreshToken: payload["refresh_token"] as? String,
            expiresAt: expiresAt,
            clientID: clientID,
            clientSecret: clientSecret,
            extraHeaders: preservedHeaders
        )
    }

    /// Refreshes an expired access token using the stored refresh token, client credentials, or cookie keep-alive.
    public func refreshToken(
        provider: CloudDriveProvider,
        currentTokens: CloudDriveTokens,
        fallbackConfig: CloudDriveOAuthConfig? = nil
    ) async throws -> CloudDriveTokens {
        if provider == .cloud123,
           let clientID = currentTokens.clientID ?? fallbackConfig?.clientID,
           let clientSecret = currentTokens.clientSecret ?? fallbackConfig?.clientSecret {
            return try await requestClientCredentialsToken(
                provider: .cloud123,
                clientID: clientID,
                clientSecret: clientSecret,
                preservedHeaders: currentTokens.extraHeaders
            )
        }

        if provider == .baiduPan && BaiduPanClient.isWebCookieAuth(currentTokens) && (currentTokens.refreshToken?.isEmpty ?? true) {
            return try await keepAliveBaiduCookieSession(currentTokens)
        }
        if provider == .cloud123 && (currentTokens.refreshToken?.isEmpty ?? true) {
            throw MediaTransportError.authentication(reason: "123 云盘会话已过期，请重新一键登录")
        }

        // Cookie-authenticated Quark Pan sessions re-validate / merge updated Set-Cookie headers on keep-alive.
        if provider == .quarkPan && (currentTokens.refreshToken?.isEmpty ?? true) {
            return try await keepAliveQuarkCookieSession(currentTokens)
        }

        guard let refresh = currentTokens.refreshToken, !refresh.isEmpty else {
            throw MediaTransportError.authentication(reason: "refresh token unavailable for \(provider.displayName)")
        }
        let clientID = currentTokens.clientID ?? fallbackConfig?.clientID ?? ""
        let clientSecret = currentTokens.clientSecret ?? fallbackConfig?.clientSecret
        var params: [String: String] = [
            "grant_type": "refresh_token",
            "refresh_token": refresh,
            "client_id": clientID
        ]
        if let clientSecret, !clientSecret.isEmpty {
            params["client_secret"] = clientSecret
        }
        let config = CloudDriveOAuthConfig(
            provider: provider,
            clientID: clientID,
            clientSecret: clientSecret ?? fallbackConfig?.clientSecret,
            redirectURI: fallbackConfig?.redirectURI ?? "plozz://oauth/callback"
        )
        return try await performTokenRequest(
            provider: provider,
            params: params,
            config: config,
            fallbackRefreshToken: refresh,
            preservedHeaders: currentTokens.extraHeaders
        )
    }

    private func keepAliveBaiduCookieSession(_ currentTokens: CloudDriveTokens) async throws -> CloudDriveTokens {
        let rawHeaderCookie = currentTokens.extraHeaders.first(where: {
            $0.key.caseInsensitiveCompare("Cookie") == .orderedSame && !$0.value.isEmpty
        })?.value
        var request = URLRequest(url: URL(string: "https://pan.baidu.com/api/loginStatus?clienttype=0&app_id=250528&web=1&channel=chunlei")!)
        request.timeoutInterval = 15
        request.setValue(rawHeaderCookie ?? currentTokens.accessToken, forHTTPHeaderField: "Cookie")
        request.setValue(BaiduPanClient.webBrowserUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(BaiduPanClient.defaultReferer, forHTTPHeaderField: "Referer")
        let (json, response) = try await CloudDriveHTTPExecutor.performJSON(request: request, session: session, providerName: "Baidu Pan Session", retryPolicy: retryPolicy)
        let info = json["login_info"] as? [String: Any] ?? [:]
        guard (json["errno"] as? NSNumber)?.intValue == 0, info["uk"] != nil || info["username"] != nil else {
            throw MediaTransportError.authentication(reason: "百度网盘登录状态已过期，请重新一键登录")
        }
        let cookieSource = rawHeaderCookie
            ?? (currentTokens.accessToken.uppercased().contains("BDUSS=") ? currentTokens.accessToken : "")
        var cookies = CloudDriveCookieAuthHelper.parseCookieDictionary(cookieSource)
        if let http = response as? HTTPURLResponse,
           let responseURL = http.url,
           responseURL.scheme?.lowercased() == "https",
           let host = responseURL.host?.lowercased(),
           host == "baidu.com" || host.hasSuffix(".baidu.com") {
            var fields: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let keyString = key as? String {
                    fields[keyString] = String(describing: value)
                }
            }
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: responseURL) where !cookie.name.isEmpty && !cookie.value.isEmpty {
                let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
                if domain == "baidu.com" || domain.hasSuffix(".baidu.com") {
                    cookies[cookie.name] = cookie.value
                }
            }
        }
        let nextCookieHeader = cookies.keys.sorted().map { "\($0)=\(cookies[$0] ?? "")" }.joined(separator: "; ")
        let updatedTokens = BaiduPanClient.buildCookieTokens(
            cookieHeader: nextCookieHeader,
            preservingHeaders: currentTokens.extraHeaders,
            expiresAt: currentTokens.expiresAt
        )
        if cookies["STOKEN"]?.isEmpty != false {
            return await BaiduPanClient(session: session, retryPolicy: retryPolicy).ensureWebSessionSTOKEN(tokens: updatedTokens)
        }
        return updatedTokens
    }

    private func keepAliveQuarkCookieSession(_ currentTokens: CloudDriveTokens) async throws -> CloudDriveTokens {
        let existingCookie = try QuarkPanClient.extractCookieHeader(from: currentTokens)
        let url = URL(string: "https://drive-pc.quark.cn/1/clouddrive/member?pr=ucpro&fr=pc&fetch_subscribe=true")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        try QuarkPanClient.applyQuarkHeaders(tokens: currentTokens, to: &request)

        let (json, http) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "Quark Pan Session",
            retryPolicy: retryPolicy
        )
        try QuarkPanClient.checkQuarkResponse(json)

        // Merge any refreshed Set-Cookie values only from HTTPS Quark responses.
        var merged = CloudDriveCookieAuthHelper.parseCookieDictionary(existingCookie)
        if let responseURL = http.url,
           responseURL.scheme?.lowercased() == "https",
           let host = responseURL.host?.lowercased(),
           ["quark.cn", "uc.cn", "myquark.cn"].contains(where: { host == $0 || host.hasSuffix(".\($0)") }) {
            let updated = QuarkPanQRLoginService.extractCookies(from: http)
            for (k, v) in updated where !v.isEmpty {
                merged[k] = v
            }
        }
        let mergedCookie = QuarkPanQRLoginService.formatCookieHeader(merged)
        return CloudDriveCookieAuthHelper.buildCookieTokens(
            provider: .quarkPan,
            cookieString: mergedCookie.isEmpty ? existingCookie : mergedCookie,
            expiresAt: currentTokens.expiresAt,
            additionalHeaders: currentTokens.extraHeaders
        )
    }

    private func performTokenRequest(
        provider: CloudDriveProvider,
        params: [String: String],
        config: CloudDriveOAuthConfig,
        fallbackRefreshToken: String? = nil,
        preservedHeaders: [String: String] = [:]
    ) async throws -> CloudDriveTokens {
        var request = URLRequest(url: provider.tokenEndpoint)
        request.timeoutInterval = 20
        let sortedParams = params.sorted { $0.key < $1.key }

        if provider == .baiduPan {
            var comps = URLComponents(url: provider.tokenEndpoint, resolvingAgainstBaseURL: false)
            comps?.queryItems = sortedParams.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.url = comps?.url ?? provider.tokenEndpoint
            request.httpMethod = "GET"
        } else {
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = Self.formURLEncodedBody(sortedParams)
        }

        // Retry transient network/5xx failures while surfacing rich 4xx OAuth JSON error descriptions (fixes B030).
        var attempt = 0
        var lastData = Data()
        var lastHTTP: HTTPURLResponse?
        while true {
            try Task.checkCancellation()
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                let mapped = CloudDriveHTTPExecutor.mapTransportError(error)
                if retryPolicy.shouldRetry(mapped), attempt < retryPolicy.maxAttempts {
                    attempt += 1
                    try await CloudDriveHTTPExecutor.sleepRespectingCancellation(retryPolicy.delayNanoseconds(forAttempt: attempt))
                    continue
                }
                throw mapped
            }
            guard let http = response as? HTTPURLResponse else {
                throw MediaTransportError.protocolViolation(reason: "non-HTTP OAuth response")
            }
            if (500...599).contains(http.statusCode), attempt < retryPolicy.maxAttempts {
                attempt += 1
                try await CloudDriveHTTPExecutor.sleepRespectingCancellation(retryPolicy.delayNanoseconds(forAttempt: attempt))
                continue
            }
            lastData = data
            lastHTTP = http
            break
        }

        let json = (try? JSONSerialization.jsonObject(with: lastData) as? [String: Any]) ?? [:]
        guard let http = lastHTTP, (200...299).contains(http.statusCode) else {
            let reason = (json["error_description"] as? String)
                ?? (json["error"] as? String)
                ?? "OAuth token exchange failed (\(lastHTTP?.statusCode ?? 0))"
            throw MediaTransportError.authentication(reason: reason)
        }
        guard let accessToken = json["access_token"] as? String, !accessToken.isEmpty else {
            let reason = (json["error_description"] as? String) ?? (json["error"] as? String) ?? "missing access_token"
            throw MediaTransportError.authentication(reason: reason)
        }
        let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        let returnedRefreshToken = (json["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return CloudDriveTokens(
            accessToken: accessToken,
            refreshToken: returnedRefreshToken ?? fallbackRefreshToken,
            expiresAt: Date().addingTimeInterval(expiresIn),
            clientID: config.clientID,
            clientSecret: config.clientSecret,
            extraHeaders: preservedHeaders
        )
    }

    /// Strict RFC 3986 / HTML `application/x-www-form-urlencoded` encoder escaping `+`, `&`, `=`, `/`, `?`, `#`, `%`.
    private static func formURLEncodedBody(_ pairs: [(key: String, value: String)]) -> Data {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encoded = pairs.map { key, value -> String in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }

    /// Lock-free `ISO8601FormatStyle` parser avoiding per-call `ISO8601DateFormatter` allocation (fixes B023).
    private static func parseISO8601Date(_ string: String) -> Date? {
        if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) {
            return d
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(string)
    }
}

#if canImport(AuthenticationServices) && os(iOS)
/// Runs an interactive iOS `ASWebAuthenticationSession` OAuth login flow with cancellation safety.
@MainActor
public final class CloudDriveWebAuthPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var activeSession: ASWebAuthenticationSession?
    private var sessionGeneration: UInt64 = 0

    public override init() {
        super.init()
    }

    public func authenticate(
        url: URL,
        callbackURLScheme: String
    ) async throws -> URL {
        guard let urlScheme = url.scheme?.lowercased(), urlScheme == "https" || urlScheme == "http" else {
            throw MediaTransportError.invalidInput(reason: "invalid OAuth authorization URL scheme")
        }
        let trimmedScheme = callbackURLScheme.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedScheme.isEmpty,
              !trimmedScheme.contains(":"),
              !trimmedScheme.contains("/") else {
            throw MediaTransportError.invalidInput(reason: "invalid OAuth callback URL scheme")
        }

        // Cancel any superseded in-flight session cleanly to prevent leaked continuations.
        sessionGeneration &+= 1
        let generation = sessionGeneration
        if let existing = activeSession {
            existing.cancel()
            activeSession = nil
        }

        let gate = AuthContinuationGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard gate.install(continuation) else {
                    // Already cancelled before continuation installed; gate resumed it immediately.
                    return
                }
                let session = ASWebAuthenticationSession(
                    url: url,
                    callbackURLScheme: trimmedScheme
                ) { [weak self] callbackURL, error in
                    Task { @MainActor [weak self] in
                        if let self, self.sessionGeneration == generation {
                            self.activeSession = nil
                        }
                    }
                    if let error {
                        let nsError = error as NSError
                        if (nsError.domain == ASWebAuthenticationSessionErrorDomain &&
                            nsError.code == ASWebAuthenticationSessionError.canceledLogin.rawValue) ||
                           (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) {
                            gate.resume(throwing: MediaTransportError.cancelled)
                        } else {
                            gate.resume(throwing: MediaTransportError.authentication(reason: error.localizedDescription))
                        }
                    } else if let callbackURL {
                        gate.resume(returning: callbackURL)
                    } else {
                        gate.resume(throwing: MediaTransportError.cancelled)
                    }
                }
                session.presentationContextProvider = self
                session.prefersEphemeralWebBrowserSession = false
                self.activeSession = session
                if !session.start() {
                    if self.sessionGeneration == generation {
                        self.activeSession = nil
                    }
                    gate.resume(throwing: MediaTransportError.authentication(reason: "unable to start OAuth session"))
                }
            }
        } onCancel: {
            gate.resume(throwing: MediaTransportError.cancelled)
            Task { @MainActor [weak self] in
                guard let self, self.sessionGeneration == generation else { return }
                self.activeSession?.cancel()
                self.activeSession = nil
            }
        }
    }

    public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if canImport(UIKit)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return window
        }
        if let fallbackWindow = scenes.flatMap(\.windows).first {
            return fallbackWindow
        }
        #endif
        return ASPresentationAnchor()
    }
}

private final class AuthContinuationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var completed = false
    private var preCancelledError: Error?

    /// Installs the continuation; returns `false` if already cancelled/completed (and resumes it immediately).
    func install(_ continuation: CheckedContinuation<URL, Error>) -> Bool {
        let immediateError: Error? = lock.withLock {
            if let preErr = preCancelledError {
                completed = true
                return preErr
            }
            if completed {
                return MediaTransportError.cancelled
            }
            self.continuation = continuation
            return nil
        }
        if let immediateError {
            continuation.resume(throwing: immediateError)
            return false
        }
        return true
    }

    func resume(returning value: URL) {
        let cont: CheckedContinuation<URL, Error>? = lock.withLock {
            guard !completed else { return nil }
            completed = true
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        let cont: CheckedContinuation<URL, Error>? = lock.withLock {
            guard !completed else { return nil }
            if let c = continuation {
                completed = true
                continuation = nil
                return c
            }
            preCancelledError = error
            return nil
        }
        cont?.resume(throwing: error)
    }
}
#endif
