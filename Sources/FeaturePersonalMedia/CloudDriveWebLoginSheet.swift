import SwiftUI
import CoreUI
import MediaTransportCore
import MediaTransportCloudDrive
#if os(iOS) && canImport(WebKit)
import WebKit
import UIKit
#endif

/// Provider-specific configuration for zero-AppKey in-app one-tap web login.
public struct CloudDriveWebLoginProfile: Sendable {
    public let provider: CloudDriveProvider
    public let loginURL: URL
    public let postLoginCheckURL: URL?
    public let title: String
    public let helperTip: String
    public let desktopUserAgent: Bool

    public static func profile(for provider: CloudDriveProvider) -> CloudDriveWebLoginProfile? {
        switch provider {
        case .baiduPan:
            return CloudDriveWebLoginProfile(
                provider: .baiduPan,
                loginURL: URL(string: "https://pan.baidu.com/disk/main")!,
                postLoginCheckURL: URL(string: "https://pan.baidu.com/disk/home")!,
                title: "百度网盘一键登录",
                helperTip: "支持短信验证码、账号密码或跳转百度网盘 App 登录，登录成功后自动完成连接。",
                desktopUserAgent: true
            )
        case .quarkPan:
            return CloudDriveWebLoginProfile(
                provider: .quarkPan,
                loginURL: URL(string: "https://pan.quark.cn/")!,
                postLoginCheckURL: URL(string: "https://pan.quark.cn/list")!,
                title: "夸克网盘一键登录",
                helperTip: "支持手机号验证码、夸克 App 快捷登录或账号登录，成功后自动读取凭证。",
                desktopUserAgent: false
            )
        case .cloud123:
            return CloudDriveWebLoginProfile(
                provider: .cloud123,
                loginURL: URL(string: "https://www.123pan.com/login")!,
                postLoginCheckURL: URL(string: "https://www.123pan.com/")!,
                title: "123 云盘一键登录",
                helperTip: "使用手机号或账号密码登录后，自动提取会话凭证并连接。",
                desktopUserAgent: false
            )
        default:
            return nil
        }
    }
}

/// Primary brand blue re-exported from `ThemePalette.brandBlue` for use in FeaturePersonalMedia buttons.
/// Uses Plozz's official brand color (#00A4DC) rather than a local approximate.
public enum PersonalMediaButtonTheme {
    public static let primaryBlue = ThemePalette.brandBlue
}

#if os(iOS) && canImport(WebKit)

/// In-app `WKWebView` one-tap login sheet for Baidu Pan, Quark Pan, and 123 Pan.
/// Supports SMS/password/app-jump login (`baiduyun://`, `quark://`, `weixin://`, etc.)
/// and automatically captures authenticated Cookies / Bearer Tokens without any developer AppKey.
public struct CloudDriveWebLoginSheet: View {
    public let provider: CloudDriveProvider
    public let displayName: String
    public let rootPath: String
    public var onConnected: (CloudDriveAccount) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var coordinator: CloudWebLoginCoordinator
    @State private var isFinalizing = false
    @State private var statusText: String?
    @State private var errorMessage: String?
    @State private var finalizeTask: Task<Void, Never>?

    public init(
        provider: CloudDriveProvider,
        displayName: String = "",
        rootPath: String = "/",
        onConnected: @escaping (CloudDriveAccount) -> Void = { _ in }
    ) {
        self.provider = provider
        self.displayName = displayName
        self.rootPath = rootPath
        self.onConnected = onConnected
        let profile = CloudDriveWebLoginProfile.profile(for: provider)
            ?? CloudDriveWebLoginProfile(
                provider: provider,
                loginURL: provider.defaultBaseURL,
                postLoginCheckURL: nil,
                title: "\(provider.displayName) 登录",
                helperTip: "登录后自动完成连接。",
                desktopUserAgent: false
            )
        _coordinator = StateObject(wrappedValue: CloudWebLoginCoordinator(profile: profile))
    }

    public var body: some View {
        VStack(spacing: 0) {
            topBanner
            ZStack {
                CloudLoginWebViewRepresentable(coordinator: coordinator)
                if coordinator.isLoading || isFinalizing {
                    VStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.regular)
                        if let statusText {
                            Text(statusText)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        .navigationTitle(coordinator.profile.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") {
                    cancelAndDismiss()
                }
            }
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 10) {
                    Button {
                        errorMessage = nil
                        statusText = nil
                        coordinator.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新")
                    .disabled(isFinalizing)

                    Button("完成登录") {
                        triggerManualCapture()
                    }
                    .fontWeight(.semibold)
                    .disabled(isFinalizing)
                }
            }
        }
        .onAppear {
            coordinator.onTokensCaptured = { tokens in
                guard !isFinalizing else { return }
                finalizeTask?.cancel()
                finalizeTask = Task { @MainActor in
                    await finalizeLogin(tokens: tokens)
                }
            }
            coordinator.startAutoPolling()
        }
        .onDisappear {
            coordinator.onTokensCaptured = nil
            coordinator.stopAutoPolling()
            finalizeTask?.cancel()
            finalizeTask = nil
        }
    }

    @ViewBuilder
    private var topBanner: some View {
        if let errorMessage {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.orange.opacity(0.14))
        } else {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(PersonalMediaButtonTheme.primaryBlue)
                Text(statusText ?? coordinator.profile.helperTip)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.08))
        }
    }

    private func cancelAndDismiss() {
        coordinator.onTokensCaptured = nil
        coordinator.stopAutoPolling()
        finalizeTask?.cancel()
        finalizeTask = nil
        isFinalizing = false
        statusText = nil
        errorMessage = nil
        dismiss()
    }

    private func triggerManualCapture() {
        guard !isFinalizing else { return }
        coordinator.resetFailedCredentialKey()
        finalizeTask?.cancel()
        finalizeTask = Task { @MainActor in
            await manualCaptureNow()
        }
    }

    private func manualCaptureNow() async {
        guard !isFinalizing else { return }
        errorMessage = nil
        statusText = "正在读取登录凭证…"
        if let tokens = await coordinator.extractManualCredentialsIfReady() {
            guard !Task.isCancelled, !isFinalizing else { return }
            await finalizeLogin(tokens: tokens)
        } else {
            guard !Task.isCancelled else { return }
            statusText = nil
            errorMessage = "尚未检测到登录状态，请先在下方网页完成登录后再点「完成登录」。"
        }
    }

    private func finalizeLogin(tokens: CloudDriveTokens) async {
        guard !isFinalizing, !Task.isCancelled else { return }
        isFinalizing = true
        coordinator.stopAutoPolling()
        errorMessage = nil
        statusText = "已捕获登录凭证，正在验证账号…"
        defer { isFinalizing = false }

        do {
            let cookieHeader = tokens.cookieHeaderValue ?? ""
            let cookieNames = cookieHeader
                .split(separator: ";")
                .compactMap { $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces) }
                .sorted()
                .joined(separator: ",")
            let upperCookie = cookieHeader.uppercased()
            plozzDebugLog("登录", "开始验证网盘网页凭证", meta: [
                "provider": provider.rawValue,
                "hasCookie": String(!cookieHeader.isEmpty),
                "hasAccessToken": String(!tokens.accessToken.isEmpty),
                "bdussPresent": String(upperCookie.contains("BDUSS=")),
                "stokenPresent": String(upperCookie.contains("STOKEN=")),
                "cookieNames": cookieNames
            ])
            var verifiedTokens = tokens
            if provider == .baiduPan {
                verifiedTokens = await BaiduPanClient().ensureWebSessionSTOKEN(tokens: tokens)
            }
            let client = CloudDriveClientFactory.makeClient(for: provider)
            let remoteName = try await client.fetchUserDisplayName(tokens: verifiedTokens)
            if provider == .baiduPan {
                // Ensure /api/list actually works (not errno -6) before persisting Baidu web credentials.
                _ = try await client.list(relativePath: "", rootPath: rootPath, tokens: verifiedTokens)
            }
            guard !Task.isCancelled else { return }
            let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedRoot = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
            let account = CloudDriveAccount(
                provider: provider,
                displayName: trimmedDisplay.isEmpty ? provider.displayName : trimmedDisplay,
                userName: remoteName,
                rootPath: trimmedRoot.isEmpty ? "/" : trimmedRoot
            )
            try await CloudDriveAccountStore.shared.saveDeduplicated(account: account, tokens: verifiedTokens)
            guard !Task.isCancelled else { return }
            NotificationCenter.default.post(name: .plozzCloudAccountsDidChange, object: nil)
            plozzDebugLog("登录", "网盘账号保存成功", meta: ["provider": provider.rawValue, "displayName": account.displayName, "user": remoteName ?? ""])
            statusText = "已连接 \(remoteName ?? account.displayName)"
            onConnected(account)
            dismiss()
        } catch {
            guard !Task.isCancelled else { return }
            plozzDebugLog("登录", level: "error", "网盘凭证验证失败", meta: ["provider": provider.rawValue, "error": error.localizedDescription])
            statusText = nil
            errorMessage = "凭证验证失败，请确认已在网页登录成功：\(error.localizedDescription)"
            coordinator.markCredentialFailed(tokens)
            coordinator.startAutoPolling()
        }
    }
}

@MainActor
private final class CloudWebLoginCoordinator: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let profile: CloudDriveWebLoginProfile
    @Published var isLoading = false
    weak var webView: WKWebView?
    var onTokensCaptured: ((CloudDriveTokens) -> Void)?

    private var pollTask: Task<Void, Never>?
    private var didFinishTask: Task<Void, Never>?
    private var didEmitTokens = false
    private var isExtracting = false
    private var didHopToPostLoginURL = false
    private var postHopPollCount = 0
    private var lastFailedCredentialKey: String?

    private static let allowedAppJumpSchemes: Set<String> = [
        "baiduyun", "baiduboxapp", "quark", "ucbrowser", "weixin", "wechat", "alipays", "alipay", "mqq", "tim"
    ]

    init(profile: CloudDriveWebLoginProfile) {
        self.profile = profile
    }

    func reload() {
        didEmitTokens = false
        didHopToPostLoginURL = false
        postHopPollCount = 0
        lastFailedCredentialKey = nil
        webView?.reload()
    }

    func resetFailedCredentialKey() {
        lastFailedCredentialKey = nil
        didEmitTokens = false
    }

    func markCredentialFailed(_ tokens: CloudDriveTokens) {
        lastFailedCredentialKey = Self.credentialFingerprint(tokens)
    }

    func startAutoPolling() {
        pollTask?.cancel()
        didEmitTokens = false
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, !Task.isCancelled, !self.didEmitTokens else { return }
                if await self.extractAndEmitIfReady() {
                    return
                }
            }
        }
    }

    func stopAutoPolling() {
        pollTask?.cancel()
        pollTask = nil
        didFinishTask?.cancel()
        didFinishTask = nil
        didEmitTokens = false
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        didFinishTask?.cancel()
        didFinishTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.pollTask != nil, !self.didEmitTokens else { return }
            _ = await self.extractAndEmitIfReady()
        }
    }

    private func extractAndEmitIfReady() async -> Bool {
        guard !isExtracting, !didEmitTokens, pollTask != nil else { return false }
        isExtracting = true
        defer { isExtracting = false }
        guard let tokens = await extractCredentialsOnce(),
              !Task.isCancelled, pollTask != nil, !didEmitTokens else {
            return false
        }
        let fingerprint = Self.credentialFingerprint(tokens)
        if let failed = lastFailedCredentialKey, failed == fingerprint {
            return false
        }
        didEmitTokens = true
        onTokensCaptured?(tokens)
        return true
    }

    func extractManualCredentialsIfReady() async -> CloudDriveTokens? {
        guard !isExtracting, !didEmitTokens else { return nil }
        isExtracting = true
        defer { isExtracting = false }
        guard let tokens = await extractCredentialsOnce(allowPartialBaidu: true), !didEmitTokens else {
            return nil
        }
        let fingerprint = Self.credentialFingerprint(tokens)
        if let failed = lastFailedCredentialKey, failed == fingerprint {
            return nil
        }
        didEmitTokens = true
        return tokens
    }

    private static func credentialFingerprint(_ tokens: CloudDriveTokens) -> String {
        "\(tokens.accessToken)|\(tokens.cookieHeaderValue ?? "")"
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased() else {
            decisionHandler(.allow)
            return
        }
        if scheme == "http" || scheme == "https" || scheme == "about" || scheme == "blob" || scheme == "data" {
            decisionHandler(.allow)
            return
        }
        if Self.allowedAppJumpSchemes.contains(scheme) {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.cancel)
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url {
            webView.load(URLRequest(url: url))
        }
        return nil
    }

    // MARK: - Credential Extraction

    func extractCredentialsOnce(allowPartialBaidu: Bool = false) async -> CloudDriveTokens? {
        guard let webView else { return nil }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let cookies: [HTTPCookie] = await withCheckedContinuation { cont in
            store.getAllCookies { list in
                cont.resume(returning: list)
            }
        }

        switch profile.provider {
        case .baiduPan:
            let targetURL = URL(string: "https://pan.baidu.com/api/list")!
            let baiduCookies = Self.matchingCookies(from: cookies, for: targetURL)
            let hasBDUSS = baiduCookies.contains { $0.name.uppercased() == "BDUSS" && !$0.value.isEmpty }
            guard hasBDUSS else { return nil }
            let hasSTOKEN = baiduCookies.contains { $0.name.uppercased() == "STOKEN" && !$0.value.isEmpty }
            if !hasSTOKEN, !didHopToPostLoginURL, let homeURL = profile.postLoginCheckURL {
                // Visit pan.baidu.com/disk/home once after passport login so Baidu mints pan-scoped STOKEN.
                didHopToPostLoginURL = true
                postHopPollCount = 0
                webView.load(URLRequest(url: homeURL))
                return nil
            }
            postHopPollCount += 1
            guard hasSTOKEN || (allowPartialBaidu && !isLoading) else { return nil }
            let cookieHeader = Self.applicableCookieHeader(from: cookies, for: targetURL)
            return BaiduPanClient.buildCookieTokens(cookieHeader: cookieHeader)

        case .quarkPan:
            let targetURL = URL(string: "https://drive-pc.quark.cn/1/clouddrive/file/download")!
            let quarkCookies = Self.matchingCookies(from: cookies, for: targetURL)
            let names = Set(quarkCookies.map { $0.name.lowercased() })
            let hasAuth = (names.contains("__pus") && names.contains("__puus"))
                || (names.contains("__puus") && names.contains("ctoken"))
            guard hasAuth else { return nil }
            let cookieHeader = Self.applicableCookieHeader(from: cookies, for: targetURL)
            return CloudDriveCookieAuthHelper.buildCookieTokens(provider: .quarkPan, cookieString: cookieHeader)

        case .cloud123:
            let js = """
            (function() {
              try {
                return localStorage.getItem('authorToken')
                  || localStorage.getItem('token')
                  || sessionStorage.getItem('authorToken')
                  || '';
              } catch (e) { return ''; }
            })()
            """
            let rawToken = (try? await webView.evaluateJavaScript(js)) as? String
            let cleaned = (rawToken ?? "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"' \n\r\t"))
            guard cleaned.count > 20 else { return nil }
            let pan123BaseDomains = ["123pan.com", "123pan.cn", "123865.com", "123684.com"]
            let now = Date()
            let panCookies = cookies.filter { cookie in
                guard !cookie.name.isEmpty, !cookie.value.isEmpty else { return false }
                if let expires = cookie.expiresDate, expires <= now { return false }
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                return pan123BaseDomains.contains { domain == $0 || domain.hasSuffix(".\($0)") }
            }
            let cookieHeader = Self.serializeScopedCookies(panCookies)
            return Cloud123Client.buildWebSessionTokens(
                bearerToken: cleaned,
                cookieHeader: cookieHeader.isEmpty ? nil : cookieHeader
            )

        default:
            return nil
        }
    }

    private static func matchingCookies(from cookies: [HTTPCookie], for targetURL: URL) -> [HTTPCookie] {
        guard let host = targetURL.host?.lowercased() else { return [] }
        let path = targetURL.path.isEmpty ? "/" : targetURL.path
        let isHTTPS = targetURL.scheme?.lowercased() == "https"
        let now = Date()
        return cookies.filter { cookie in
            guard !cookie.name.isEmpty, !cookie.value.isEmpty else { return false }
            if let expires = cookie.expiresDate, expires <= now { return false }
            if cookie.isSecure && !isHTTPS { return false }
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard !domain.isEmpty, host == domain || host.hasSuffix(".\(domain)") else { return false }
            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            if cookiePath == "/" { return true }
            return path == cookiePath || path.hasPrefix(cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/")
        }
    }

    private static func applicableCookieHeader(from cookies: [HTTPCookie], for targetURL: URL) -> String {
        serializeScopedCookies(matchingCookies(from: cookies, for: targetURL))
    }

    private static func serializeScopedCookies(_ cookies: [HTTPCookie]) -> String {
        // Sort ascending by domain specificity & path length so most-specific cookies win last.
        let ordered = cookies.sorted { lhs, rhs in
            let lDom = lhs.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).count
            let rDom = rhs.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).count
            if lDom != rDom { return lDom < rDom }
            let lPath = lhs.path.count
            let rPath = rhs.path.count
            if lPath != rPath { return lPath < rPath }
            return (!lhs.isHTTPOnly && rhs.isHTTPOnly)
        }
        var latestByName: [String: String] = [:]
        for cookie in ordered {
            latestByName[cookie.name] = cookie.value
        }
        return latestByName
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "; ")
    }
}

private struct CloudLoginWebViewRepresentable: UIViewRepresentable {
    let coordinator: CloudWebLoginCoordinator

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        if coordinator.profile.desktopUserAgent {
            webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36"
        }
        coordinator.webView = webView
        webView.load(URLRequest(url: coordinator.profile.loginURL))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

#else

/// Non-iOS fallback placeholder so multi-platform targets compile cleanly.
public struct CloudDriveWebLoginSheet: View {
    public let provider: CloudDriveProvider
    public let displayName: String
    public let rootPath: String
    public var onConnected: (CloudDriveAccount) -> Void

    public init(
        provider: CloudDriveProvider,
        displayName: String = "",
        rootPath: String = "/",
        onConnected: @escaping (CloudDriveAccount) -> Void = { _ in }
    ) {
        self.provider = provider
        self.displayName = displayName
        self.rootPath = rootPath
        self.onConnected = onConnected
    }

    public var body: some View {
        ContentUnavailableView("请使用 iOS 设备网页一键登录或手动粘贴凭证", systemImage: "safari")
    }
}

#endif
