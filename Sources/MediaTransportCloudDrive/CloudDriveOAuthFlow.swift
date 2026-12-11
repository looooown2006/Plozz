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

/// Builds OAuth2 authorization requests, exchanges authorization codes, and refreshes tokens.
public struct CloudDriveOAuthClient: Sendable {
    private let session: URLSession

    public init(session: URLSession = CloudDriveHTTPPool.shared.apiSession) {
        self.session = session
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

        if let pkce, config.provider != .baiduPan {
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
        if let pkceVerifier, config.provider != .baiduPan {
            params["code_verifier"] = pkceVerifier
        }
        return try await performTokenRequest(provider: config.provider, params: params, config: config)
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

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw CloudDriveHTTPExecutor.mapTransportError(error)
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw MediaTransportError.authentication(reason: "\(provider.displayName) token request failed")
        }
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

    /// Refreshes an expired access token using the stored refresh token.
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
        let config = fallbackConfig ?? CloudDriveOAuthConfig(
            provider: provider,
            clientID: clientID,
            clientSecret: clientSecret
        )
        return try await performTokenRequest(
            provider: provider,
            params: params,
            config: config,
            fallbackRefreshToken: refresh,
            preservedHeaders: currentTokens.extraHeaders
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

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw CloudDriveHTTPExecutor.mapTransportError(error)
        }
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw MediaTransportError.authentication(reason: "OAuth token exchange failed")
        }
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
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

    private static func parseISO8601Date(_ string: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFrac.date(from: string) {
            return date
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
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
