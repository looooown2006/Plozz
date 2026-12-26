import SwiftUI
import CoreUI
import MediaTransportCore
import MediaTransportCloudDrive
import MediaTransportLocal
import ProviderFnOS

/// Unified browser for all connected personal storage sources (P069):
/// - Instant `StorageQuickSwitcherBar` (N084) across Quark/Baidu/123/Local/fnOS
/// - Full Quark Pan browsing: SVIP & quota badge, recycle bin, rename/move/delete/create folder,
///   share-link one-tap save, offline download enqueue, and `Cookie`/`Referer` header forwarding
/// - Virtualized lazy grid/list mode, O(1) cached sort/filter (including 4K/1080p resolution sort, B082),
///   debounced search, and instant thumbnail LRU cache (`PhotoGalleryImageCache`)
public struct CloudAndLocalBrowserView: View {
    public var onPlayRemoteURL: ((String, URL, TimeInterval) -> Void)?

    @State private var localSources: [LocalMediaSource] = []
    @State private var cloudAccounts: [CloudDriveAccount] = []
    @State private var fnOSAccounts: [FnOSServerAccount] = []
    @State private var showingAddStorage = false
    @State private var showingQuarkShareImport = false
    @State private var showingPanSearch = false
    @State private var showingLiveDebug = false
    @State private var selectedQuickDestinationID: String?
    @State private var quickNavCloudAccount: CloudDriveAccount?
    @State private var quickNavLocalSource: LocalMediaSource?
    @State private var quickNavFnOSAccount: FnOSServerAccount?

    public init(onPlayRemoteURL: ((String, URL, TimeInterval) -> Void)? = nil) {
        self.onPlayRemoteURL = onPlayRemoteURL
    }

    private var switchDestinations: [StorageSwitchDestination] {
        var list: [StorageSwitchDestination] = []
        for account in cloudAccounts {
            list.append(StorageSwitchDestination(
                id: "cloud::\(account.id)",
                title: account.displayName,
                systemImage: account.provider.systemImage,
                kind: .cloud,
                badgeText: account.provider == .quarkPan ? "夸克" : nil
            ))
        }
        for source in localSources {
            list.append(StorageSwitchDestination(
                id: "local::\(source.id)",
                title: source.displayName,
                systemImage: "folder.fill",
                kind: .local
            ))
        }
        for account in fnOSAccounts {
            list.append(StorageSwitchDestination(
                id: "fnos::\(account.id)",
                title: account.displayName,
                systemImage: "server.rack",
                kind: .fnOS
            ))
        }
        return list
    }

    public var body: some View {
        VStack(spacing: 0) {
            StorageQuickSwitcherBar(
                destinations: switchDestinations,
                selectedID: selectedQuickDestinationID
            ) { destination in
                selectedQuickDestinationID = destination.id
                openQuickDestination(destination)
            }

            List {
                panResourceSearchSection
                localSourcesSection
                cloudDrivesSection
                fnOSServersSection
                offlineDownloadsSection
            }
            .refreshable {
                await reloadSources()
            }
        }
        .navigationTitle("资源库")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                HStack(spacing: 12) {
                    Button {
                        showingLiveDebug = true
                    } label: {
                        Image(systemName: "ladybug.fill")
                    }
                    .accessibilityLabel("实时远程调试")

                    Button {
                        showingPanSearch = true
                    } label: {
                        Image(systemName: "magnifyingglass.circle")
                    }
                    .accessibilityLabel("全网搜盘")

                    Button {
                        showingQuarkShareImport = true
                    } label: {
                        Image(systemName: "link.badge.plus")
                    }
                    .accessibilityLabel("夸克分享转存")

                    Button {
                        showingAddStorage = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("添加存储")
                }
            }
        }
        .navigationDestination(item: $quickNavCloudAccount) { account in
            CloudDirectoryListingView(account: account, relativePath: "", onPlayURL: onPlayRemoteURL)
        }
        .navigationDestination(item: $quickNavLocalSource) { source in
            LocalDirectoryListingView(source: source, relativePath: "", onPlayURL: onPlayRemoteURL)
        }
        .navigationDestination(item: $quickNavFnOSAccount) { account in
            FnOSLibraryBrowserView(account: account, onPlayURL: onPlayRemoteURL)
        }
        .sheet(isPresented: $showingAddStorage, onDismiss: {
            Task { await reloadSources() }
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
        .sheet(isPresented: $showingQuarkShareImport) {
            NavigationStack {
                QuarkPanShareImportSheet()
            }
        }
        .sheet(isPresented: $showingLiveDebug) {
            PlozzLiveDebugSheet()
        }
        .sheet(isPresented: $showingPanSearch, onDismiss: {
            Task { await reloadSources() }
        }) {
            NavigationStack {
                PanResourceSearchView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { showingPanSearch = false }
                        }
                    }
            }
        }
        .task {
            await reloadSources()
        }
        .onReceive(NotificationCenter.default.publisher(for: .plozzCloudAccountsDidChange)) { _ in
            Task { await reloadSources() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .plozzPersonalMediaLibraryRefreshRequested)) { _ in
            Task { await reloadSources() }
        }
    }

    private var panResourceSearchSection: some View {
        Section {
            NavigationLink {
                PanResourceSearchView()
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("全网搜盘")
                            .font(.subheadline.weight(.semibold))
                        Text("聚合搜片 · 存到指定目录 · 一键转存直看")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var localSourcesSection: some View {
        Section("本机存储") {
            if localSources.isEmpty {
                Button {
                    showingAddStorage = true
                } label: {
                    Label("添加本机文件或文件夹", systemImage: "folder.badge.plus")
                }
            } else {
                ForEach(localSources) { source in
                    NavigationLink {
                        LocalDirectoryListingView(
                            source: source,
                            relativePath: "",
                            onPlayURL: onPlayRemoteURL
                        )
                    } label: {
                        Label(source.displayName, systemImage: "folder.fill")
                    }
                }
            }
        }
    }

    private var cloudDrivesSection: some View {
        Section("网盘（直连）") {
            if cloudAccounts.isEmpty {
                Button {
                    showingAddStorage = true
                } label: {
                    Label("添加夸克 / 百度 / 123 等网盘", systemImage: "plus.circle")
                }
            } else {
                ForEach(cloudAccounts) { account in
                    NavigationLink {
                        CloudDirectoryListingView(
                            account: account,
                            relativePath: "",
                            onPlayURL: onPlayRemoteURL
                        )
                    } label: {
                        HStack {
                            Label(account.displayName, systemImage: account.provider.systemImage)
                            Spacer()
                            if let user = account.userName {
                                Text(user).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            Task {
                                await CloudDriveAccountStore.shared.removeAccount(id: account.id)
                                NotificationCenter.default.post(name: .plozzCloudAccountsDidChange, object: nil)
                                await reloadSources()
                            }
                        } label: {
                            Label("移除网盘账号", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private var fnOSServersSection: some View {
        Section("飞牛影视（fnOS）") {
            if fnOSAccounts.isEmpty {
                Button {
                    showingAddStorage = true
                } label: {
                    Label("连接飞牛服务器", systemImage: "server.rack")
                }
            } else {
                ForEach(fnOSAccounts) { account in
                    NavigationLink {
                        FnOSLibraryBrowserView(account: account, onPlayURL: onPlayRemoteURL)
                    } label: {
                        HStack {
                            Label(account.displayName, systemImage: "server.rack")
                            Spacer()
                            Text(account.username).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .contextMenu {
                        Button(role: .destructive) {
                            Task {
                                await FnOSAccountStore.shared.removeAccount(id: account.id)
                                NotificationCenter.default.post(name: .plozzCloudAccountsDidChange, object: nil)
                                await reloadSources()
                            }
                        } label: {
                            Label("移除飞牛服务器", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private var offlineDownloadsSection: some View {
        Section("离线与片单") {
            NavigationLink {
                OfflineDownloadsCenterView()
            } label: {
                Label("离线下载中心", systemImage: "arrow.down.circle")
            }
            NavigationLink {
                CustomCollectionsView()
            } label: {
                Label("片单与收藏夹", systemImage: "rectangle.stack")
            }
        }
    }

    private func openQuickDestination(_ dest: StorageSwitchDestination) {
        switch dest.kind {
        case .cloud:
            let rawID = String(dest.id.dropFirst("cloud::".count))
            quickNavCloudAccount = cloudAccounts.first { $0.id == rawID }
        case .local:
            let rawID = String(dest.id.dropFirst("local::".count))
            quickNavLocalSource = localSources.first { $0.id == rawID }
        case .fnOS:
            let rawID = String(dest.id.dropFirst("fnos::".count))
            quickNavFnOSAccount = fnOSAccounts.first { $0.id == rawID }
        }
    }

    private func reloadSources() async {
        localSources = await LocalMediaSourceStore.shared.sources()
        cloudAccounts = await CloudDriveAccountStore.shared.accounts()
        fnOSAccounts = await FnOSAccountStore.shared.accounts()
    }
}

private struct PhotoGalleryPresentation: Identifiable {
    let id = UUID()
    let urls: [URL]
    let initialIndex: Int
    let headers: [String: String]
}

enum BrowserLayoutMode: String {
    case list
    case grid
}

struct CloudDirectoryListingView: View {
    let account: CloudDriveAccount
    let relativePath: String
    let onPlayURL: ((String, URL, TimeInterval) -> Void)?

    @Environment(\.themePalette) private var palette
    @ObservedObject private var prefs = PersonalMediaPreferencesStore.shared
    @ObservedObject private var profileManager = MediaProfileManager.shared

    @State private var entries: [RemoteFileEntry] = []
    @State private var displayedEntries: [RemoteFileEntry] = []
    @State private var layoutMode: BrowserLayoutMode = .list
    @State private var searchText = ""
    @State private var debouncedSearch = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var statusBanner: String?
    @State private var quarkMemberInfo: QuarkPanMemberInfo?

    @State private var photoPresentation: PhotoGalleryPresentation?
    @State private var activePlaybackItem: DirectPlaybackItem?
    @State private var openFileTask: Task<Void, Never>?

    // Quark Pan file management modals
    @State private var showingQuarkShareImport = false
    @State private var showingNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var renamingEntry: RemoteFileEntry?
    @State private var renameDraft = ""
    @State private var movingEntry: RemoteFileEntry?
    @State private var moveDestinationDraft = ""
    @State private var pendingDeleteEntry: RemoteFileEntry?

    private var isQuarkPan: Bool { account.provider == .quarkPan }

    var body: some View {
        Group {
            if layoutMode == .grid {
                gridContentView
            } else {
                listContentView
            }
        }
        .searchable(text: $searchText, prompt: "筛选当前目录")
        .navigationTitle(relativePath.isEmpty ? account.displayName : URL(fileURLWithPath: relativePath).lastPathComponent)
        .toolbar { directoryToolbar }
        .task {
            await loadDirectory()
            if isQuarkPan && relativePath.isEmpty {
                await loadQuarkMemberInfo()
            }
        }
        .onDisappear {
            openFileTask?.cancel()
            openFileTask = nil
        }
        .task(id: searchText) {
            if searchText.isEmpty {
                debouncedSearch = ""
                recomputeDisplayedEntries()
                return
            }
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            debouncedSearch = searchText
            recomputeDisplayedEntries()
        }
        .onChange(of: prefs.general.showHiddenFiles) { _, _ in recomputeDisplayedEntries() }
        .onChange(of: prefs.general.pinFoldersOnTop) { _, _ in recomputeDisplayedEntries() }
        .onChange(of: prefs.playback.resourceSortOrder) { _, _ in recomputeDisplayedEntries() }
        .sheet(isPresented: $showingQuarkShareImport, onDismiss: {
            Task { await loadDirectory() }
        }) {
            NavigationStack {
                QuarkPanShareImportSheet(preferredAccount: account) { res in
                    statusBanner = "已转存 \(res.savedCount) 项"
                }
            }
        }
        .alert("新建文件夹", isPresented: $showingNewFolderAlert) {
            TextField("文件夹名称", text: $newFolderName)
            Button("取消", role: .cancel) {}
            Button("创建") {
                let target = newFolderName
                Task { await createCloudFolder(name: target) }
            }
        }
        .alert("重命名", isPresented: Binding(
            get: { renamingEntry != nil },
            set: { if !$0 { renamingEntry = nil } }
        )) {
            TextField("新名称", text: $renameDraft)
            Button("取消", role: .cancel) { renamingEntry = nil }
            Button("确定") {
                if let entry = renamingEntry {
                    let target = renameDraft
                    Task { await renameCloudEntry(entry, to: target) }
                }
                renamingEntry = nil
            }
        }
        .alert("移动到目录", isPresented: Binding(
            get: { movingEntry != nil },
            set: { if !$0 { movingEntry = nil } }
        )) {
            TextField("目标相对路径（如 电影/4K）", text: $moveDestinationDraft)
            Button("取消", role: .cancel) { movingEntry = nil }
            Button("移动") {
                if let entry = movingEntry {
                    let dest = moveDestinationDraft
                    Task { await moveCloudEntry(entry, toFolder: dest) }
                }
                movingEntry = nil
            }
        }
        .alert("确认删除云端文件？", isPresented: Binding(
            get: { pendingDeleteEntry != nil },
            set: { if !$0 { pendingDeleteEntry = nil } }
        )) {
            Button("取消", role: .cancel) { pendingDeleteEntry = nil }
            Button("删除", role: .destructive) {
                if let entry = pendingDeleteEntry {
                    Task { await deleteCloudEntry(entry) }
                }
                pendingDeleteEntry = nil
            }
        } message: {
            Text(pendingDeleteEntry?.name ?? "")
        }
        .sheet(item: $photoPresentation) { pres in
            NavigationStack {
                PhotoGalleryViewer(photoURLs: pres.urls, initialIndex: pres.initialIndex, httpHeaders: pres.headers)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { photoPresentation = nil }
                        }
                    }
            }
        }
        #if os(iOS) || os(tvOS)
        .fullScreenCover(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item)
        }
        #else
        .sheet(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item)
        }
        #endif
    }

    // MARK: - Subviews

    @ToolbarContentBuilder
    private var directoryToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 12) {
                Button {
                    layoutMode = (layoutMode == .list) ? .grid : .list
                } label: {
                    Image(systemName: layoutMode == .list ? "square.grid.2x2" : "list.bullet")
                }
                .accessibilityLabel("切换视图")

                if isQuarkPan {
                    Menu {
                        Button {
                            newFolderName = ""
                            showingNewFolderAlert = true
                        } label: {
                            Label("新建文件夹", systemImage: "folder.badge.plus")
                        }
                        Button {
                            showingQuarkShareImport = true
                        } label: {
                            Label("分享一键转存", systemImage: "link.badge.plus")
                        }
                        NavigationLink {
                            QuarkPanRecycleBinView(account: account)
                        } label: {
                            Label("回收站", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
    }

    private var listContentView: some View {
        List {
            if let info = quarkMemberInfo {
                QuarkQuotaBannerSection(info: info, account: account)
            }
            if let statusBanner {
                Section {
                    Label(statusBanner, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption)
                }
            }
            if isLoading {
                ProgressView("正在加载 \(account.provider.displayName)…")
            } else if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.footnote)
            } else if displayedEntries.isEmpty {
                ContentUnavailableView(debouncedSearch.isEmpty ? "空目录" : "无匹配文件", systemImage: "folder")
            } else {
                ForEach(displayedEntries, id: \.relativePath) { entry in
                    cloudEntryRow(entry)
                }
            }
        }
    }

    private var gridContentView: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 12)], spacing: 14) {
                ForEach(displayedEntries, id: \.relativePath) { entry in
                    if entry.kind == .directory {
                        NavigationLink {
                            CloudDirectoryListingView(account: account, relativePath: entry.relativePath, onPlayURL: onPlayURL)
                        } label: {
                            BrowserGridCellView(name: entry.name, icon: "folder.fill", tint: palette.accent, size: nil)
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            openFileTask?.cancel()
                            openFileTask = Task { await openCloudFile(entry) }
                        } label: {
                            BrowserGridCellView(name: entry.name, icon: iconName(for: entry.name), tint: palette.accent, size: entry.size)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func cloudEntryRow(_ entry: RemoteFileEntry) -> some View {
        if entry.kind == .directory {
            NavigationLink {
                CloudDirectoryListingView(
                    account: account,
                    relativePath: entry.relativePath,
                    onPlayURL: onPlayURL
                )
            } label: {
                Label(entry.name, systemImage: "folder.fill")
            }
            .contextMenu {
                Button {
                    PersonalMediaRecordsStore.shared.addFavorite(FolderFavoriteEntry(
                        title: entry.name,
                        path: entry.relativePath,
                        sourceName: account.displayName,
                        isFolder: true,
                        isVideo: false
                    ))
                    statusBanner = "已收藏目录：\(entry.name)"
                } label: {
                    Label("加入收藏", systemImage: "star")
                }
                if isQuarkPan {
                    quarkMutableContextMenu(for: entry)
                }
            }
        } else {
            HStack {
                Button {
                    openFileTask?.cancel()
                    openFileTask = Task { await openCloudFile(entry) }
                } label: {
                    HStack {
                        Label(entry.name, systemImage: iconName(for: entry.name))
                            .lineLimit(1)
                        Spacer()
                        if let size = entry.size {
                            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button {
                    Task { await enqueueOfflineDownload(entry) }
                } label: {
                    Image(systemName: "arrow.down.circle")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("离线下载：\(entry.name)")
            }
            .contextMenu {
                Button {
                    Task { await enqueueOfflineDownload(entry) }
                } label: {
                    Label("离线下载", systemImage: "arrow.down.circle")
                }
                if isQuarkPan {
                    quarkMutableContextMenu(for: entry)
                }
            }
        }
    }

    @ViewBuilder
    private func quarkMutableContextMenu(for entry: RemoteFileEntry) -> some View {
        Button {
            renamingEntry = entry
            renameDraft = entry.name
        } label: {
            Label("重命名", systemImage: "pencil")
        }
        Button {
            movingEntry = entry
            moveDestinationDraft = ""
        } label: {
            Label("移动", systemImage: "folder")
        }
        Button(role: .destructive) {
            if prefs.general.confirmBeforeDelete {
                pendingDeleteEntry = entry
            } else {
                Task { await deleteCloudEntry(entry) }
            }
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    // MARK: - Data & Operations

    private func recomputeDisplayedEntries() {
        let sorted = sortAndFilter(
            entries: entries,
            query: debouncedSearch,
            showHidden: prefs.general.showHiddenFiles,
            pinFolders: prefs.general.pinFoldersOnTop,
            sortOrder: prefs.playback.resourceSortOrder
        )
        displayedEntries = sorted.filter { entry in
            profileManager.allowsItem(title: entry.name, sourceKind: account.provider.rawValue)
        }
    }

    private func loadDirectory() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let client = CloudDriveClientFactory.makeClient(for: account.provider)
        let fs = CloudDriveMediaFileSystem(account: account, client: client)
        do {
            let loaded = try await fs.list(relativePath: relativePath)
            guard !Task.isCancelled else { return }
            entries = loaded
            recomputeDisplayedEntries()
        } catch {
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func loadQuarkMemberInfo() async {
        guard let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else { return }
        if let info = try? await QuarkPanClient().fetchMemberInfo(tokens: tokens) {
            quarkMemberInfo = info
        }
    }

    private func openCloudFile(_ entry: RemoteFileEntry) async {
        guard let initialTokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else {
            errorMessage = "登录凭证已过期，请重新登录"
            plozzDebugLog("播放", level: "error", "云盘文件播放失败", meta: ["provider": account.provider.rawValue, "file": entry.name, "error": "credentials missing"])
            return
        }
        let client = CloudDriveClientFactory.makeClient(for: account.provider)
        let fs = CloudDriveMediaFileSystem(account: account, client: client)
        do {
            let desc = try await fs.resolveDownload(relativePath: entry.relativePath)
            guard !Task.isCancelled else { return }
            let latestTokens = (await CloudDriveAccountStore.shared.tokens(for: account.id)) ?? initialTokens
            var headers = desc.headers
            if account.provider == .quarkPan,
               let quarkHeaders = try? QuarkPanClient.scopedDownloadHeaders(for: desc.url, tokens: latestTokens) {
                for (k, v) in quarkHeaders {
                    if k.caseInsensitiveCompare("Cookie") == .orderedSame {
                        let existingCookie = headers[k] ?? headers["cookie"] ?? ""
                        headers[k] = existingCookie.isEmpty ? v : QuarkPanClient.mergeCookieHeader(v, updated: CloudDriveCookieAuthHelper.parseCookieDictionary(existingCookie))
                    } else {
                        headers[k] = v
                    }
                }
            } else if account.provider == .baiduPan, headers["User-Agent"] == nil {
                headers["User-Agent"] = "pan.baidu.com"
            }

            let category = detectCategory(fileName: entry.name)
            let mediaID = "\(account.id)::\(entry.relativePath)"
            let title = URL(fileURLWithPath: entry.name).deletingPathExtension().lastPathComponent
            let resumePosition = PersonalMediaRecordsStore.shared.historyEntry(for: mediaID)?.positionSeconds ?? 0

            // Only open playback after resolution succeeded (Codex #9).
            if category == .image {
                photoPresentation = PhotoGalleryPresentation(urls: [desc.url], initialIndex: 0, headers: headers)
            } else if let onPlayURL {
                onPlayURL(entry.name, desc.url, resumePosition)
            } else {
                activePlaybackItem = DirectPlaybackItem(
                    id: mediaID,
                    title: title,
                    fileName: entry.name,
                    url: desc.url,
                    startPosition: resumePosition,
                    httpHeaders: headers,
                    sourceName: account.displayName,
                    sourceKind: account.provider.rawValue,
                    byteSize: desc.byteSize,
                    cloudProvider: account.provider.rawValue,
                    cloudAccountID: account.id,
                    cloudFileID: entry.stableFileID
                )
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
            plozzDebugLog("播放", level: "error", "云盘文件播放失败", meta: ["provider": account.provider.rawValue, "file": entry.name, "error": error.localizedDescription])
        }
    }

    private func enqueueOfflineDownload(_ entry: RemoteFileEntry) async {
        do {
            _ = try await OfflineDownloadManager.shared.enqueue(
                account: account,
                remotePath: entry.relativePath,
                fileName: entry.name,
                expectedByteSize: entry.size ?? 0
            )
            statusBanner = "已加入离线下载：\(entry.name)"
        } catch {
            errorMessage = "下载任务添加失败：\(error.localizedDescription)"
        }
    }

    private func createCloudFolder(name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else { return }
        do {
            _ = try await QuarkPanClient().createFolder(
                name: trimmed,
                parentRelativePath: relativePath,
                rootPath: account.rootPath,
                tokens: tokens
            )
            statusBanner = "已新建文件夹：\(trimmed)"
            await loadDirectory()
        } catch {
            errorMessage = "新建失败：\(error.localizedDescription)"
        }
    }

    private func renameCloudEntry(_ entry: RemoteFileEntry, to newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else { return }
        do {
            _ = try await QuarkPanClient().renameFile(
                relativePath: entry.relativePath,
                newName: trimmed,
                rootPath: account.rootPath,
                tokens: tokens
            )
            statusBanner = "已重命名为：\(trimmed)"
            await loadDirectory()
        } catch {
            errorMessage = "重命名失败：\(error.localizedDescription)"
        }
    }

    private func moveCloudEntry(_ entry: RemoteFileEntry, toFolder destPath: String) async {
        guard let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else { return }
        do {
            _ = try await QuarkPanClient().moveFiles(
                relativePaths: [entry.relativePath],
                destinationFolderPath: destPath.trimmingCharacters(in: .whitespacesAndNewlines),
                rootPath: account.rootPath,
                tokens: tokens
            )
            statusBanner = "已移动：\(entry.name)"
            await loadDirectory()
        } catch {
            errorMessage = "移动失败：\(error.localizedDescription)"
        }
    }

    private func deleteCloudEntry(_ entry: RemoteFileEntry) async {
        guard let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else { return }
        do {
            _ = try await QuarkPanClient().deleteFiles(
                relativePaths: [entry.relativePath],
                rootPath: account.rootPath,
                tokens: tokens
            )
            statusBanner = "已移入回收站：\(entry.name)"
            await loadDirectory()
        } catch {
            errorMessage = "删除失败：\(error.localizedDescription)"
        }
    }
}

private struct QuarkQuotaBannerSection: View {
    let info: QuarkPanMemberInfo
    let account: CloudDriveAccount
    @Environment(\.themePalette) private var palette

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(info.nickname ?? account.displayName)
                        .font(.subheadline.weight(.semibold))
                    Text(info.vipTier.displayName)
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(info.isVIP ? Color.orange.opacity(0.2) : palette.fill, in: Capsule())
                        .foregroundStyle(info.isVIP ? Color.orange : palette.secondaryText)
                    Spacer()
                    NavigationLink("回收站") {
                        QuarkPanRecycleBinView(account: account)
                    }
                    .font(.caption)
                }

                ProgressView(value: info.usedRatio)
                    .tint(info.isVIP ? .orange : ThemePalette.brandBlue)

                HStack {
                    Text("已用 \(ByteCountFormatter.string(fromByteCount: info.usedCapacityBytes, countStyle: .file))")
                    Spacer()
                    Text("总容量 \(ByteCountFormatter.string(fromByteCount: info.totalCapacityBytes, countStyle: .file))")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }
}

struct LocalDirectoryListingView: View {
    let source: LocalMediaSource
    let relativePath: String
    let onPlayURL: ((String, URL, TimeInterval) -> Void)?

    @Environment(\.themePalette) private var palette
    @ObservedObject private var prefs = PersonalMediaPreferencesStore.shared

    @State private var entries: [RemoteFileEntry] = []
    @State private var displayedEntries: [RemoteFileEntry] = []
    @State private var layoutMode: BrowserLayoutMode = .list
    @State private var searchText = ""
    @State private var debouncedSearch = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var photoPresentation: PhotoGalleryPresentation?
    @State private var activePlaybackItem: DirectPlaybackItem?
    @State private var activePlaylist: [DirectPlaybackItem] = []
    @State private var pendingDeleteEntry: RemoteFileEntry?
    @State private var renamingEntry: RemoteFileEntry?
    @State private var renameText = ""

    var body: some View {
        Group {
            if layoutMode == .grid {
                localGridContent
            } else {
                localListContent
            }
        }
        .searchable(text: $searchText, prompt: "筛选当前目录")
        .navigationTitle(relativePath.isEmpty ? source.displayName : URL(fileURLWithPath: relativePath).lastPathComponent)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    layoutMode = (layoutMode == .list) ? .grid : .list
                } label: {
                    Image(systemName: layoutMode == .list ? "square.grid.2x2" : "list.bullet")
                }
            }
        }
        .task(id: prefs.general.showHiddenFiles) {
            await reload()
        }
        .task(id: searchText) {
            if searchText.isEmpty {
                debouncedSearch = ""
                recomputeDisplayedEntries()
                return
            }
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            debouncedSearch = searchText
            recomputeDisplayedEntries()
        }
        .onChange(of: prefs.general.pinFoldersOnTop) { _, _ in recomputeDisplayedEntries() }
        .onChange(of: prefs.playback.resourceSortOrder) { _, _ in recomputeDisplayedEntries() }
        .alert("确认删除？", isPresented: Binding(
            get: { pendingDeleteEntry != nil },
            set: { if !$0 { pendingDeleteEntry = nil } }
        )) {
            Button("取消", role: .cancel) { pendingDeleteEntry = nil }
            Button("删除", role: .destructive) {
                if let entry = pendingDeleteEntry {
                    Task { await deleteLocalEntry(entry) }
                }
                pendingDeleteEntry = nil
            }
        } message: {
            Text(pendingDeleteEntry?.name ?? "")
        }
        .alert("重命名文件", isPresented: Binding(
            get: { renamingEntry != nil },
            set: { if !$0 { renamingEntry = nil } }
        )) {
            TextField("新名称", text: $renameText)
            Button("取消", role: .cancel) { renamingEntry = nil }
            Button("确定") {
                if let entry = renamingEntry {
                    let targetName = renameText
                    Task { await renameLocalEntry(entry, to: targetName) }
                }
                renamingEntry = nil
            }
        }
        .sheet(item: $photoPresentation) { pres in
            NavigationStack {
                PhotoGalleryViewer(photoURLs: pres.urls, initialIndex: pres.initialIndex)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { photoPresentation = nil }
                        }
                    }
            }
        }
        #if os(iOS) || os(tvOS)
        .fullScreenCover(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item, playlist: activePlaylist)
        }
        #else
        .sheet(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item, playlist: activePlaylist)
        }
        #endif
    }

    private var localListContent: some View {
        List {
            if isLoading {
                ProgressView("正在读取目录…")
            }
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.footnote)
            }
            if !isLoading && displayedEntries.isEmpty {
                ContentUnavailableView(debouncedSearch.isEmpty ? "空目录" : "无匹配文件", systemImage: "folder")
            } else {
                ForEach(displayedEntries, id: \.relativePath) { entry in
                    if entry.kind == .directory {
                        NavigationLink {
                            LocalDirectoryListingView(
                                source: source,
                                relativePath: entry.relativePath,
                                onPlayURL: onPlayURL
                            )
                        } label: {
                            Label(entry.name, systemImage: "folder.fill")
                        }
                        .contextMenu {
                            Button {
                                PersonalMediaRecordsStore.shared.addFavorite(FolderFavoriteEntry(
                                    title: entry.name,
                                    path: entry.relativePath,
                                    sourceName: source.displayName,
                                    isFolder: true,
                                    isVideo: false
                                ))
                            } label: {
                                Label("加入收藏", systemImage: "star")
                            }
                        }
                    } else {
                        Button {
                            openLocalFile(entry)
                        } label: {
                            HStack {
                                Label(entry.name, systemImage: iconName(for: entry.name))
                                    .lineLimit(1)
                                Spacer()
                                if let size = entry.size {
                                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .contextMenu {
                            Button {
                                renamingEntry = entry
                                let url = URL(fileURLWithPath: entry.name)
                                renameText = prefs.general.editExtensionWhenRenaming
                                    ? entry.name
                                    : url.deletingPathExtension().lastPathComponent
                            } label: {
                                Label("重命名", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                if prefs.general.confirmBeforeDelete {
                                    pendingDeleteEntry = entry
                                } else {
                                    Task { await deleteLocalEntry(entry) }
                                }
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
        }
    }

    private var localGridContent: some View {
        let rootURL = source.resolveURL()
        return ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 12)], spacing: 14) {
                ForEach(displayedEntries, id: \.relativePath) { entry in
                    if entry.kind == .directory {
                        NavigationLink {
                            LocalDirectoryListingView(source: source, relativePath: entry.relativePath, onPlayURL: onPlayURL)
                        } label: {
                            BrowserGridCellView(name: entry.name, icon: "folder.fill", tint: palette.accent, size: nil)
                        }
                        .buttonStyle(.plain)
                    } else {
                        let fileURL = rootURL.appendingPathComponent(entry.relativePath)
                        Button {
                            openLocalFile(entry)
                        } label: {
                            if detectCategory(fileName: entry.name) == .image {
                                LocalThumbnailGridCell(url: fileURL, name: entry.name)
                            } else {
                                BrowserGridCellView(name: entry.name, icon: iconName(for: entry.name), tint: palette.accent, size: entry.size)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(16)
        }
    }

    private func recomputeDisplayedEntries() {
        displayedEntries = sortAndFilter(
            entries: entries,
            query: debouncedSearch,
            showHidden: prefs.general.showHiddenFiles,
            pinFolders: prefs.general.pinFoldersOnTop,
            sortOrder: prefs.playback.resourceSortOrder
        )
    }

    private func reload() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let fs = LocalFolderMediaFileSystem(
            rootURL: source.resolveURL(),
            includeHiddenFiles: prefs.general.showHiddenFiles
        )
        do {
            let loaded = try await fs.list(relativePath: relativePath)
            guard !Task.isCancelled else { return }
            entries = loaded
            recomputeDisplayedEntries()
        } catch {
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func openLocalFile(_ entry: RemoteFileEntry) {
        let rootURL = source.resolveURL()
        let fileURL = rootURL.appendingPathComponent(entry.relativePath)
        let category = detectCategory(fileName: entry.name)
        let mediaID = "local::\(fileURL.path)"
        let title = fileURL.deletingPathExtension().lastPathComponent
        let resumePosition = PersonalMediaRecordsStore.shared.historyEntry(for: mediaID)?.positionSeconds ?? 0

        if category == .image {
            let imageEntries = displayedEntries.filter { $0.kind != .directory && detectCategory(fileName: $0.name) == .image }
            let urls = imageEntries.map { rootURL.appendingPathComponent($0.relativePath) }
            let initialIdx = imageEntries.firstIndex(where: { $0.relativePath == entry.relativePath }) ?? 0
            photoPresentation = PhotoGalleryPresentation(
                urls: urls.isEmpty ? [fileURL] : urls,
                initialIndex: initialIdx,
                headers: [:]
            )
        } else if let onPlayURL {
            onPlayURL(entry.name, fileURL, resumePosition)
        } else {
            let siblingMedia: [DirectPlaybackItem] = displayedEntries.compactMap { candidate in
                guard candidate.kind != .directory else { return nil }
                let cat = detectCategory(fileName: candidate.name)
                guard cat == .video || cat == .audio else { return nil }
                let candidateURL = rootURL.appendingPathComponent(candidate.relativePath)
                let candID = "local::\(candidateURL.path)"
                return DirectPlaybackItem(
                    id: candID,
                    title: candidateURL.deletingPathExtension().lastPathComponent,
                    fileName: candidate.name,
                    url: candidateURL,
                    startPosition: candID == mediaID ? resumePosition : 0,
                    sourceName: source.displayName,
                    sourceKind: "local",
                    byteSize: candidate.size ?? 0
                )
            }
            activePlaylist = siblingMedia
            activePlaybackItem = DirectPlaybackItem(
                id: mediaID,
                title: title,
                fileName: entry.name,
                url: fileURL,
                startPosition: resumePosition,
                sourceName: source.displayName,
                sourceKind: "local",
                byteSize: entry.size ?? 0
            )
        }
    }

    private func deleteLocalEntry(_ entry: RemoteFileEntry) async {
        let rootURL = source.resolveURL()
        let fileURL = rootURL.appendingPathComponent(entry.relativePath)
        do {
            try await Task.detached(priority: .userInitiated) {
                let accessed = rootURL.startAccessingSecurityScopedResource()
                defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
                try FileManager.default.removeItem(at: fileURL)
            }.value
            await reload()
        } catch {
            errorMessage = "删除失败：\(error.localizedDescription)"
        }
    }

    private func renameLocalEntry(_ entry: RemoteFileEntry, to newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              trimmed != ".",
              trimmed != ".." else {
            errorMessage = "文件名包含无效字符"
            return
        }
        let rootURL = source.resolveURL()
        let oldURL = rootURL.appendingPathComponent(entry.relativePath)
        let finalName: String
        if prefs.general.editExtensionWhenRenaming || oldURL.pathExtension.isEmpty {
            finalName = trimmed
        } else {
            finalName = "\(trimmed).\(oldURL.pathExtension)"
        }
        let newURL = oldURL.deletingLastPathComponent().appendingPathComponent(finalName)
        do {
            try await Task.detached(priority: .userInitiated) {
                let accessed = rootURL.startAccessingSecurityScopedResource()
                defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
                try FileManager.default.moveItem(at: oldURL, to: newURL)
            }.value
            await reload()
        } catch {
            errorMessage = "重命名失败：\(error.localizedDescription)"
        }
    }
}

private struct LocalThumbnailGridCell: View {
    let url: URL
    let name: String
    @Environment(\.themePalette) private var palette
    @State private var thumb: CGImage?

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.fill)
                if let thumb {
                    Image(decorative: thumb, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "photo")
                        .font(.title2)
                        .foregroundStyle(palette.secondaryText)
                }
            }
            .frame(height: 84)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            Text(name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .foregroundStyle(palette.primaryText)
        }
        .task(id: url) {
            thumb = await PhotoGalleryImageCache.shared.loadDownsampledImage(from: url, maxPixelSize: 240)
        }
    }
}

struct FnOSLibraryBrowserView: View {
    let account: FnOSServerAccount
    let onPlayURL: ((String, URL, TimeInterval) -> Void)?
    @Environment(\.themePalette) private var palette

    @State private var items: [FnOSMediaItem] = []
    @State private var displayedItems: [FnOSMediaItem] = []
    @State private var searchText = ""
    @State private var debouncedSearch = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var activePlaybackItem: DirectPlaybackItem?
    @State private var playTask: Task<Void, Never>?

    var body: some View {
        List {
            if isLoading {
                ProgressView("正在加载飞牛媒体库…")
            } else if let errorMessage {
                Text(errorMessage).foregroundStyle(palette.errorText).font(.footnote)
            } else if displayedItems.isEmpty {
                ContentUnavailableView(debouncedSearch.isEmpty ? "暂无内容" : "无匹配影片", systemImage: "film")
            } else {
                ForEach(displayedItems) { item in
                    Button {
                        playTask?.cancel()
                        playTask = Task { await playItem(item) }
                    } label: {
                        HStack(spacing: 12) {
                            AsyncImage(url: item.posterURL) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                palette.fill
                            }
                            .frame(width: 48, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title).font(.subheadline.weight(.semibold))
                                if let year = item.year {
                                    Text("\(year) · \(item.mediaType)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: "搜索影片")
        .navigationTitle(account.displayName)
        .task { await loadItems() }
        .onDisappear {
            playTask?.cancel()
            playTask = nil
        }
        .task(id: searchText) {
            if searchText.isEmpty {
                debouncedSearch = ""
                recomputeDisplayedItems()
                return
            }
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled else { return }
            debouncedSearch = searchText
            recomputeDisplayedItems()
        }
        #if os(iOS) || os(tvOS)
        .fullScreenCover(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item)
        }
        #else
        .sheet(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item)
        }
        #endif
    }

    private func recomputeDisplayedItems() {
        let query = debouncedSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            displayedItems = items
            return
        }
        displayedItems = items.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    private func loadItems() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        guard let token = await FnOSAccountStore.shared.token(for: account.id) else {
            errorMessage = "飞牛登录状态已失效"
            return
        }
        do {
            let loaded = try await FnOSClient().fetchLibraryItems(baseURL: account.baseURL, token: token)
            guard !Task.isCancelled else { return }
            items = loaded
            recomputeDisplayedItems()
        } catch {
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func playItem(_ item: FnOSMediaItem) async {
        guard let token = await FnOSAccountStore.shared.token(for: account.id) else { return }
        do {
            let streamURL = try await FnOSClient().resolveStreamURL(
                baseURL: account.baseURL,
                token: token,
                itemGUID: item.id
            )
            guard !Task.isCancelled else { return }
            let startPosition = item.resumeSeconds ?? 0
            let mediaID = "fnos::\(account.id)::\(item.id)"
            if let onPlayURL {
                onPlayURL(item.title, streamURL, startPosition)
            } else {
                activePlaybackItem = DirectPlaybackItem(
                    id: mediaID,
                    title: item.title,
                    fileName: item.title,
                    url: streamURL,
                    startPosition: startPosition,
                    sourceName: account.displayName,
                    sourceKind: "fnos"
                )
            }
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = error.localizedDescription
        }
    }
}

private struct BrowserGridCellView: View {
    let name: String
    let icon: String
    let tint: Color
    let size: Int64?
    @Environment(\.themePalette) private var palette

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(palette.fill)
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(tint)
            }
            .frame(height: 84)

            Text(name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .foregroundStyle(palette.primaryText)

            if let size, size > 0 {
                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                    .font(.caption2)
                    .foregroundStyle(palette.secondaryText)
            }
        }
    }
}

private func sortAndFilter(
    entries: [RemoteFileEntry],
    query: String,
    showHidden: Bool,
    pinFolders: Bool,
    sortOrder: ResourceSortOrder
) -> [RemoteFileEntry] {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let filtered = entries.filter { entry in
        guard showHidden || !entry.name.hasPrefix(".") else { return false }
        guard !trimmed.isEmpty else { return true }
        return entry.name.lowercased().contains(trimmed)
    }
    return filtered.sorted { lhs, rhs in
        if pinFolders && lhs.kind != rhs.kind {
            return lhs.kind == .directory
        }
        switch sortOrder {
        case .sizeDescending:
            let lSize = lhs.size ?? 0
            let rSize = rhs.size ?? 0
            if lSize != rSize { return lSize > rSize }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        case .resolutionDescending:
            // Rank 4K/2160p > 1080p > 720p > SD before falling back to file size & name (B082).
            let lRank = resolutionRank(for: lhs.name)
            let rRank = resolutionRank(for: rhs.name)
            if lRank != rRank { return lRank > rRank }
            let lSize = lhs.size ?? 0
            let rSize = rhs.size ?? 0
            if lSize != rSize { return lSize > rSize }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        case .default, .nameAscending:
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

private func resolutionRank(for fileName: String) -> Int {
    let upper = fileName.uppercased()
    if upper.contains("4K") || upper.contains("2160P") || upper.contains("UHD") { return 4 }
    if upper.contains("1080P") || upper.contains("FHD") { return 3 }
    if upper.contains("720P") || upper.contains("HD") { return 2 }
    return 1
}

private func detectCategory(fileName: String) -> MediaRecordCategory {
    let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
    if ["jpg", "jpeg", "png", "heic", "webp", "gif", "bmp"].contains(ext) {
        return .image
    }
    if ["flac", "ape", "wav", "alac", "dsd", "dsf", "dff", "mp3", "m4a", "aac", "ogg", "opus"].contains(ext) {
        return .audio
    }
    return .video
}

private func iconName(for fileName: String) -> String {
    switch detectCategory(fileName: fileName) {
    case .image: return "photo"
    case .audio: return "music.note"
    case .video, .all: return "film"
    }
}
