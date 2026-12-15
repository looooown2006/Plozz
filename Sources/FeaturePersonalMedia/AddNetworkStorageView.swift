import SwiftUI
import UniformTypeIdentifiers
import MediaTransportCore
import MediaTransportCloudDrive
import MediaTransportLocal
import ProviderFnOS

/// Unified "添加网络存储" view matching the four storage categories (P068):
/// 1. 本机 (Local Files + Wi-Fi Transfer)
/// 2. 网盘 (Featured 夸克网盘 Card + 分享一键转存 + WebDAV + Baidu/123/Guangya/OneDrive/GDrive/Dropbox)
/// 3. 局域网存储 (SMB / FTP / NFS / SFTP)
/// 4. 媒体服务器 (Emby / Jellyfin / Plex / fnOS)
public struct AddNetworkStorageView: View {
    @Environment(\.dismiss) private var dismiss
    public var onSelectNativeShare: (() -> Void)?
    public var onSelectNativeServer: (() -> Void)?

    @State private var selectedCloudProvider: CloudDriveProvider?
    @State private var showingQuarkSignIn = false
    @State private var showingQuarkShareImport = false
    @State private var showingWiFiTransfer = false
    @State private var showingFnOSSignIn = false
    @State private var showingLocalFileImporter = false
    @State private var connectedCloudAccounts: [CloudDriveAccount] = []
    @State private var cloudCountsByProvider: [CloudDriveProvider: Int] = [:]
    @State private var connectedFnOSAccounts: [FnOSServerAccount] = []
    @State private var localSources: [LocalMediaSource] = []
    @State private var statusBanner: String?

    public init(
        onSelectNativeShare: (() -> Void)? = nil,
        onSelectNativeServer: (() -> Void)? = nil
    ) {
        self.onSelectNativeShare = onSelectNativeShare
        self.onSelectNativeServer = onSelectNativeServer
    }

    public var body: some View {
        List {
            if let statusBanner {
                Section {
                    Label(statusBanner, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.subheadline)
                }
            }

            localSection
            cloudDriveSection
            lanStorageSection
            mediaServerSection
        }
        .navigationTitle("添加网络存储")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            await reloadAccounts()
        }
        .onReceive(NotificationCenter.default.publisher(for: .plozzCloudAccountsDidChange)) { _ in
            Task { await reloadAccounts() }
        }
        .sheet(isPresented: $showingQuarkSignIn) {
            NavigationStack {
                QuarkPanSignInSheet { account in
                    statusBanner = "已连接夸克网盘：\(account.displayName)"
                    Task { await reloadAccounts() }
                }
            }
        }
        .sheet(isPresented: $showingQuarkShareImport) {
            NavigationStack {
                QuarkPanShareImportSheet { result in
                    statusBanner = "夸克分享已转存 \(result.savedCount) 项"
                }
            }
        }
        .sheet(item: $selectedCloudProvider) { provider in
            NavigationStack {
                if provider == .quarkPan {
                    QuarkPanSignInSheet { account in
                        statusBanner = "已连接夸克网盘：\(account.displayName)"
                        Task { await reloadAccounts() }
                    }
                } else {
                    CloudDriveSignInSheet(provider: provider) { account in
                        statusBanner = "已连接 \(provider.displayName)：\(account.displayName)"
                        Task { await reloadAccounts() }
                    }
                }
            }
        }
        .sheet(isPresented: $showingWiFiTransfer, onDismiss: {
            Task { await reloadAccounts() }
        }) {
            NavigationStack {
                WiFiTransferSheetView()
            }
        }
        .sheet(isPresented: $showingFnOSSignIn) {
            NavigationStack {
                FnOSSignInSheetView { account in
                    statusBanner = "已连接飞牛服务器：\(account.displayName)"
                    Task { await reloadAccounts() }
                }
            }
        }
        #if os(iOS)
        .fileImporter(
            isPresented: $showingLocalFileImporter,
            allowedContentTypes: [.movie, .audio, .image, .folder, .item],
            allowsMultipleSelection: true
        ) { result in
            Task {
                await handleLocalImport(result)
            }
        }
        #endif
    }

    // MARK: - Sections

    private var localSection: some View {
        Section("本机") {
            #if os(iOS)
            Button {
                showingLocalFileImporter = true
            } label: {
                Label("添加本机文件", systemImage: "folder.badge.plus")
            }
            #endif

            Button {
                showingWiFiTransfer = true
            } label: {
                Label("Wi-Fi 传输", systemImage: "wifi")
            }

            ForEach(localSources) { source in
                HStack {
                    Label(source.displayName, systemImage: "internaldrive")
                    Spacer()
                    Text("已添加")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var cloudDriveSection: some View {
        Section("网盘") {
            quarkFeaturedCard

            Button {
                triggerNativeShare()
            } label: {
                Label("WebDAV", systemImage: "globe")
            }

            ForEach(CloudDriveProvider.allCases.filter { $0 != .quarkPan }) { provider in
                Button {
                    selectedCloudProvider = provider
                } label: {
                    HStack {
                        Label(provider.displayName, systemImage: provider.systemImage)
                        Spacer()
                        let count = cloudCountsByProvider[provider] ?? 0
                        if count > 0 {
                            Text("已连接 \(count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var quarkFeaturedCard: some View {
        let quarkCount = cloudCountsByProvider[.quarkPan] ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "cloud.bolt.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text("夸克网盘")
                        .font(.headline)
                    Text("扫码 / Cookie 登录 · 4K 原画直链播放")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if quarkCount > 0 {
                    Text("已连接 \(quarkCount)")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.blue.opacity(0.14), in: Capsule())
                        .foregroundStyle(.blue)
                }
            }

            HStack(spacing: 10) {
                Button {
                    showingQuarkSignIn = true
                } label: {
                    Label("一键登录", systemImage: "bolt.fill")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(PersonalMediaButtonTheme.primaryBlue)
                .foregroundStyle(.white)

                Button {
                    showingQuarkShareImport = true
                } label: {
                    Label("分享一键转存", systemImage: "link.badge.plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 6)
    }

    private var lanStorageSection: some View {
        Section("局域网存储") {
            Button {
                triggerNativeShare()
            } label: {
                Label("SMB（电脑 / NAS 共享文件夹）", systemImage: "externaldrive.connected.to.line.below")
            }

            Button {
                triggerNativeShare()
            } label: {
                Label("FTP / SFTP / NFS", systemImage: "network")
            }
        }
    }

    private var mediaServerSection: some View {
        Section("媒体服务器") {
            Button {
                triggerNativeServer()
            } label: {
                Label("Emby / Jellyfin / Plex", systemImage: "play.tv")
            }

            Button {
                showingFnOSSignIn = true
            } label: {
                HStack {
                    Label("飞牛（fnOS）", systemImage: "server.rack")
                    Spacer()
                    if !connectedFnOSAccounts.isEmpty {
                        Text("已连接 \(connectedFnOSAccounts.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func triggerNativeShare() {
        if let onSelectNativeShare {
            onSelectNativeShare()
        } else {
            dismiss()
            NotificationCenter.default.post(name: .plozzRequestAddNativeSource, object: "share")
        }
    }

    private func triggerNativeServer() {
        if let onSelectNativeServer {
            onSelectNativeServer()
        } else {
            dismiss()
            NotificationCenter.default.post(name: .plozzRequestAddNativeSource, object: "server")
        }
    }

    private func reloadAccounts() async {
        let clouds = await CloudDriveAccountStore.shared.accounts()
        connectedCloudAccounts = clouds
        var counts: [CloudDriveProvider: Int] = [:]
        for account in clouds {
            counts[account.provider, default: 0] += 1
        }
        cloudCountsByProvider = counts
        connectedFnOSAccounts = await FnOSAccountStore.shared.accounts()
        localSources = await LocalMediaSourceStore.shared.sources()
    }

    private func handleLocalImport(_ result: Result<[URL], Error>) async {
        switch result {
        case .success(let urls):
            var importedCount = 0
            var failedCount = 0
            for url in urls {
                // Single security-scoped resource lifecycle per URL (B085).
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed { url.stopAccessingSecurityScopedResource() }
                }
                let isDirectory: Bool = await Task.detached(priority: .userInitiated) {
                    var isDir: ObjCBool = false
                    let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                    return exists && isDir.boolValue
                }.value

                do {
                    if isDirectory {
                        _ = try await LocalMediaSourceStore.shared.addFolder(url: url)
                    } else {
                        _ = try await LocalMediaSourceStore.shared.importFile(from: url)
                    }
                    importedCount += 1
                } catch {
                    failedCount += 1
                }
            }
            if importedCount > 0 && failedCount == 0 {
                statusBanner = "已导入 \(importedCount) 项到本机媒体库"
                NotificationCenter.default.post(name: .plozzCloudAccountsDidChange, object: nil)
                await reloadAccounts()
            } else if importedCount > 0 {
                statusBanner = "已导入 \(importedCount) 项，\(failedCount) 项失败"
                NotificationCenter.default.post(name: .plozzCloudAccountsDidChange, object: nil)
                await reloadAccounts()
            } else if failedCount > 0 {
                statusBanner = "导入失败，请检查文件权限"
            }
        case .failure(let error):
            statusBanner = "导入失败：\(error.localizedDescription)"
        }
    }
}

/// Interactive one-tap web login + Cookie/Token + OAuth2 sign-in sheet for Baidu Pan, 123 Pan,
/// Guangya, OneDrive, Google Drive, and Dropbox.
public struct CloudDriveSignInSheet: View {
    public let provider: CloudDriveProvider
    public var onConnected: (CloudDriveAccount) -> Void

    private enum LoginMode: String, CaseIterable, Identifiable {
        case webOneTap = "一键登录"
        case manualCredential = "Cookie / Token"
        case openPlatform = "开放平台"

        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var displayName: String
    @State private var rootPath = "/"
    @State private var loginMode: LoginMode
    @State private var showingWebLogin = false
    @State private var clientID = ""
    @State private var clientSecret = ""
    @State private var manualAccessToken = ""
    @State private var manualRefreshToken = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var pendingWebConnectedAccount: CloudDriveAccount?

    private var supportsBuiltInWebLogin: Bool {
        CloudDriveWebLoginProfile.profile(for: provider) != nil
    }

    private var availableModes: [LoginMode] {
        supportsBuiltInWebLogin ? [.webOneTap, .manualCredential, .openPlatform] : [.openPlatform, .manualCredential]
    }

    public init(provider: CloudDriveProvider, onConnected: @escaping (CloudDriveAccount) -> Void) {
        self.provider = provider
        self.onConnected = onConnected
        _displayName = State(initialValue: provider.displayName)
        let hasWeb = CloudDriveWebLoginProfile.profile(for: provider) != nil
        _loginMode = State(initialValue: hasWeb ? .webOneTap : .openPlatform)
    }

    public var body: some View {
        if provider == .quarkPan {
            QuarkPanSignInSheet(onConnected: onConnected)
        } else {
            standardOAuthForm
        }
    }

    private var standardOAuthForm: some View {
        Form {
            Section("基本信息") {
                TextField("显示名称", text: $displayName)
                TextField("根目录路径（默认 /）", text: $rootPath)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            }

            Section("登录方式") {
                Picker("登录方式", selection: $loginMode) {
                    ForEach(availableModes) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            if loginMode == .webOneTap {
                Section {
                    Button {
                        showingWebLogin = true
                    } label: {
                        HStack(spacing: 8) {
                            Spacer()
                            Image(systemName: "bolt.fill")
                            Text("打开\(provider.displayName)一键登录")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(PersonalMediaButtonTheme.primaryBlue)
                    .foregroundStyle(.white)
                } header: {
                    Text("免配置快捷登录（推荐）")
                } footer: {
                    Text(CloudDriveWebLoginProfile.profile(for: provider)?.helperTip ?? "无需填写任何 AppKey，在内置网页完成登录后自动连接。")
                }
            } else if loginMode == .manualCredential {
                Section {
                    SecureField(provider == .baiduPan ? "粘贴 Cookie（含 BDUSS）或 Access Token" : "Access Token", text: $manualAccessToken)
                    if provider != .baiduPan {
                        SecureField("Refresh Token（可选）", text: $manualRefreshToken)
                    }
                } header: {
                    Text(provider == .baiduPan ? "Cookie / Token 凭证" : "Token 凭证")
                }
            } else {
                Section("开放平台应用配置（高级）") {
                    TextField("Client ID / AppKey", text: $clientID)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .autocorrectionDisabled()
                    SecureField("Client Secret / SecretKey（可选）", text: $clientSecret)
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }

            if loginMode != .webOneTap {
                Section {
                    Button {
                        Task { await signIn() }
                    } label: {
                        HStack {
                            Spacer()
                            if isSubmitting {
                                ProgressView()
                            } else {
                                Text(loginMode == .manualCredential ? "保存并验证连接" : "前往 \(provider.displayName) OAuth 登录")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(PersonalMediaButtonTheme.primaryBlue)
                    .foregroundStyle(.white)
                    .disabled(isSubmitting)
                }
            }
        }
        .navigationTitle("连接 \(provider.displayName)")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
        }
        .onChange(of: loginMode) { _, _ in
            errorMessage = nil
        }
        .sheet(isPresented: $showingWebLogin, onDismiss: {
            if let account = pendingWebConnectedAccount {
                pendingWebConnectedAccount = nil
                onConnected(account)
                dismiss()
            }
        }) {
            NavigationStack {
                CloudDriveWebLoginSheet(
                    provider: provider,
                    displayName: displayName,
                    rootPath: rootPath
                ) { account in
                    pendingWebConnectedAccount = account
                }
            }
        }
    }

    private func signIn() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        do {
            let tokens: CloudDriveTokens
            if loginMode == .manualCredential {
                let trimmed = manualAccessToken.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else {
                    errorMessage = provider == .baiduPan ? "请填写 Cookie（含 BDUSS）或 Access Token" : "请填写 Access Token"
                    return
                }
                if provider == .baiduPan && trimmed.uppercased().contains("BDUSS=") {
                    tokens = BaiduPanClient.buildCookieTokens(cookieHeader: trimmed)
                } else {
                    let trimmedRefresh = manualRefreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    tokens = CloudDriveTokens(
                        accessToken: trimmed,
                        refreshToken: trimmedRefresh.isEmpty ? nil : trimmedRefresh
                    )
                }
            } else {
                let resolvedConfig = resolvedOAuthConfig()
                guard let config = resolvedConfig else {
                    errorMessage = supportsBuiltInWebLogin
                        ? "开放平台模式需填写 Client ID，建议切回「一键登录」免配置直接登录。"
                        : "请填写 \(provider.displayName) Client ID，或切换为手动 Token 登录。"
                    return
                }
                let oauth = CloudDriveOAuthClient()
                if provider == .cloud123 {
                    guard let secret = config.clientSecret, !secret.isEmpty else {
                        errorMessage = "123 云盘开放平台模式需要填写 Client Secret，建议切回「一键登录」。"
                        return
                    }
                    tokens = try await oauth.requestClientCredentialsToken(
                        provider: .cloud123,
                        clientID: config.clientID,
                        clientSecret: secret
                    )
                } else {
                    #if canImport(AuthenticationServices) && os(iOS)
                    let state = UUID().uuidString
                    let pkce = CloudDriveOAuthClient.PKCEPair.generate()
                    let authURL = try oauth.authorizationURL(config: config, state: state, pkce: pkce)
                    let callbackScheme = URL(string: config.redirectURI)?.scheme ?? "plozz"
                    let presenter = CloudDriveWebAuthPresenter()
                    let callbackURL = try await presenter.authenticate(url: authURL, callbackURLScheme: callbackScheme)
                    let code = try oauth.parseAuthorizationCode(from: callbackURL, expectedState: state)
                    tokens = try await oauth.exchangeCode(code, config: config, pkceVerifier: pkce.verifier)
                    #else
                    errorMessage = "当前平台不支持交互式网页登录，请使用手动 Token 模式"
                    return
                    #endif
                }
            }

            let client = CloudDriveClientFactory.makeClient(for: provider)
            let remoteUserName = try? await client.fetchUserDisplayName(tokens: tokens)
            let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedRoot = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedClientID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
            let account = CloudDriveAccount(
                provider: provider,
                displayName: trimmedName.isEmpty ? provider.displayName : trimmedName,
                userName: remoteUserName,
                rootPath: trimmedRoot.isEmpty ? "/" : trimmedRoot,
                customClientID: trimmedClientID.isEmpty ? nil : trimmedClientID
            )
            try await CloudDriveAccountStore.shared.save(account: account, tokens: tokens)
            NotificationCenter.default.post(name: .plozzCloudAccountsDidChange, object: nil)
            onConnected(account)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func resolvedOAuthConfig() -> CloudDriveOAuthConfig? {
        let trimmedID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedID.isEmpty {
            return CloudDriveOAuthConfig(
                provider: provider,
                clientID: trimmedID,
                clientSecret: trimmedSecret.isEmpty ? nil : trimmedSecret,
                redirectURI: "plozz://oauth/\(provider.rawValue)"
            )
        }
        return CloudDriveOAuthConfig.fromBundle(provider: provider)
    }
}

/// Local Wi-Fi transfer UI allowing wireless browser upload into the iPhone's local library.
public struct WiFiTransferSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var server = WiFiTransferServer()

    public init() {}

    public var body: some View {
        List {
            Section("无线传片服务") {
                if server.isRunning, let url = server.serverURLString {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("在电脑浏览器中打开以下地址即可拖拽上传：")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(url)
                            .font(.title3.monospaced().bold())
                            #if os(iOS)
                            .textSelection(.enabled)
                            #endif
                        Text("请保持手机与电脑处于同一 Wi-Fi，传输期间勿关闭此页面。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                } else {
                    Text("正在启动局域网传输服务…")
                        .foregroundStyle(.secondary)
                }

                if let error = server.lastError {
                    Text(error).foregroundStyle(.red).font(.footnote)
                }
            }

            if let upload = server.activeUpload {
                Section("正在接收") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(upload.fileName).font(.subheadline.weight(.medium)).lineLimit(1)
                            Spacer()
                            Text("\(Int(upload.fraction * 100))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: upload.fraction)
                    }
                    .padding(.vertical, 4)
                }
            }

            if !server.uploadedFiles.isEmpty {
                Section("本次已接收文件（\(server.uploadedFiles.count)）") {
                    ForEach(server.uploadedFiles) { file in
                        HStack {
                            Text(file.fileName)
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: file.byteSize, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Wi-Fi 传输")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("完成") {
                    dismiss()
                }
            }
        }
        .onAppear {
            if !server.isRunning {
                server.start()
            }
        }
        .onDisappear {
            let hadUploads = !server.uploadedFiles.isEmpty
            if server.isRunning {
                server.stop()
            }
            if hadUploads {
                NotificationCenter.default.post(name: .plozzCloudAccountsDidChange, object: nil)
            }
        }
    }
}

/// fnOS (飞牛影视) server sign-in sheet.
public struct FnOSSignInSheetView: View {
    public var onConnected: (FnOSServerAccount) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var displayName = "飞牛影视"
    @State private var serverURLString = "http://"
    @State private var username = ""
    @State private var password = ""
    @State private var isLoading = false
    @State private var errorMessage: String?

    public init(onConnected: @escaping (FnOSServerAccount) -> Void) {
        self.onConnected = onConnected
    }

    public var body: some View {
        Form {
            Section("飞牛（fnOS）服务器") {
                TextField("名称", text: $displayName)
                TextField("服务器地址（如 http://192.168.1.10:5666）", text: $serverURLString)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .autocorrectionDisabled()
                TextField("用户名", text: $username)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                SecureField("密码", text: $password)
            }

            if let errorMessage {
                Section {
                    Text(errorMessage).foregroundStyle(.red).font(.footnote)
                }
            }

            Section {
                Button {
                    Task { await connect() }
                } label: {
                    HStack {
                        Spacer()
                        if isLoading { ProgressView() } else { Text("登录并连接").fontWeight(.semibold) }
                        Spacer()
                    }
                }
                .disabled(isLoading || username.isEmpty || password.isEmpty)
            }
        }
        .navigationTitle("连接飞牛影视")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
        }
    }

    private func connect() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        guard let url = URL(string: serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme != nil, url.host != nil else {
            errorMessage = "请输入有效的服务器地址"
            return
        }

        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDisplay = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let client = FnOSClient()
            let token = try await client.signIn(baseURL: url, username: trimmedUser, password: password)
            let account = FnOSServerAccount(
                displayName: trimmedDisplay.isEmpty ? "飞牛影视" : trimmedDisplay,
                baseURL: url,
                username: trimmedUser
            )
            try await FnOSAccountStore.shared.save(account: account, token: token)
            NotificationCenter.default.post(name: .plozzCloudAccountsDidChange, object: nil)
            onConnected(account)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
