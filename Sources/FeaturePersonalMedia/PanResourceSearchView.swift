import SwiftUI
import CoreUI
import MediaTransportCore
import MediaTransportCloudDrive
#if os(iOS)
import UIKit
#endif

/// Built-in aggregated cloud-drive resource search ("全网搜盘 · 一键转存 · 搜出来直接看").
/// Connects PanSou/PanHub APIs, public Telegram channels, and custom search templates directly inside Plozz,
/// letting users save to any chosen cloud folder or one-tap save & stream immediately in `DirectMediaPlayerSheet`.
public struct PanResourceSearchView: View {
    public var initialQuery: String

    @Environment(\.openURL) private var openURL
    @Environment(\.themePalette) private var palette
    @State private var queryText: String
    @State private var preferences = PanSearchPreferences()
    @State private var connectedAccounts: [CloudDriveAccount] = []
    @State private var activeAccountsByProvider: [CloudDriveProvider: CloudDriveAccount] = [:]
    @State private var selectedCloudFilter: PanResourceCloudKind?
    @State private var onlyLoggedInProviders = false
    @State private var sortMode: PanSearchSortMode = .smart

    @State private var searchTask: Task<Void, Never>?
    @State private var progressiveUpdate: PanProgressiveSearchUpdate?
    @State private var isSearching = false
    @State private var isTestingSources = false
    @State private var searchGeneration = 0
    @State private var searchResponse: PanAggregatedSearchResponse?
    @State private var testedSourceStatuses: [PanSearchSourceStatus] = []
    @State private var showSourceDiagnostics = false
    @State private var livenessMap: [String: PanResourceLiveness] = [:]
    @State private var busyItemID: String?
    @State private var statusBanner: String?
    @State private var lastSavedPlayableItem: DirectPlaybackItem?
    @State private var lastSavedPlaylist: [DirectPlaybackItem] = []
    @State private var errorMessage: String?

    @State private var activePlaybackPresentation: PanPlaybackPresentation?
    @State private var folderPickerItem: PanSearchResultItem?
    @State private var previewShareItem: PanSearchResultItem?
    @State private var showingSettings = false
    @State private var showingAddStorage = false
    @State private var showingLiveDebug = false
    @State private var passcodeRetryContext: PanPasscodeRetryContext?
    @State private var passcodePromptDraft = ""
    @State private var transferTask: Task<Void, Never>?
    @State private var transferGeneration: UInt64 = 0

    private let searchService = PanResourceSearchService()
    private let orchestrator = CloudShareTransferOrchestrator()

    private static let quickFilterKinds: [PanResourceCloudKind] = [
        .quark, .baidu, .cloud123, .aliyun, .uc, .xunlei, .magnet
    ]

    public init(initialQuery: String = "") {
        self.initialQuery = initialQuery
        _queryText = State(initialValue: initialQuery)
    }

    private var loggedInProviders: Set<CloudDriveProvider> {
        Set(connectedAccounts.map(\.provider))
    }

    private var displayedItems: [PanSearchResultItem] {
        guard let response = searchResponse else { return [] }
        var filtered = response.items
        if let kind = selectedCloudFilter {
            filtered = filtered.filter { $0.cloudKind == kind }
        }
        if onlyLoggedInProviders {
            filtered = filtered.filter { item in
                guard let provider = item.provider else { return false }
                return loggedInProviders.contains(provider)
            }
        }
        switch sortMode {
        case .smart:
            return filtered
        case .newest:
            return filtered.sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
        case .quality:
            return filtered.sorted { qualityRank($0) > qualityRank($1) }
        }
    }

    public var body: some View {
        presentationsLayer(
            mainContent
                .toolbar { searchToolbar }
                .task {
                    await loadInitialState()
                    if !queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && searchResponse == nil {
                        startSearch()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .plozzCloudAccountsDidChange)) { _ in
                    Task { await reloadConnectedAccounts() }
                }
                .onDisappear {
                    guard !showingAddStorage,
                          !showingSettings,
                          !showingLiveDebug,
                          folderPickerItem == nil,
                          previewShareItem == nil,
                          activePlaybackPresentation == nil else { return }
                    searchTask?.cancel()
                    searchGeneration &+= 1
                    isSearching = false
                }
        )
    }

    private var mainContent: some View {
        VStack(spacing: 0) {
            searchInputBar
            filterStrip
            contentArea
        }
        .navigationTitle("全网搜盘")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    @ToolbarContentBuilder
    private var searchToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 12) {
                Button { showingLiveDebug = true } label: { Image(systemName: "ladybug.fill") }
                    .accessibilityLabel("实时远程调试")
                Menu {
                    ForEach(PanSearchSortMode.allCases) { mode in
                        Button {
                            sortMode = mode
                        } label: {
                            if sortMode == mode {
                                Label(mode.rawValue, systemImage: "checkmark")
                            } else {
                                Text(mode.rawValue)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                }
                .accessibilityLabel("排序方式")

                Button {
                    showingSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("搜盘源与保存设置")
            }
        }
    }

    @ViewBuilder
    private func presentationsLayer<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $showingSettings, onDismiss: {
                Task { preferences = await PanSearchConfigStore.shared.load() }
            }) {
                NavigationStack {
                    PanSearchSettingsSheet()
                }
            }
            .sheet(isPresented: $showingAddStorage, onDismiss: {
                Task { await reloadConnectedAccounts() }
            }) {
                NavigationStack {
                    AddNetworkStorageView(
                        onSelectNativeShare: {
                            showingAddStorage = false
                            NotificationCenter.default.post(name: .plozzRequestAddNativeSource, object: "share")
                        },
                        onSelectNativeServer: {
                            showingAddStorage = false
                            NotificationCenter.default.post(name: .plozzRequestAddNativeSource, object: "server")
                        }
                    )
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("关闭") { showingAddStorage = false }
                            }
                        }
                }
            }
            .sheet(item: $folderPickerItem) { item in
                folderPickerSheet(for: item)
            }
            .sheet(item: $previewShareItem) { item in
                previewShareSheet(for: item)
            }
            .sheet(isPresented: $showingLiveDebug) { PlozzLiveDebugSheet() }
            .alert(
                "需要提取码或提取码错误",
                isPresented: Binding(
                    get: { passcodeRetryContext != nil },
                    set: {
                        if !$0 {
                            passcodeRetryContext = nil
                            passcodePromptDraft = ""
                        }
                    }
                ),
                presenting: passcodeRetryContext
            ) { context in
                passcodeRetryAlertActions(for: context)
            } message: { _ in Text("请检查分享链接中的提取码") }
            #if os(iOS) || os(tvOS)
            .fullScreenCover(item: $activePlaybackPresentation) { pres in
                DirectMediaPlayerSheet(item: pres.primary, playlist: pres.playlist)
            }
            #else
            .sheet(item: $activePlaybackPresentation) { pres in
                DirectMediaPlayerSheet(item: pres.primary, playlist: pres.playlist)
            }
            #endif
    }

    private func folderPickerSheet(for item: PanSearchResultItem) -> some View {
        NavigationStack {
            CloudFolderPickerSheet(
                item: item,
                accounts: matchingAccounts(for: item),
                defaultFolderPath: defaultFolderPath(for: item),
                favoriteFolders: preferences.favoriteFolderPaths
            ) { account, chosenPath, playImmediately in
                launchTransfer { generation in
                    if playImmediately {
                        await instantSaveAndPlay(
                            item: item,
                            account: account,
                            destinationPath: chosenPath,
                            generation: generation
                        )
                    } else {
                        await saveToSpecificFolder(
                            item: item,
                            account: account,
                            destinationPath: chosenPath,
                            generation: generation
                        )
                    }
                }
            }
        }
    }

    private func previewShareSheet(for item: PanSearchResultItem) -> some View {
        NavigationStack {
            PanSharePreviewSheet(
                item: item,
                accounts: matchingAccounts(for: item),
                defaultFolderPath: defaultFolderPath(for: item)
            ) { account, chosenPath, selectedQuarkItems, playImmediately in
                launchTransfer { generation in
                    if playImmediately {
                        await instantSaveAndPlay(
                            item: item,
                            account: account,
                            destinationPath: chosenPath,
                            selectedQuarkItems: selectedQuarkItems,
                            generation: generation
                        )
                    } else {
                        await saveToSpecificFolder(
                            item: item,
                            account: account,
                            destinationPath: chosenPath,
                            selectedQuarkItems: selectedQuarkItems,
                            generation: generation
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func passcodeRetryAlertActions(for context: PanPasscodeRetryContext) -> some View {
        TextField("请输入 4 位提取码", text: $passcodePromptDraft)
        Button("重试") {
            let code = passcodePromptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let updated = PanSearchResultItem(
                id: context.item.id,
                title: context.item.title,
                shareURL: context.item.shareURL,
                extractionCode: code,
                cloudKind: context.item.cloudKind,
                sourceName: context.item.sourceName,
                publishedAt: context.item.publishedAt,
                qualityTags: context.item.qualityTags,
                images: context.item.images,
                relevanceScore: context.item.relevanceScore
            )
            passcodeRetryContext = nil
            passcodePromptDraft = ""
            launchTransfer { generation in
                if context.isInstantPlay {
                    await instantSaveAndPlay(
                        item: updated,
                        account: context.account,
                        destinationPath: context.destinationPath,
                        selectedQuarkItems: context.selectedQuarkItems,
                        generation: generation
                    )
                } else {
                    await saveToSpecificFolder(
                        item: updated,
                        account: context.account,
                        destinationPath: context.destinationPath,
                        selectedQuarkItems: context.selectedQuarkItems,
                        generation: generation
                    )
                }
            }
        }
        Button("取消", role: .cancel) {
            passcodeRetryContext = nil
            passcodePromptDraft = ""
        }
    }

    // MARK: - Subviews

    private var searchInputBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("片名 / 剧名，或直接粘贴网盘分享链接", text: $queryText)
                    .submitLabel(.search)
                    .onSubmit {
                        startSearch()
                    }
                if !queryText.isEmpty {
                    Button {
                        queryText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(palette.fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.separator, lineWidth: 0.5)
            )

            Button {
                if isSearching {
                    searchTask?.cancel()
                    searchGeneration &+= 1
                    isSearching = false
                } else {
                    startSearch()
                }
            } label: {
                if isSearching {
                    HStack(spacing: 6) {
                        ProgressView().tint(palette.onAccent).controlSize(.small)
                        Text("取消").fontWeight(.semibold)
                    }
                } else {
                    Text("搜索")
                        .fontWeight(.semibold)
                }
            }
            .plozzActionButton()
            .disabled(!isSearching && queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var filterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterChip(title: "全部", isSelected: selectedCloudFilter == nil) {
                    selectedCloudFilter = nil
                }
                ForEach(Self.quickFilterKinds) { kind in
                    filterChip(title: kind.shortLabel, isSelected: selectedCloudFilter == kind) {
                        selectedCloudFilter = (selectedCloudFilter == kind) ? nil : kind
                    }
                }
                if !connectedAccounts.isEmpty {
                    filterChip(title: "仅看已登录", isSelected: onlyLoggedInProviders) {
                        onlyLoggedInProviders.toggle()
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
    }

    private func filterChip(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(
                    isSelected ? palette.accent : palette.fill,
                    in: Capsule()
                )
                .foregroundStyle(isSelected ? palette.onAccent : palette.primaryText)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var contentArea: some View {
        List {
            if let statusBanner {
                Section {
                    HStack(spacing: 10) {
                        Label(statusBanner, systemImage: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                        Spacer()
                        if let playable = lastSavedPlayableItem {
                            Button("立即播放") {
                                activePlaybackPresentation = PanPlaybackPresentation(
                                    primary: playable,
                                    playlist: lastSavedPlaylist
                                )
                            }
                            .plozzActionButton()
                            .controlSize(.small)
                        }
                    }
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if displayedItems.isEmpty, searchResponse != nil,
               searchResponse?.sourceStatuses.contains(where: { $0.kind == .telegramChannel && !$0.succeeded }) == true {
                Section { Text("Telegram 频道源需要开启代理（梯子）才能访问，或点右上角添加国内直连的自建 PanSou 接口。")
                    .font(.footnote).foregroundStyle(.orange) }
            }

            if connectedAccounts.isEmpty {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("尚未登录网盘")
                                .font(.subheadline.weight(.semibold))
                            Text("登录夸克或百度网盘后，可一键转存到指定目录并直接播放")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("去登录") {
                            showingAddStorage = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            if let response = searchResponse {
                sourceSummarySection(response)
                if displayedItems.isEmpty && !isSearching {
                    Section {
                        VStack(spacing: 12) {
                            ContentUnavailableView(
                                "暂无匹配资源",
                                systemImage: "magnifyingglass",
                                description: Text("可点下方「一键测全所有源」检查当前网络可用源，或在右上角添加自建 PanSou 接口。")
                            )
                            Button {
                                Task { await runAutoTestAllSources() }
                            } label: {
                                Label(isTestingSources ? "正在测试所有源…" : "一键测全所有源", systemImage: "stethoscope")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .plozzActionButton()
                            .disabled(isTestingSources)
                        }
                        .padding(.vertical, 8)
                    }
                } else {
                    Section("搜索结果（\(displayedItems.count)）") {
                        ForEach(displayedItems) { item in
                            PanResourceResultRow(
                                item: item,
                                isProviderConnected: isConnected(item),
                                liveness: livenessMap[item.id] ?? .unknown,
                                isBusy: busyItemID == item.id,
                                isTransferLocked: busyItemID != nil,
                                onInstantPlay: { handleInstantPlayTap(item) },
                                onSaveToFolder: { handleSaveToFolderTap(item) },
                                onPreviewFiles: item.cloudKind == .quark && isConnected(item) ? {
                                    previewShareItem = item
                                } : nil,
                                onCheckLiveness: { Task { await probeLiveness(for: item) } },
                                onCopyLink: { copyToClipboard(item.shareInputWithCode, banner: "已复制链接与提取码") },
                                onOpenExternal: { openExternalShare(item) }
                            )
                        }
                    }
                }
            } else {
                idleOverviewSections
            }
        }
    }

    private func sourceSummarySection(_ response: PanAggregatedSearchResponse) -> some View {
        Section {
            DisclosureGroup(isExpanded: $showSourceDiagnostics) {
                ForEach(response.sourceStatuses) { status in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(status.succeeded ? (status.resultCount > 0 ? Color.green : Color.orange) : Color.red)
                            .frame(width: 7, height: 7)
                        Text(status.sourceName)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        if let err = status.errorMessage {
                            Text(shortSourceError(err))
                                .font(.caption2)
                                .foregroundStyle(.red)
                                .lineLimit(1)
                        } else {
                            Text("\(status.resultCount) 条 · \(status.elapsedMs)ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } label: {
                HStack {
                    Text(progressText(response))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    if progressiveUpdate?.fromCache == true {
                        Button("强制刷新") { startSearch(forceRefresh: true) }
                            .font(.caption)
                    }
                    Button("配置源") {
                        showingSettings = true
                    }
                    .font(.caption)
                }
            }
        }
    }

    private func progressText(_ response: PanAggregatedSearchResponse) -> String {
        guard let update = progressiveUpdate else { return "已命中 \(response.items.count) 条" }
        if update.fromCache { return "缓存秒开 · \(update.elapsedMs)ms" }
        let seconds = Double(update.elapsedMs) / 1000
        let phase = update.isFinished ? "搜索完成" : "正在搜索"
        return "\(phase) \(update.completedCount)/\(update.totalCount) 源 · 已命中 \(update.items.count) 条 · \(seconds.formatted(.number.precision(.fractionLength(1))))s"
    }

    private func shortSourceError(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("timed out") || lower.contains("timeout") || lower.contains("1001") {
            return "超时（可能需代理）"
        }
        if lower.contains("offline") || lower.contains("could not connect") || lower.contains("1004") {
            return "无法连接"
        }
        return String(raw.prefix(26))
    }

    @ViewBuilder
    private var idleOverviewSections: some View {
        hotSearchSection
        if !preferences.recentKeywords.isEmpty {
            Section("最近搜索") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(preferences.recentKeywords, id: \.self) { kw in
                            Button(kw) {
                                queryText = kw
                                startSearch()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }

        Section("当前搜盘源") {
            let enabledCount = preferences.sources.filter(\.isEnabled).count
            let directCount = preferences.sources.filter { $0.isEnabled && $0.kind != .telegramChannel }.count
            let tgCount = preferences.sources.filter { $0.isEnabled && $0.kind == .telegramChannel }.count
            HStack {
                Label("已启用 \(enabledCount) 个源（直连/API \(directCount) · TG频道 \(tgCount)）", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.footnote)
                Spacer()
                Button("管理") { showingSettings = true }
                    .font(.footnote)
            }
            Button {
                Task { await runAutoTestAllSources() }
            } label: {
                HStack {
                    if isTestingSources {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "stethoscope")
                    }
                    Text(isTestingSources ? "正在并发测试全部 \(preferences.sources.count) 个源…" : "一键测全所有源（实时检测可用性与延迟）")
                        .font(.subheadline.weight(.medium))
                }
            }
            .disabled(isTestingSources)

            if !testedSourceStatuses.isEmpty {
                ForEach(testedSourceStatuses) { st in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(st.succeeded ? (st.resultCount > 0 ? Color.green : Color.orange) : Color.red)
                            .frame(width: 7, height: 7)
                        Text(st.sourceName)
                            .font(.caption)
                            .lineLimit(1)
                        Spacer()
                        if let err = st.errorMessage {
                            Text(shortSourceError(err))
                                .font(.caption2)
                                .foregroundStyle(.red)
                        } else {
                            Text("\(st.resultCount) 条 · \(st.elapsedMs)ms")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(st.resultCount > 0 ? .green : .secondary)
                        }
                    }
                }
            }

            #if os(iOS)
            Button {
                if let clip = UIPasteboard.general.string, !clip.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    queryText = clip
                    startSearch()
                }
            } label: {
                Label("粘贴剪贴板关键词或分享链接并识别", systemImage: "doc.on.clipboard")
            }
            #endif
        }
    }

    private var hotSearchSection: some View {
        Section("热门搜索") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(["流浪地球", "三体", "庆余年", "哪吒", "黑神话", "繁花"], id: \.self) { title in
                        Button(title) {
                            queryText = title
                            startSearch()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    // MARK: - Actions

    private func loadInitialState() async {
        async let loadedPrefs = PanSearchConfigStore.shared.load()
        async let loadedAccounts = CloudDriveAccountStore.shared.accounts()
        preferences = await loadedPrefs
        connectedAccounts = await loadedAccounts
        await refreshActiveAccounts()
    }

    private func reloadConnectedAccounts() async {
        connectedAccounts = await CloudDriveAccountStore.shared.accounts()
        await refreshActiveAccounts()
    }

    private func refreshActiveAccounts() async {
        var active: [CloudDriveProvider: CloudDriveAccount] = [:]
        for provider in Set(connectedAccounts.map(\.provider)) {
            if let account = await CloudDriveAccountStore.shared.activeAccount(for: provider) {
                active[provider] = account
            }
        }
        activeAccountsByProvider = active
    }

    private func startSearch(forceRefresh: Bool = false) {
        searchTask?.cancel()
        searchGeneration &+= 1
        let generation = searchGeneration
        let query = queryText
        searchTask = Task {
            await performSearch(query: query, generation: generation, forceRefresh: forceRefresh)
        }
    }

    private func performSearch(query: String, generation: Int, forceRefresh: Bool) async {
        guard !Task.isCancelled, searchGeneration == generation else { return }
        let trimmed = PanResourceSearchService.normalizeQuery(query)
        guard !trimmed.isEmpty else {
            isSearching = false
            searchResponse = nil
            progressiveUpdate = nil
            return
        }
        isSearching = true
        searchResponse = nil
        progressiveUpdate = nil
        errorMessage = nil
        statusBanner = nil
        defer {
            if searchGeneration == generation { isSearching = false }
        }
        await PanSearchConfigStore.shared.recordRecentKeyword(trimmed)
        let loaded = await PanSearchConfigStore.shared.load()
        let accounts = await CloudDriveAccountStore.shared.accounts()
        guard !Task.isCancelled, searchGeneration == generation else { return }
        preferences = loaded
        connectedAccounts = accounts
        await refreshActiveAccounts()
        for await update in searchService.searchStream(
            query: trimmed, sources: loaded.sources,
            loggedInProviders: Set(accounts.map(\.provider)),
            boostLoggedInProviders: loaded.boostLoggedInProviders, forceRefresh: forceRefresh
        ) {
            guard !Task.isCancelled, searchGeneration == generation else { return }
            progressiveUpdate = update
            searchResponse = PanAggregatedSearchResponse(
                query: update.query, items: update.items,
                sourceStatuses: update.sourceStatuses, elapsedMs: update.elapsedMs
            )
        }
    }

    private func runAutoTestAllSources() async {
        isTestingSources = true
        defer { isTestingSources = false }
        preferences = await PanSearchConfigStore.shared.load()
        testedSourceStatuses = await searchService.testAllSources(preferences.sources, query: "三体")
        let hitCount = testedSourceStatuses.filter { $0.succeeded && $0.resultCount > 0 }.count
        if hitCount == 0 {
            statusBanner = nil
            errorMessage = "0/\(testedSourceStatuses.count) 个源返回资源：Telegram 频道源需要开启代理（梯子）才能访问，或点右上角添加国内直连的自建 PanSou 接口。"
        } else {
            errorMessage = nil
            statusBanner = "源检测完成：\(hitCount)/\(testedSourceStatuses.count) 个源实时返回资源"
        }
    }

    private func handleInstantPlayTap(_ item: PanSearchResultItem) {
        guard busyItemID == nil else { return }
        if let account = preferredAccount(for: item), item.cloudKind.supportsInAppTransferAndPlay {
            let folder = buildInstantPlayDestination(for: item)
            launchTransfer(itemID: item.id) { generation in
                await instantSaveAndPlay(
                    item: item,
                    account: account,
                    destinationPath: folder,
                    generation: generation
                )
            }
        } else if item.provider != nil && matchingAccounts(for: item).isEmpty {
            showingAddStorage = true
        } else {
            openExternalShare(item)
        }
    }

    private func handleSaveToFolderTap(_ item: PanSearchResultItem) {
        guard busyItemID == nil else { return }
        let accounts = matchingAccounts(for: item)
        if !accounts.isEmpty && item.cloudKind.supportsInAppTransferAndPlay {
            folderPickerItem = item
        } else if item.provider != nil && accounts.isEmpty {
            errorMessage = "请先登录\(item.cloudKind.displayName)，再保存到指定目录"
            showingAddStorage = true
        } else {
            openExternalShare(item)
        }
    }

    private func launchTransfer(itemID: String? = nil, _ operation: @escaping @MainActor (UInt64) async -> Void) {
        transferTask?.cancel()
        transferGeneration &+= 1
        let generation = transferGeneration
        if let itemID {
            busyItemID = itemID
        }
        transferTask = Task {
            await operation(generation)
        }
    }

    private func saveToSpecificFolder(
        item: PanSearchResultItem,
        account: CloudDriveAccount,
        destinationPath: String,
        selectedQuarkItems: [QuarkPanShareFileItem]? = nil,
        generation: UInt64
    ) async {
        busyItemID = item.id
        errorMessage = nil
        statusBanner = nil
        lastSavedPlayableItem = nil
        lastSavedPlaylist = []
        defer {
            if transferGeneration == generation {
                busyItemID = nil
            }
        }

        do {
            let outcome = try await orchestrator.saveToFolder(
                shareURL: item.shareURL,
                extractionCode: item.extractionCode,
                cloudKind: item.cloudKind,
                account: account,
                destinationRelativePath: destinationPath,
                selectedQuarkItems: selectedQuarkItems
            )
            guard !Task.isCancelled, transferGeneration == generation else { return }
            plozzDebugLog("转存", "指定目录转存完成", meta: ["item": item.id])
            switch outcome {
            case let .saved(_, savedAccount, folderPath, savedCount, _):
                statusBanner = "已保存 \(savedCount) 项到 \(savedAccount.displayName) \(folderPath)"
                await PanSearchConfigStore.shared.addFavoriteFolder(destinationPath)
                guard !Task.isCancelled, transferGeneration == generation else { return }
                preferences = await PanSearchConfigStore.shared.load()
            case let .requiresExternalOpen(_, shareURL, code, reason):
                if let code, !code.isEmpty {
                    copyToClipboard(code, banner: nil)
                }
                errorMessage = reason
                openURL(shareURL)
            }
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            guard !Task.isCancelled, transferGeneration == generation else { return }
            plozzDebugLog("转存", level: "error", "指定目录转存失败", meta: ["error": error.localizedDescription])
            if isPasscodeError(error) {
                preparePasscodeRetry(
                    item: item,
                    account: account,
                    destinationPath: destinationPath,
                    isInstantPlay: false,
                    selectedQuarkItems: selectedQuarkItems
                )
            }
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }

    private func instantSaveAndPlay(
        item: PanSearchResultItem,
        account: CloudDriveAccount,
        destinationPath: String,
        selectedQuarkItems: [QuarkPanShareFileItem]? = nil,
        generation: UInt64
    ) async {
        busyItemID = item.id
        errorMessage = nil
        statusBanner = nil
        lastSavedPlayableItem = nil
        lastSavedPlaylist = []
        defer {
            if transferGeneration == generation {
                busyItemID = nil
            }
        }

        do {
            let result = try await orchestrator.saveAndPrepareInstantPlay(
                shareURL: item.shareURL,
                extractionCode: item.extractionCode,
                cloudKind: item.cloudKind,
                account: account,
                destinationRelativePath: destinationPath,
                selectedQuarkItems: selectedQuarkItems
            )
            guard !Task.isCancelled, transferGeneration == generation else { return }
            plozzDebugLog("转存", "转存并播放完成", meta: ["item": item.id])
            let primary = convertToDirectPlaybackItem(result.primaryMedia)
            let playlist = result.playlist.map(convertToDirectPlaybackItem)
            lastSavedPlayableItem = primary
            lastSavedPlaylist = playlist
            statusBanner = "已转存至 \(result.primaryMedia.savedFolderPath)，正在起播 \(primary.title)"
            activePlaybackPresentation = PanPlaybackPresentation(primary: primary, playlist: playlist)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            guard !Task.isCancelled, transferGeneration == generation else { return }
            plozzDebugLog("转存", level: "error", "转存并播放失败", meta: ["error": error.localizedDescription])
            if isPasscodeError(error) {
                preparePasscodeRetry(
                    item: item,
                    account: account,
                    destinationPath: destinationPath,
                    isInstantPlay: true,
                    selectedQuarkItems: selectedQuarkItems
                )
            }
            errorMessage = "一键转存并播放失败：\(error.localizedDescription)"
        }
    }

    private func isPasscodeError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlError = error as? URLError, urlError.code == .cancelled { return false }
        let text = error.localizedDescription.lowercased()
        if text.contains("提取码") || text.contains("passcode") { return true }
        let tokens = text.split { !$0.isNumber && $0 != "-" }
        return tokens.contains { $0 == "-9" || $0 == "-62" || $0 == "-12" }
    }

    private func preparePasscodeRetry(
        item: PanSearchResultItem,
        account: CloudDriveAccount,
        destinationPath: String,
        isInstantPlay: Bool,
        selectedQuarkItems: [QuarkPanShareFileItem]?
    ) {
        passcodePromptDraft = item.extractionCode ?? ""
        passcodeRetryContext = PanPasscodeRetryContext(
            item: item,
            account: account,
            destinationPath: destinationPath,
            isInstantPlay: isInstantPlay,
            selectedQuarkItems: selectedQuarkItems
        )
    }

    private func probeLiveness(for item: PanSearchResultItem) async {
        livenessMap[item.id] = .checking
        var quarkTokens: CloudDriveTokens?
        if item.cloudKind == .quark, let qAcc = connectedAccounts.first(where: { $0.provider == .quarkPan }) {
            quarkTokens = await CloudDriveAccountStore.shared.tokens(for: qAcc.id)
        }
        let state = await searchService.checkLiveness(for: item, quarkTokens: quarkTokens)
        livenessMap[item.id] = state
    }

    private func convertToDirectPlaybackItem(_ media: CloudSharePlayableMedia) -> DirectPlaybackItem {
        let resumePosition = PersonalMediaRecordsStore.shared.historyEntry(for: media.id)?.positionSeconds ?? 0
        return DirectPlaybackItem(
            id: media.id,
            title: media.title,
            fileName: media.fileName,
            url: media.streamURL,
            startPosition: resumePosition,
            httpHeaders: media.httpHeaders,
            sourceName: media.accountDisplayName,
            sourceKind: media.provider.rawValue,
            byteSize: media.byteSize,
            cloudProvider: media.provider.rawValue,
            cloudAccountID: media.accountID,
            cloudFileID: media.stableFileID
        )
    }

    private func buildInstantPlayDestination(for item: PanSearchResultItem) -> String {
        let base = preferences.instantPlayFolderPath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let root = base.isEmpty ? "Plozz/搜盘即看" : base
        let sanitized = item.title
            .replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: "\\", with: " ")
            .replacingOccurrences(of: ":", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = String(sanitized.prefix(28)).trimmingCharacters(in: .whitespacesAndNewlines)
        let folderName = trimmedTitle.trimmingCharacters(in: CharacterSet(charactersIn: "【([（-_ \t\n"))
        return folderName.isEmpty ? root : "\(root)/\(folderName)"
    }

    private func matchingAccounts(for item: PanSearchResultItem) -> [CloudDriveAccount] {
        guard let provider = item.provider else { return [] }
        return connectedAccounts.filter { $0.provider == provider }
    }

    private func preferredAccount(for item: PanSearchResultItem) -> CloudDriveAccount? {
        guard let provider = item.provider else { return nil }
        return activeAccountsByProvider[provider] ?? matchingAccounts(for: item).first
    }

    private func isConnected(_ item: PanSearchResultItem) -> Bool {
        guard let provider = item.provider else { return false }
        return loggedInProviders.contains(provider)
    }

    private func defaultFolderPath(for item: PanSearchResultItem) -> String {
        if let provider = item.provider {
            return preferences.defaultSavePath(for: provider)
        }
        return "Plozz/搜盘转存"
    }

    private func openExternalShare(_ item: PanSearchResultItem) {
        if let code = item.extractionCode, !code.isEmpty {
            copyToClipboard(code, banner: "已复制提取码 \(code)，正在打开链接")
        }
        guard Self.isAllowedExternalURL(item.shareURL) else {
            errorMessage = "分享链接地址无效"
            return
        }
        openURL(item.shareURL)
    }

    private func copyToClipboard(_ text: String, banner: String?) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #endif
        if let banner {
            statusBanner = banner
        }
    }

    private static func isAllowedExternalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), !host.isEmpty,
              host != "localhost", !host.hasSuffix(".localhost"),
              !host.contains(":"), !host.hasSuffix("."), !host.hasPrefix("."),
              !host.contains("%") else { return false }
        let octets = host.split(separator: ".")
        if octets.count == 4, let first = Int(octets[0]), let second = Int(octets[1]),
           octets.allSatisfy({ Int($0).map { (0...255).contains($0) } ?? false }) {
            if first == 0 || first == 10 || first == 127 || first >= 224 { return false }
            if first == 169 && second == 254 { return false }
            if first == 172 && (16...31).contains(second) { return false }
            if first == 192 && second == 168 { return false }
        }
        return true
    }

    private func qualityRank(_ item: PanSearchResultItem) -> Int {
        var score = 0
        if item.qualityTags.contains("4K") { score += 40 }
        else if item.qualityTags.contains("1080P") { score += 20 }
        if item.qualityTags.contains("REMUX") { score += 15 }
        if item.qualityTags.contains("杜比视界") { score += 12 }
        if item.qualityTags.contains("HDR") { score += 10 }
        if item.qualityTags.contains("60FPS") { score += 8 }
        if item.qualityTags.contains("高码") { score += 6 }
        return score
    }
}

private struct PanPasscodeRetryContext {
    let item: PanSearchResultItem
    let account: CloudDriveAccount
    let destinationPath: String
    let isInstantPlay: Bool
    let selectedQuarkItems: [QuarkPanShareFileItem]?
}

private struct PanPlaybackPresentation: Identifiable {
    let id = UUID()
    let primary: DirectPlaybackItem
    let playlist: [DirectPlaybackItem]
}

// MARK: - Result Row

private struct PanResourceResultRow: View {
    @Environment(\.themePalette) private var palette
    let item: PanSearchResultItem
    let isProviderConnected: Bool
    let liveness: PanResourceLiveness
    let isBusy: Bool
    let isTransferLocked: Bool
    let onInstantPlay: () -> Void
    let onSaveToFolder: () -> Void
    let onPreviewFiles: (() -> Void)?
    let onCheckLiveness: () -> Void
    let onCopyLink: () -> Void
    let onOpenExternal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerLine
            tagsLine
            metaLine
            actionButtonsLine
        }
        .padding(.vertical, 4)
    }

    private var headerLine: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(item.cloudKind.shortLabel)
                .font(.caption2.weight(.bold))
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(badgeColor.opacity(0.16), in: Capsule())
                .foregroundStyle(badgeColor)

            Text(item.title)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .foregroundStyle(.primary)

            Spacer(minLength: 4)

            if isBusy {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var tagsLine: some View {
        if !item.qualityTags.isEmpty || item.extractionCode != nil || liveness.badgeText != nil {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(item.qualityTags, id: \.self) { tag in
                        Text(tag)
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.fill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .foregroundStyle(palette.secondaryText)
                    }
                    if let code = item.extractionCode, !code.isEmpty {
                        Text("码: \(code)")
                            .font(.caption2.monospaced().weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .foregroundStyle(.orange)
                    }
                    if let liveText = liveness.badgeText {
                        Text(liveText)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(livenessColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .foregroundStyle(livenessColor)
                    }
                }
            }
        }
    }

    private var metaLine: some View {
        HStack(spacing: 8) {
            Text(item.sourceName)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if let date = item.publishedAt {
                Text("·")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(date, style: .relative)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("验活", action: onCheckLiveness)
                .font(.caption2)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
        }
    }

    private var actionButtonsLine: some View {
        HStack(spacing: 8) {
            if item.cloudKind.supportsInAppTransferAndPlay && isProviderConnected {
                Button {
                    onInstantPlay()
                } label: {
                    Label("转存并播放", systemImage: "play.fill")
                        .font(.caption.weight(.semibold))
                }
                .plozzActionButton()
                .controlSize(.small)
                .disabled(isTransferLocked)

                Button {
                    onSaveToFolder()
                } label: {
                    Label("存到目录", systemImage: "folder.badge.plus")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isTransferLocked)

                if let onPreviewFiles {
                    Button {
                        onPreviewFiles()
                    } label: {
                        Label("选集", systemImage: "list.bullet")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isTransferLocked)
                }
            } else {
                Button {
                    onOpenExternal()
                } label: {
                    Label("打开链接", systemImage: "arrow.up.right.square")
                        .font(.caption.weight(.semibold))
                }
                .plozzActionButton()
                .controlSize(.small)

                Button {
                    onCopyLink()
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Spacer()

            Menu {
                Button("复制链接与提取码", action: onCopyLink)
                Button("外部浏览器/App 打开", action: onOpenExternal)
                Button("检测链接是否有效", action: onCheckLiveness)
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    private var badgeColor: Color {
        switch item.cloudKind {
        case .quark: return .indigo
        case .baidu: return .blue
        case .cloud123: return .teal
        case .aliyun: return .orange
        case .uc: return .purple
        case .xunlei: return .cyan
        case .magnet, .ed2k: return .pink
        default: return .secondary
        }
    }

    private var livenessColor: Color {
        switch liveness {
        case .alive: return .green
        case .expired: return .red
        case .needsExtractionCode: return .orange
        default: return .secondary
        }
    }
}

// MARK: - Quark Share File Preview & Episode Picker Sheet

public struct PanSharePreviewSheet: View {
    public let item: PanSearchResultItem
    public let accounts: [CloudDriveAccount]
    public let defaultFolderPath: String
    public var onConfirm: (CloudDriveAccount, String, [QuarkPanShareFileItem], Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedAccountID: String
    @State private var targetFolderPath: String
    @State private var shareFiles: [QuarkPanShareFileItem] = []
    @State private var selectedFIDs: Set<String> = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    public init(
        item: PanSearchResultItem,
        accounts: [CloudDriveAccount],
        defaultFolderPath: String,
        onConfirm: @escaping (CloudDriveAccount, String, [QuarkPanShareFileItem], Bool) -> Void
    ) {
        self.item = item
        self.accounts = accounts
        self.defaultFolderPath = defaultFolderPath
        self.onConfirm = onConfirm
        _selectedAccountID = State(initialValue: accounts.first?.id ?? "")
        _targetFolderPath = State(initialValue: defaultFolderPath)
    }

    private var selectedAccount: CloudDriveAccount? {
        accounts.first { $0.id == selectedAccountID } ?? accounts.first
    }

    private var selectedItems: [QuarkPanShareFileItem] {
        shareFiles.filter { selectedFIDs.contains($0.fid) }
    }

    public var body: some View {
        List {
            Section("保存目标") {
                if accounts.count > 1 {
                    Picker("账号", selection: $selectedAccountID) {
                        ForEach(accounts) { acc in
                            Text(acc.displayName).tag(acc.id)
                        }
                    }
                }
                TextField("目标目录（如 Plozz/剧集）", text: $targetFolderPath)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            Section {
                if isLoading {
                    HStack {
                        Spacer()
                        ProgressView("正在读取分享目录…")
                        Spacer()
                    }
                } else {
                    ForEach(shareFiles) { entry in
                        Button {
                            if selectedFIDs.contains(entry.fid) {
                                selectedFIDs.remove(entry.fid)
                            } else {
                                selectedFIDs.insert(entry.fid)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: selectedFIDs.contains(entry.fid) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selectedFIDs.contains(entry.fid) ? PersonalMediaButtonTheme.primaryBlue : .secondary)
                                Image(systemName: entry.isDirectory ? "folder.fill" : "film")
                                    .foregroundStyle(.blue)
                                Text(entry.fileName)
                                    .lineLimit(1)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if entry.sizeBytes > 0 {
                                    Text(ByteCountFormatter.string(fromByteCount: entry.sizeBytes, countStyle: .file))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            } header: {
                HStack {
                    Text("分享内容（已选 \(selectedFIDs.count)/\(shareFiles.count)）")
                    Spacer()
                    if !shareFiles.isEmpty {
                        Button(selectedFIDs.count == shareFiles.count ? "全不选" : "全选") {
                            if selectedFIDs.count == shareFiles.count {
                                selectedFIDs.removeAll()
                            } else {
                                selectedFIDs = Set(shareFiles.map(\.fid))
                            }
                        }
                        .font(.caption)
                    }
                }
            }
        }
        .navigationTitle("预览选集")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }
            }
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 8) {
                    Button("仅保存") {
                        guard let acc = selectedAccount else { return }
                        onConfirm(acc, targetFolderPath, selectedItems, false)
                        dismiss()
                    }
                    .disabled(selectedItems.isEmpty || selectedAccount == nil)

                    Button("保存并播放") {
                        guard let acc = selectedAccount else { return }
                        onConfirm(acc, targetFolderPath, selectedItems, true)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(selectedItems.isEmpty || selectedAccount == nil)
                }
            }
        }
        .task(id: selectedAccountID) {
            await loadShareContents()
        }
    }

    private func loadShareContents() async {
        guard let account = selectedAccount,
              let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id),
              let parsed = QuarkPanShareService.parseShareLink(item.shareInputWithCode) else {
            errorMessage = "无法解析分享链接或账号凭证缺失"
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let service = QuarkPanShareService()
        do {
            let session = try await service.fetchShareToken(
                pwdID: parsed.pwdID,
                passcode: parsed.passcode ?? item.extractionCode,
                tokens: tokens
            )
            guard !Task.isCancelled else { return }
            let files = try await service.listSharedFiles(
                pwdID: parsed.pwdID,
                stoken: session.stoken,
                page: 1,
                pageSize: 100,
                tokens: tokens
            )
            guard !Task.isCancelled else { return }
            shareFiles = files
            selectedFIDs = Set(files.map(\.fid))
        } catch {
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }
}
