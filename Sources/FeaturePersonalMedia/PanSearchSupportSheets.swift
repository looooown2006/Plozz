import SwiftUI
import CoreUI
import MediaTransportCore
import MediaTransportCloudDrive

// MARK: - Interactive Cloud Folder Picker Sheet ("直接保存到对应位置")

/// Interactive destination folder picker for Quark Pan / Baidu Pan / 123 Pan accounts.
/// Lets users browse existing folders, create a new subfolder in place, pick favorite folders,
/// optionally remember as default, and save or save-and-play directly.
public struct CloudFolderPickerSheet: View {
    public let item: PanSearchResultItem
    public let accounts: [CloudDriveAccount]
    public let defaultFolderPath: String
    public let favoriteFolders: [String]
    public var onConfirm: (CloudDriveAccount, String, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.themePalette) private var palette
    @State private var selectedAccountID: String
    @State private var currentRelativePath: String
    @State private var customPathDraft: String
    @State private var subfolders: [RemoteFileEntry] = []
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var rememberAsDefault = false
    @State private var showingNewFolderAlert = false
    @State private var newFolderName = ""

    public init(
        item: PanSearchResultItem,
        accounts: [CloudDriveAccount],
        defaultFolderPath: String,
        favoriteFolders: [String] = [],
        onConfirm: @escaping (CloudDriveAccount, String, Bool) -> Void
    ) {
        self.item = item
        self.accounts = accounts
        self.defaultFolderPath = defaultFolderPath
        self.favoriteFolders = favoriteFolders
        self.onConfirm = onConfirm
        let clean = defaultFolderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        _selectedAccountID = State(initialValue: accounts.first?.id ?? "")
        _currentRelativePath = State(initialValue: "")
        _customPathDraft = State(initialValue: clean)
    }

    private var selectedAccount: CloudDriveAccount? {
        accounts.first { $0.id == selectedAccountID } ?? accounts.first
    }

    private var effectiveDestinationPath: String {
        let manual = customPathDraft.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return manual
    }

    public var body: some View {
        List {
            destinationSummarySection
            if !favoriteFolders.isEmpty {
                favoriteFoldersSection
            }
            liveDirectorySection
        }
        .navigationTitle("选择保存位置")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    newFolderName = ""
                    showingNewFolderAlert = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .accessibilityLabel("新建文件夹")
            }
        }
        .safeAreaInset(edge: .bottom) {
            bottomActionBar
        }
        .alert("在当前目录新建文件夹", isPresented: $showingNewFolderAlert) {
            TextField("文件夹名称（如 科幻电影）", text: $newFolderName)
            Button("取消", role: .cancel) {}
            Button("创建") {
                let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty {
                    Task { await createSubfolder(named: name) }
                }
            }
        }
        .onChange(of: selectedAccountID) { _, _ in
            currentRelativePath = ""
        }
        .task(id: "\(selectedAccountID)|\(currentRelativePath)") {
            await loadSubfolders()
        }
    }

    private var destinationSummarySection: some View {
        Section("目标网盘与路径") {
            if accounts.count > 1 {
                Picker("目标账号", selection: $selectedAccountID) {
                    ForEach(accounts) { acc in
                        Text(acc.displayName).tag(acc.id)
                    }
                }
            } else if let acc = selectedAccount {
                Label(acc.displayName, systemImage: acc.provider.systemImage)
            }

            TextField("目标路径（留空存到根目录，不存在自动创建）", text: $customPathDraft)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()

            Toggle("设为\(selectedAccount?.provider.displayName ?? "网盘")默认保存目录", isOn: $rememberAsDefault)
        }
    }

    private var favoriteFoldersSection: some View {
        Section("常用目录") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(favoriteFolders, id: \.self) { folder in
                        Button {
                            customPathDraft = folder
                        } label: {
                            Label(folder, systemImage: "folder.fill")
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .foregroundStyle(customPathDraft == folder ? palette.onAccent : palette.primaryText)
                                .background(
                                    customPathDraft == folder ? palette.accent : palette.fill,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var liveDirectorySection: some View {
        Section {
            if !currentRelativePath.isEmpty {
                Button {
                    navigateUp()
                } label: {
                    Label("返回上一级（/\(currentRelativePath)）", systemImage: "arrow.uturn.left")
                        .font(.subheadline)
                }
            }

            if isLoading {
                HStack {
                    Spacer()
                    ProgressView("读取云端目录…")
                    Spacer()
                }
            } else if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if subfolders.isEmpty {
                Text("当前目录没有子文件夹，可直接保存到此处或点击右上角新建")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(subfolders, id: \.relativePath) { folder in
                    Button {
                        currentRelativePath = folder.relativePath
                        customPathDraft = folder.relativePath
                    } label: {
                        HStack {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.blue)
                            Text(folder.name)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        } header: {
            Text("浏览云端目录：/\(currentRelativePath)")
        }
    }

    private var bottomActionBar: some View {
        HStack(spacing: 10) {
            Button {
                commitSelection(playImmediately: false)
            } label: {
                Text("仅保存到此处")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(selectedAccount == nil)

            Button {
                commitSelection(playImmediately: true)
            } label: {
                Label("保存并播放", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
                    .fontWeight(.semibold)
            }
            .plozzActionButton()
            .disabled(selectedAccount == nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial)
    }

    private func commitSelection(playImmediately: Bool) {
        guard let account = selectedAccount else { return }
        let dest = effectiveDestinationPath
        if rememberAsDefault {
            Task {
                await PanSearchConfigStore.shared.setDefaultSaveFolder(dest, for: account.provider)
            }
        }
        onConfirm(account, dest, playImmediately)
        dismiss()
    }

    private func navigateUp() {
        let parts = currentRelativePath.split(separator: "/")
        if parts.count <= 1 {
            currentRelativePath = ""
        } else {
            currentRelativePath = parts.dropLast().joined(separator: "/")
        }
        customPathDraft = currentRelativePath
    }

    private func withAutoRefresh<T>(
        for account: CloudDriveAccount,
        operation: (CloudDriveTokens) async throws -> T
    ) async throws -> T {
        guard let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else {
            throw MediaTransportError.authentication(reason: "账号凭证已过期，请重新登录")
        }
        do {
            return try await operation(tokens)
        } catch MediaTransportError.authentication {
            let refreshed = try await CloudDriveRefreshCoordinator.shared.refresh(
                accountID: account.id,
                provider: account.provider,
                store: .shared,
                oauth: CloudDriveOAuthClient(),
                fallbackConfig: CloudDriveOAuthConfig.fromBundle(provider: account.provider),
                failedAccessToken: tokens.accessToken
            )
            return try await operation(refreshed)
        }
    }

    private func loadSubfolders() async {
        guard let account = selectedAccount else {
            errorMessage = "账号凭证已过期，请重新登录"
            subfolders = []
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let client = CloudDriveClientFactory.makeClient(for: account.provider)
        do {
            let entries = try await withAutoRefresh(for: account) { tokens in
                try await client.list(
                    relativePath: currentRelativePath,
                    rootPath: account.rootPath,
                    tokens: tokens
                )
            }
            guard !Task.isCancelled else { return }
            subfolders = entries
                .filter { $0.kind == .directory }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } catch {
            if !Task.isCancelled {
                errorMessage = "目录读取失败：\(error.localizedDescription)"
                subfolders = []
            }
        }
    }

    private func createSubfolder(named name: String) async {
        guard let account = selectedAccount else {
            errorMessage = "请先选择云盘账号"
            return
        }
        errorMessage = nil
        do {
            let created: RemoteFileEntry
            switch account.provider {
            case .quarkPan:
                created = try await withAutoRefresh(for: account) { tokens in
                    try await QuarkPanClient().createFolder(
                        name: name,
                        parentRelativePath: currentRelativePath,
                        rootPath: account.rootPath,
                        tokens: tokens
                    )
                }
            case .baiduPan:
                created = try await withAutoRefresh(for: account) { tokens in
                    try await BaiduPanClient().createFolder(
                        name: name,
                        parentRelativePath: currentRelativePath,
                        rootPath: account.rootPath,
                        tokens: tokens
                    )
                }
            default:
                let rel = currentRelativePath.isEmpty ? name : "\(currentRelativePath)/\(name)"
                customPathDraft = rel
                return
            }
            currentRelativePath = created.relativePath
            customPathDraft = created.relativePath
            await loadSubfolders()
        } catch {
            errorMessage = "新建文件夹失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - Search Sources & Save Paths Settings Sheet

/// Configures PanSou / PanHub APIs, Telegram public channels, custom `{query}` endpoints,
/// and default per-cloud save directories.
public struct PanSearchSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var prefs = PanSearchPreferences()
    @State private var quarkDefaultFolder = "Plozz/搜盘转存"
    @State private var baiduDefaultFolder = "Plozz/搜盘转存"
    @State private var instantPlayFolder = "Plozz/搜盘即看"

    @State private var newSourceKind: PanSearchSourceKind = .panSouAPI
    @State private var newSourceName = ""
    @State private var newSourceEndpoint = ""
    @State private var newSourceToken = ""
    @State private var testingSourceID: String?
    @State private var isTestingAll = false
    @State private var testStatusMap: [String: String] = [:]
    @State private var latestTests: [String: PanSearchSourceStatus] = [:]
    @State private var healthMap: [String: PanSourceHealthSnapshot] = [:]
    @State private var cacheCleared = false

    private let searchService = PanResourceSearchService()

    public init() {}

    public var body: some View {
        Form {
            savePathsSection
            addSourceSection
            configuredSourcesSection
        }
        .navigationTitle("搜盘源与保存设置")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    Task {
                        await persistChanges()
                        dismiss()
                    }
                }
                .fontWeight(.semibold)
            }
        }
        .task {
            let loaded = await PanSearchConfigStore.shared.load()
            prefs = loaded
            quarkDefaultFolder = loaded.defaultSavePath(for: .quarkPan)
            baiduDefaultFolder = loaded.defaultSavePath(for: .baiduPan)
            instantPlayFolder = loaded.instantPlayFolderPath
            while !Task.isCancelled {
                await refreshHealth()
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
            }
        }
    }

    private var savePathsSection: some View {
        Section {
            HStack {
                Text("夸克默认目录")
                Spacer()
                TextField("Plozz/搜盘转存", text: $quarkDefaultFolder)
                    .multilineTextAlignment(.trailing)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            }
            HStack {
                Text("百度默认目录")
                Spacer()
                TextField("Plozz/搜盘转存", text: $baiduDefaultFolder)
                    .multilineTextAlignment(.trailing)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            }
            HStack {
                Text("一键即看目录")
                Spacer()
                TextField("Plozz/搜盘即看", text: $instantPlayFolder)
                    .multilineTextAlignment(.trailing)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            }
            Toggle("优先置顶已登录网盘结果", isOn: $prefs.boostLoggedInProviders)
        } header: {
            Text("默认保存位置")
        } footer: {
            Text("目录不存在时会自动创建；点击“存到目录”可随时手动挑选其他位置。")
        }
    }

    private var addSourceSection: some View {
        Section("添加搜盘源") {
            Picker("协议类型", selection: $newSourceKind) {
                ForEach(PanSearchSourceKind.allCases) { kind in
                    Text(kind.displayName).tag(kind)
                }
            }
            TextField("名称（如 自建 PanSou）", text: $newSourceName)
            TextField(endpointPlaceholder, text: $newSourceEndpoint)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
            if newSourceKind != .telegramChannel {
                SecureField("API Token / Key（可选）", text: $newSourceToken)
            }
            Button {
                addNewSource()
            } label: {
                Label("添加到搜盘源", systemImage: "plus.circle.fill")
            }
            .disabled(newSourceEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    @ViewBuilder
    private var configuredSourcesSection: some View {
        sourceActionsSection
        sourceGroup(.customJSONTemplate, title: "免代理直连源")
        sourceGroup(.panSouAPI, title: "PanSou 聚合接口")
        sourceGroup(.telegramChannel, title: "Telegram 频道源")
    }

    private var sourceActionsSection: some View {
        Section("源检测与缓存") {
            Button {
                Task { await testAllSourcesNow() }
            } label: {
                Label(isTestingAll ? "测试中…" : "一键全测所有源", systemImage: "stethoscope")
            }
            .plozzActionButton()
            .disabled(isTestingAll || testingSourceID != nil || prefs.sources.isEmpty)

            Button("一键关闭超时/失效源") {
                for index in prefs.sources.indices where latestTests[prefs.sources[index].id]?.succeeded == false {
                    prefs.sources[index].isEnabled = false
                }
                Task { await persistChanges() }
            }
            .disabled(isTestingAll || !latestTests.values.contains { !$0.succeeded })

            Button(cacheCleared ? "搜索缓存已清空" : "清空搜索缓存") {
                Task {
                    await PanSearchResultCache.shared.clearAll()
                    cacheCleared = true
                }
            }
            Button("恢复 28 个实测默认源") {
                prefs.sources = PanSearchPreferences.defaultSources
                testStatusMap = [:]
                latestTests = [:]
                Task {
                    await persistChanges()
                    await PanSourceHealthTracker.shared.resetAll()
                    await refreshHealth()
                }
            }
            .disabled(isTestingAll || testingSourceID != nil)
        }
    }

    private func sourceGroup(_ kind: PanSearchSourceKind, title: String) -> some View {
        let indices = prefs.sources.indices.filter { prefs.sources[$0].kind == kind }
        return Section(title) {
            ForEach(indices, id: \.self) { index in
                sourceRow($prefs.sources[index])
            }
            .onDelete { offsets in
                let ids = Set(offsets.map { prefs.sources[indices[$0]].id })
                prefs.sources.removeAll { ids.contains($0.id) }
            }
        }
    }

    private func sourceRow(_ source: Binding<PanSearchSourceConfig>) -> some View {
        let snapshot = source.wrappedValue
        return VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: source.isEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(snapshot.name).font(.subheadline.weight(.medium))
                    Text(snapshot.endpoint).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            HStack {
                VStack(alignment: .leading) {
                    Text(healthText(snapshot.id)).font(.caption2).foregroundStyle(.secondary)
                    if let status = testStatusMap[snapshot.id] {
                        Text(status).font(.caption2)
                            .foregroundStyle(status.hasPrefix("正常") ? .green : .orange)
                    }
                }
                Spacer()
                Button {
                    Task { await testSource(snapshot) }
                } label: {
                    Text(testingSourceID == snapshot.id ? "测试中…" : "测试连接").font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(isTestingAll || testingSourceID != nil)
            }
        }
    }

    private func healthText(_ id: String) -> String {
        guard let health = healthMap[id], health.successCount + health.failureCount > 0 else { return "尚未检测" }
        let latency = Int(health.ewmaLatencyMs)
        if let until = health.cooldownUntil {
            return "冷却中 · \(max(0, Int(until.timeIntervalSinceNow)))s · \(latency)ms"
        }
        return "\(health.successCount) 次成功 · \(health.failureCount) 次失败 · \(latency)ms"
    }

    private func refreshHealth() async {
        let ids = prefs.sources.map(\.id)
        var snapshots: [String: PanSourceHealthSnapshot] = [:]
        for id in ids { snapshots[id] = await PanSourceHealthTracker.shared.snapshot(for: id) }
        guard !Task.isCancelled else { return }
        healthMap = snapshots
    }

    private var endpointPlaceholder: String {
        switch newSourceKind {
        case .panSouAPI:
            return "https://your-pansou.example.com"
        case .telegramChannel:
            return "频道名（如 Quark_Movies）"
        case .customJSONTemplate:
            return "https://api.example.com/search?q={query}"
        }
    }

    private func addNewSource() {
        let ep = newSourceEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ep.isEmpty else { return }
        let rawName = newSourceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = rawName.isEmpty ? ep : rawName
        let tok = newSourceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = PanSearchSourceConfig(
            name: name,
            kind: newSourceKind,
            endpoint: ep,
            authToken: tok.isEmpty ? nil : tok,
            isEnabled: true,
            priorityWeight: newSourceKind == .panSouAPI ? 95 : 75
        )
        prefs.sources.insert(config, at: 0)
        newSourceName = ""
        newSourceEndpoint = ""
        newSourceToken = ""
    }

    private func testSource(_ source: PanSearchSourceConfig) async {
        testingSourceID = source.id
        defer { testingSourceID = nil }
        let status = await searchService.testSource(source)
        latestTests[source.id] = status
        await refreshHealth()
        if let err = status.errorMessage {
            testStatusMap[source.id] = "失败：\(err)"
        } else {
            testStatusMap[source.id] = "正常 · 返回 \(status.resultCount) 条 (\(status.elapsedMs)ms)"
        }
    }

    private func testAllSourcesNow() async {
        isTestingAll = true
        defer { isTestingAll = false }
        let results = await searchService.testAllSources(prefs.sources, query: "三体")
        latestTests = Dictionary(uniqueKeysWithValues: results.map { ($0.id, $0) })
        await refreshHealth()
        for st in results {
            if let err = st.errorMessage {
                testStatusMap[st.id] = "失败：\(err)"
            } else {
                testStatusMap[st.id] = "正常 · 返回 \(st.resultCount) 条 (\(st.elapsedMs)ms)"
            }
        }
    }

    private func persistChanges() async {
        prefs.defaultSaveFolders[CloudDriveProvider.quarkPan.rawValue] =
            quarkDefaultFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        prefs.defaultSaveFolders[CloudDriveProvider.baiduPan.rawValue] =
            baiduDefaultFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let cleanInstant = instantPlayFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        prefs.instantPlayFolderPath = cleanInstant.isEmpty ? "Plozz/搜盘即看" : cleanInstant
        await PanSearchConfigStore.shared.save(prefs)
    }
}
