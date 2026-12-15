import SwiftUI
import MediaTransportCore
import MediaTransportCloudDrive
import MediaTransportLocal
import ProviderFnOS
#if canImport(CoreImage)
import CoreImage
import CoreImage.CIFilterBuiltins
#endif
#if canImport(UIKit)
import UIKit
#endif

// MARK: - N068: Quark Pan QR / Cookie Auth Sheet

/// Dedicated Quark Pan (夸克网盘) authentication sheet supporting mobile QR-code scanning
/// (`QuarkPanQRLoginService`) and manual Cookie login (`CloudDriveCookieAuthHelper`),
/// with live SVIP tier and storage quota verification (N068).
public struct QuarkPanSignInSheet: View {
    public var onConnected: (CloudDriveAccount) -> Void

    private enum AuthTab: String, CaseIterable, Identifiable {
        case webOneTap = "一键登录"
        case qrCode = "扫码登录"
        case cookie = "Cookie"

        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var authTab: AuthTab = .webOneTap
    @State private var showingWebLogin = false
    @State private var displayName = "夸克网盘"
    @State private var rootPath = "/"
    @State private var cookieInput = ""
    @State private var isSubmitting = false
    @State private var statusText: String?
    @State private var errorMessage: String?

    // QR Code session state
    @State private var qrSession: QuarkPanQRSession?
    @State private var qrStatusLabel = "正在获取二维码…"
    @State private var qrPollTask: Task<Void, Never>?
    @State private var pendingWebConnectedAccount: CloudDriveAccount?

    public init(onConnected: @escaping (CloudDriveAccount) -> Void = { _ in }) {
        self.onConnected = onConnected
    }

    public var body: some View {
        Form {
            basicInfoSection
            authModePickerSection
            if authTab == .webOneTap {
                webOneTapSection
            } else if authTab == .qrCode {
                qrLoginSection
            } else {
                cookieLoginSection
            }
            if let statusText {
                Section {
                    Label(statusText, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.footnote)
                }
            }
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }
        }
        .navigationTitle("连接夸克网盘")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
        }
        .onAppear {
            if authTab == .qrCode && qrSession == nil {
                startQRSession()
            }
        }
        .onChange(of: authTab) { _, nextTab in
            errorMessage = nil
            if nextTab == .qrCode {
                // Restart polling if the poll task was cancelled when switching away from QR tab (fixes PM-04).
                if qrSession == nil || qrSession?.isExpired == true || qrPollTask == nil {
                    startQRSession()
                }
            } else {
                qrPollTask?.cancel()
                qrPollTask = nil
            }
        }
        .onDisappear {
            qrPollTask?.cancel()
            qrPollTask = nil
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
                    provider: .quarkPan,
                    displayName: displayName,
                    rootPath: rootPath
                ) { account in
                    pendingWebConnectedAccount = account
                }
            }
        }
    }

    private var webOneTapSection: some View {
        Section {
            Button {
                showingWebLogin = true
            } label: {
                HStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "bolt.fill")
                    Text("打开夸克网盘一键登录")
                        .fontWeight(.semibold)
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(PersonalMediaButtonTheme.primaryBlue)
            .foregroundStyle(.white)
        } header: {
            Text("内置网页快捷登录（推荐）")
        } footer: {
            Text("支持短信验证码、账号密码或跳转夸克 App 快捷登录，登录完成后自动保存凭证并连接。")
        }
    }

    private var basicInfoSection: some View {
        Section("基本信息") {
            TextField("显示名称", text: $displayName)
            TextField("根目录路径（默认 /）", text: $rootPath)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
        }
    }

    private var authModePickerSection: some View {
        Section("登录方式") {
            Picker("方式", selection: $authTab) {
                ForEach(AuthTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    private var qrLoginSection: some View {
        Section {
            VStack(spacing: 14) {
                if let qrSession {
                    QuarkQRCodeGraphicView(urlString: qrSession.qrCodeURL.absoluteString)
                        .frame(width: 196, height: 196)
                        .padding(10)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    ProgressView()
                        .frame(width: 196, height: 196)
                }

                Text(qrStatusLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                HStack(spacing: 12) {
                    Button("刷新二维码") {
                        startQRSession()
                    }
                    .buttonStyle(.bordered)

                    #if os(iOS)
                    if let url = qrSession?.qrCodeURL {
                        Button("跳转夸克 App") {
                            openURL(url)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(PersonalMediaButtonTheme.primaryBlue)
                        .foregroundStyle(.white)

                        Button("复制链接") {
                            UIPasteboard.general.string = url.absoluteString
                            statusText = "已复制扫码链接"
                        }
                        .buttonStyle(.bordered)
                    }
                    #endif
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        } header: {
            Text("夸克 App 扫码授权")
        } footer: {
            Text("打开手机夸克 App 扫一扫上方二维码并确认登录。")
        }
    }

    private var cookieLoginSection: some View {
        Section {
            #if os(tvOS)
            TextField("粘贴夸克网盘 Cookie", text: $cookieInput)
            #else
            TextEditor(text: $cookieInput)
                .frame(minHeight: 100)
                .font(.caption.monospaced())
            #endif

            #if os(iOS)
            Button {
                if let clip = UIPasteboard.general.string, !clip.isEmpty {
                    cookieInput = clip
                }
            } label: {
                Label("从剪贴板粘贴 Cookie", systemImage: "doc.on.clipboard")
            }
            #endif

            Button {
                Task { await verifyAndSaveCookie() }
            } label: {
                HStack {
                    Spacer()
                    if isSubmitting {
                        ProgressView()
                    } else {
                        Text("验证并连接夸克网盘").fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(isSubmitting || cookieInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } header: {
            Text("Cookie 凭证")
        } footer: {
            Text("在浏览器登录 pan.quark.cn 后复制包含 __pus / __puus 的请求 Cookie。")
        }
    }

    private func startQRSession() {
        qrPollTask?.cancel()
        qrSession = nil
        errorMessage = nil
        qrStatusLabel = "正在获取二维码…"

        qrPollTask = Task { @MainActor in
            let service = QuarkPanQRLoginService()
            do {
                let session = try await service.createQRSession()
                guard !Task.isCancelled else { return }
                qrSession = session
                qrStatusLabel = "请使用夸克 App 扫描二维码"

                while !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    guard !Task.isCancelled else { return }
                    let status = try await service.pollStatus(session: session)
                    switch status {
                    case .pending:
                        qrStatusLabel = "等待扫码中…"
                    case .scanned:
                        qrStatusLabel = "已扫码，请在手机上点击确认登录"
                    case .confirmed(let tokens):
                        qrStatusLabel = "登录确认成功，正在获取账号信息…"
                        await finalizeConnection(tokens: tokens)
                        return
                    case .expired:
                        qrStatusLabel = "二维码已过期，请点击刷新"
                        return
                    case .failed(let message):
                        errorMessage = message
                        qrStatusLabel = "扫码登录失败"
                        return
                    }
                }
            } catch {
                if !Task.isCancelled {
                    errorMessage = error.localizedDescription
                    qrStatusLabel = "获取二维码失败"
                }
            }
        }
    }

    private func verifyAndSaveCookie() async {
        let raw = cookieInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else {
            errorMessage = "请先填入夸克网盘 Cookie"
            return
        }
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        let tokens = CloudDriveCookieAuthHelper.buildCookieTokens(
            provider: .quarkPan,
            cookieString: raw
        )
        await finalizeConnection(tokens: tokens)
    }

    private func finalizeConnection(tokens: CloudDriveTokens) async {
        isSubmitting = true
        defer { isSubmitting = false }
        let client = QuarkPanClient()
        do {
            let member = try await client.fetchMemberInfo(tokens: tokens)
            let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedRoot = rootPath.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = trimmedName.isEmpty ? "夸克网盘" : trimmedName
            let account = CloudDriveAccount(
                provider: .quarkPan,
                displayName: label,
                userName: member.nickname,
                rootPath: trimmedRoot.isEmpty ? "/" : trimmedRoot
            )
            try await CloudDriveAccountStore.shared.saveDeduplicated(account: account, tokens: tokens)
            NotificationCenter.default.post(name: .plozzCloudAccountsDidChange, object: nil)
            statusText = "已连接 \(member.nickname ?? label)（\(member.vipTier.displayName)）"
            onConnected(account)
            dismiss()
        } catch {
            errorMessage = "凭证验证失败：\(error.localizedDescription)"
        }
    }
}

private struct QuarkQRCodeGraphicView: View {
    let urlString: String

    var body: some View {
        #if canImport(CoreImage)
        if let cgImage = generateQRCode(from: urlString) {
            Image(decorative: cgImage, scale: 1.0)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        } else {
            Image(systemName: "qrcode")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.black)
                .padding(24)
        }
        #else
        Image(systemName: "qrcode")
            .resizable()
            .scaledToFit()
            .foregroundStyle(.black)
            .padding(24)
        #endif
    }

    #if canImport(CoreImage)
    private func generateQRCode(from string: String) -> CGImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        return context.createCGImage(scaled, from: scaled.extent)
    }
    #endif
}

// MARK: - N068: Quark Pan Share-Link One-Tap Save Sheet

/// One-tap Quark Pan share-link parser, previewer, and saver sheet (`QuarkPanShareService`, N068).
public struct QuarkPanShareImportSheet: View {
    public var initialShareText: String
    public var preferredAccount: CloudDriveAccount?
    public var onSaved: ((QuarkPanSaveTaskResult) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var shareInput: String
    @State private var targetRelativePath = ""
    @State private var quarkAccounts: [CloudDriveAccount] = []
    @State private var selectedAccountID: String?
    @State private var parsedShare: QuarkPanParsedShare?
    @State private var shareSession: QuarkPanShareSession?
    @State private var previewItems: [QuarkPanShareFileItem] = []
    @State private var selectedFIDs: Set<String> = []
    @State private var previewGeneration: UInt64 = 0
    @State private var previewBoundInput: String = ""
    @State private var previewBoundAccountID: String?
    @State private var isLoading = false
    @State private var isSaving = false
    @State private var resultBanner: String?
    @State private var errorMessage: String?

    public init(
        initialShareText: String = "",
        preferredAccount: CloudDriveAccount? = nil,
        onSaved: ((QuarkPanSaveTaskResult) -> Void)? = nil
    ) {
        self.initialShareText = initialShareText
        self.preferredAccount = preferredAccount
        self.onSaved = onSaved
        _shareInput = State(initialValue: initialShareText)
    }

    private var selectedAccount: CloudDriveAccount? {
        if let id = selectedAccountID {
            return quarkAccounts.first { $0.id == id }
        }
        return preferredAccount ?? quarkAccounts.first
    }

    public var body: some View {
        Form {
            shareInputSection
            accountAndTargetSection
            if !previewItems.isEmpty {
                previewItemsSection
            }
            if let resultBanner {
                Section {
                    Label(resultBanner, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.footnote)
                }
            }
            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }
            actionSection
        }
        .navigationTitle("夸克分享一键转存")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
        }
        .task {
            let all = await CloudDriveAccountStore.shared.accounts()
            quarkAccounts = all.filter { $0.provider == .quarkPan }
            selectedAccountID = preferredAccount?.id ?? quarkAccounts.first?.id
            if !shareInput.isEmpty {
                parsedShare = QuarkPanShareService.parseShareLink(shareInput)
            }
        }
        .onChange(of: shareInput) { _, newValue in
            previewGeneration &+= 1
            parsedShare = QuarkPanShareService.parseShareLink(newValue)
            shareSession = nil
            previewItems = []
            selectedFIDs = []
            previewBoundInput = ""
            previewBoundAccountID = nil
        }
        .onChange(of: selectedAccountID) { _, _ in
            previewGeneration &+= 1
            shareSession = nil
            previewItems = []
            selectedFIDs = []
            previewBoundInput = ""
            previewBoundAccountID = nil
        }
    }

    private var shareInputSection: some View {
        Section("分享链接或口令") {
            #if os(tvOS)
            TextField("粘贴 https://pan.quark.cn/s/... 链接与提取码", text: $shareInput)
            #else
            TextEditor(text: $shareInput)
                .frame(minHeight: 72)
                .font(.subheadline)
            #endif

            HStack {
                #if os(iOS)
                Button {
                    if let clip = UIPasteboard.general.string {
                        shareInput = clip
                    }
                } label: {
                    Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)
                #endif

                Spacer()

                if let parsed = parsedShare {
                    Label("已识别：\(parsed.pwdID)", systemImage: "checkmark.seal.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
        }
    }

    private var accountAndTargetSection: some View {
        Section("转存目标") {
            if quarkAccounts.isEmpty {
                Text("请先连接至少一个夸克网盘账号")
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            } else {
                Picker("目标账号", selection: Binding(
                    get: { selectedAccountID ?? quarkAccounts.first?.id ?? "" },
                    set: { selectedAccountID = $0 }
                )) {
                    ForEach(quarkAccounts) { acc in
                        Text(acc.displayName).tag(acc.id)
                    }
                }
                TextField("目标子目录（留空存到根目录）", text: $targetRelativePath)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            }
        }
    }

    private var previewItemsSection: some View {
        Section("分享内容（已选 \(selectedFIDs.count)/\(previewItems.count)）") {
            ForEach(previewItems) { item in
                Button {
                    if selectedFIDs.contains(item.fid) {
                        selectedFIDs.remove(item.fid)
                    } else {
                        selectedFIDs.insert(item.fid)
                    }
                } label: {
                    HStack {
                        Image(systemName: selectedFIDs.contains(item.fid) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selectedFIDs.contains(item.fid) ? PersonalMediaButtonTheme.primaryBlue : .secondary)
                        Image(systemName: item.isDirectory ? "folder.fill" : "film")
                            .foregroundStyle(.blue)
                        Text(item.fileName)
                            .lineLimit(1)
                            .foregroundStyle(.primary)
                        Spacer()
                        if item.sizeBytes > 0 {
                            Text(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var actionSection: some View {
        Section {
            Button {
                Task { await previewShareFiles() }
            } label: {
                HStack {
                    Spacer()
                    if isLoading { ProgressView() } else { Text("解析并预览文件列表") }
                    Spacer()
                }
            }
            .disabled(isLoading || isSaving || parsedShare == nil || selectedAccount == nil)

            Button {
                Task { await performSave() }
            } label: {
                HStack {
                    Spacer()
                    if isSaving {
                        ProgressView()
                    } else {
                        Text(previewItems.isEmpty ? "一键转存全部文件" : "转存所选 \(selectedFIDs.count) 项")
                            .fontWeight(.semibold)
                    }
                    Spacer()
                }
            }
            .disabled(isLoading || isSaving || parsedShare == nil || selectedAccount == nil || (!previewItems.isEmpty && selectedFIDs.isEmpty))
        }
    }

    private func previewShareFiles() async {
        guard let parsed = parsedShare, let account = selectedAccount else { return }
        let capturedGen = previewGeneration
        let capturedInput = shareInput
        let capturedAccountID = account.id
        guard let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else {
            if previewGeneration == capturedGen {
                errorMessage = "账号凭证失效，请重新登录"
            }
            return
        }
        guard previewGeneration == capturedGen, selectedAccount?.id == capturedAccountID else { return }
        isLoading = true
        errorMessage = nil
        defer {
            if previewGeneration == capturedGen {
                isLoading = false
            }
        }
        let service = QuarkPanShareService()
        do {
            let session = try await service.fetchShareToken(
                pwdID: parsed.pwdID,
                passcode: parsed.passcode,
                tokens: tokens
            )
            guard previewGeneration == capturedGen, selectedAccount?.id == capturedAccountID else { return }
            let files = try await service.listSharedFiles(
                pwdID: parsed.pwdID,
                stoken: session.stoken,
                tokens: tokens
            )
            // Guard against stale async responses overwriting newer edited share input or account (fixes PM-05).
            guard previewGeneration == capturedGen,
                  shareInput == capturedInput,
                  selectedAccount?.id == capturedAccountID else {
                return
            }
            shareSession = session
            previewItems = files
            selectedFIDs = Set(files.map(\.fid))
            previewBoundInput = capturedInput
            previewBoundAccountID = capturedAccountID
        } catch {
            if previewGeneration == capturedGen {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func performSave() async {
        guard let account = selectedAccount else { return }
        guard let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else {
            errorMessage = "账号凭证失效，请重新登录"
            return
        }
        isSaving = true
        errorMessage = nil
        resultBanner = nil
        defer { isSaving = false }

        let service = QuarkPanShareService()
        let client = QuarkPanClient()
        let cleanedTarget = targetRelativePath.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            let result: QuarkPanSaveTaskResult
            if let session = shareSession,
               !previewItems.isEmpty,
               previewBoundInput == shareInput,
               previewBoundAccountID == account.id {
                let chosen = previewItems.filter { selectedFIDs.contains($0.fid) }
                let destFID = try await client.ensureFolderPath(
                    relativePath: cleanedTarget,
                    rootPath: account.rootPath,
                    tokens: tokens
                )
                result = try await service.saveSharedFiles(
                    pwdID: session.pwdID,
                    stoken: session.stoken,
                    items: chosen,
                    toParentFID: destFID,
                    tokens: tokens,
                    pollUntilComplete: true
                )
            } else {
                result = try await service.oneTapSave(
                    shareInput: shareInput,
                    toRelativePath: cleanedTarget,
                    rootPath: account.rootPath,
                    tokens: tokens
                )
            }
            resultBanner = "转存成功，共保存 \(result.savedCount) 项"
            onSaved?(result)
        } catch {
            errorMessage = "转存失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - Quark Pan Recycle Bin View

/// Recycle bin browser and recovery view for Quark Pan accounts.
public struct QuarkPanRecycleBinView: View {
    public let account: CloudDriveAccount

    @State private var items: [QuarkPanRecycleBinEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var statusMessage: String?

    public init(account: CloudDriveAccount) {
        self.account = account
    }

    public var body: some View {
        List {
            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.footnote)
                }
            }
            if isLoading {
                ProgressView("正在读取夸克回收站…")
            } else if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.footnote)
            } else if items.isEmpty {
                ContentUnavailableView("回收站为空", systemImage: "trash")
            } else {
                ForEach(items) { item in
                    HStack {
                        Image(systemName: item.isDirectory ? "folder.fill" : "doc.fill")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.fileName).lineLimit(1)
                            HStack(spacing: 6) {
                                if item.sizeBytes > 0 {
                                    Text(ByteCountFormatter.string(fromByteCount: item.sizeBytes, countStyle: .file))
                                }
                                if let days = item.remainingDays {
                                    Text("剩余 \(days) 天")
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("恢复") {
                            Task { await restore(item) }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .navigationTitle("回收站")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await loadItems() }
    }

    private func loadItems() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        guard let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else {
            errorMessage = "凭证已失效"
            return
        }
        do {
            items = try await QuarkPanClient().listRecycleBin(tokens: tokens)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func restore(_ item: QuarkPanRecycleBinEntry) async {
        guard let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else { return }
        do {
            _ = try await QuarkPanClient().restoreFromRecycleBin(recordIDs: [item.recordID], tokens: tokens)
            statusMessage = "已恢复：\(item.fileName)"
            items.removeAll { $0.recordID == item.recordID }
        } catch {
            errorMessage = "恢复失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - N084: StorageQuickSwitcherBar

/// Unified descriptor for instant storage source switching across Quark/Baidu/123/Local/fnOS (N084).
public struct StorageSwitchDestination: Identifiable, Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case local
        case cloud
        case fnOS
    }

    public let id: String
    public let title: String
    public let systemImage: String
    public let kind: Kind
    public let badgeText: String?

    public init(id: String, title: String, systemImage: String, kind: Kind, badgeText: String? = nil) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.kind = kind
        self.badgeText = badgeText
    }
}

/// Horizontal quick-switcher pill strip for jumping instantly between Quark, Baidu, 123, Local, and fnOS sources (N084).
public struct StorageQuickSwitcherBar: View {
    public let destinations: [StorageSwitchDestination]
    public let selectedID: String?
    public var onSelect: (StorageSwitchDestination) -> Void

    public init(
        destinations: [StorageSwitchDestination],
        selectedID: String? = nil,
        onSelect: @escaping (StorageSwitchDestination) -> Void
    ) {
        self.destinations = destinations
        self.selectedID = selectedID
        self.onSelect = onSelect
    }

    public var body: some View {
        if !destinations.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(destinations) { dest in
                        let isSelected = (dest.id == selectedID)
                        Button {
                            onSelect(dest)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: dest.systemImage)
                                    .font(.caption)
                                Text(dest.title)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                if let badge = dest.badgeText {
                                    Text(badge)
                                        .font(.caption2)
                                        .opacity(0.8)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(
                                isSelected ? PersonalMediaButtonTheme.primaryBlue : Color.secondary.opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(isSelected ? .white : .primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
        }
    }
}
