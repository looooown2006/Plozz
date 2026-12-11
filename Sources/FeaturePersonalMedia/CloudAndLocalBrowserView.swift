import SwiftUI
import MediaTransportCore
import MediaTransportCloudDrive
import MediaTransportLocal
import ProviderFnOS

/// Unified browser for all connected personal storage sources:
/// - Local device folders (`LocalMediaSourceStore`)
/// - Cloud Drives (Baidu Pan, 123 Pan, Guangya, OneDrive, Google Drive, Dropbox)
/// - fnOS (飞牛影视) media servers
///
/// Uses cached sorted/filtered entries with debounced search, off-MainActor file ops,
/// sibling photo gallery opening, and avoids unused `PersonalMediaRecordsStore` body subscriptions.
public struct CloudAndLocalBrowserView: View {
    public var onPlayRemoteURL: ((String, URL, TimeInterval) -> Void)?

    @State private var localSources: [LocalMediaSource] = []
    @State private var cloudAccounts: [CloudDriveAccount] = []
    @State private var fnOSAccounts: [FnOSServerAccount] = []
    @State private var showingAddStorage = false

    public init(onPlayRemoteURL: ((String, URL, TimeInterval) -> Void)? = nil) {
        self.onPlayRemoteURL = onPlayRemoteURL
    }

    public var body: some View {
        List {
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

            Section("网盘（直连）") {
                if cloudAccounts.isEmpty {
                    Button {
                        showingAddStorage = true
                    } label: {
                        Label("添加网盘账号", systemImage: "plus.circle")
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
                    }
                }
            }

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
                    }
                }
            }
        }
        .navigationTitle("资源库")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingAddStorage = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showingAddStorage, onDismiss: {
            Task { await reloadSources() }
        }) {
            NavigationStack {
                AddNetworkStorageView()
            }
        }
        .task {
            await reloadSources()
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
}

private struct CloudDirectoryListingView: View {
    let account: CloudDriveAccount
    let relativePath: String
    let onPlayURL: ((String, URL, TimeInterval) -> Void)?

    @ObservedObject private var prefs = PersonalMediaPreferencesStore.shared

    @State private var entries: [RemoteFileEntry] = []
    @State private var displayedEntries: [RemoteFileEntry] = []
    @State private var searchText = ""
    @State private var debouncedSearch = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var photoPresentation: PhotoGalleryPresentation?
    @State private var activePlaybackItem: DirectPlaybackItem?
    @State private var openFileTask: Task<Void, Never>?

    var body: some View {
        List {
            if isLoading {
                ProgressView("正在加载 \(account.provider.displayName)…")
            } else if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).font(.footnote)
            } else if displayedEntries.isEmpty {
                ContentUnavailableView(debouncedSearch.isEmpty ? "空目录" : "无匹配文件", systemImage: "folder")
            } else {
                ForEach(displayedEntries, id: \.relativePath) { entry in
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
                            } label: {
                                Label("加入收藏", systemImage: "star")
                            }
                        }
                    } else {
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
                        }
                    }
                }
            }
        }
        .searchable(text: $searchText, prompt: "筛选当前目录")
        .navigationTitle(relativePath.isEmpty ? account.displayName : URL(fileURLWithPath: relativePath).lastPathComponent)
        .task {
            await loadDirectory()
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
            DirectMediaPlayerSheet(item: item)
        }
        #else
        .sheet(item: $activePlaybackItem) { item in
            DirectMediaPlayerSheet(item: item)
        }
        #endif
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

    private func openCloudFile(_ entry: RemoteFileEntry) async {
        guard let tokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else {
            errorMessage = "登录凭证已过期，请重新登录"
            return
        }
        let client = CloudDriveClientFactory.makeClient(for: account.provider)
        do {
            let desc = try await client.resolveDownload(
                relativePath: entry.relativePath,
                rootPath: account.rootPath,
                tokens: tokens
            )
            guard !Task.isCancelled else { return }
            var headers = desc.headers
            if account.provider == .baiduPan, headers["User-Agent"] == nil {
                headers["User-Agent"] = "pan.baidu.com"
            }
            let category = detectCategory(fileName: entry.name)
            let mediaID = "\(account.id)::\(entry.relativePath)"
            let title = URL(fileURLWithPath: entry.name).deletingPathExtension().lastPathComponent
            let resumePosition = PersonalMediaRecordsStore.shared.historyEntry(for: mediaID)?.positionSeconds ?? 0
            PersonalMediaRecordsStore.shared.upsertHistory(WatchHistoryEntry(
                id: mediaID,
                title: title,
                fileName: entry.name,
                sourceName: account.displayName,
                sourceKind: account.provider.rawValue,
                category: category,
                byteSize: desc.byteSize,
                positionSeconds: resumePosition,
                durationSeconds: PersonalMediaRecordsStore.shared.historyEntry(for: mediaID)?.durationSeconds ?? 0,
                mediaURLString: desc.url.absoluteString,
                httpHeaders: headers.isEmpty ? nil : headers
            ))
            if category == .image {
                photoPresentation = PhotoGalleryPresentation(urls: [desc.url], initialIndex: 0)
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
                    byteSize: desc.byteSize
                )
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct LocalDirectoryListingView: View {
    let source: LocalMediaSource
    let relativePath: String
    let onPlayURL: ((String, URL, TimeInterval) -> Void)?

    @ObservedObject private var prefs = PersonalMediaPreferencesStore.shared

    @State private var entries: [RemoteFileEntry] = []
    @State private var displayedEntries: [RemoteFileEntry] = []
    @State private var searchText = ""
    @State private var debouncedSearch = ""
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var photoPresentation: PhotoGalleryPresentation?
    @State private var activePlaybackItem: DirectPlaybackItem?
    @State private var openFileTask: Task<Void, Never>?
    @State private var activePlaylist: [DirectPlaybackItem] = []
    @State private var pendingDeleteEntry: RemoteFileEntry?
    @State private var renamingEntry: RemoteFileEntry?
    @State private var renameText = ""

    var body: some View {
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
        .searchable(text: $searchText, prompt: "筛选当前目录")
        .navigationTitle(relativePath.isEmpty ? source.displayName : URL(fileURLWithPath: relativePath).lastPathComponent)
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
        PersonalMediaRecordsStore.shared.upsertHistory(WatchHistoryEntry(
            id: mediaID,
            title: title,
            fileName: entry.name,
            sourceName: source.displayName,
            sourceKind: "local",
            category: category,
            byteSize: entry.size ?? 0,
            positionSeconds: resumePosition,
            durationSeconds: PersonalMediaRecordsStore.shared.historyEntry(for: mediaID)?.durationSeconds ?? 0,
            mediaURLString: fileURL.absoluteString
        ))

        if category == .image {
            // Pass all sibling images in this folder so swiping & adjacent-2 prefetch work seamlessly.
            let imageEntries = displayedEntries.filter { $0.kind != .directory && detectCategory(fileName: $0.name) == .image }
            let urls = imageEntries.map { rootURL.appendingPathComponent($0.relativePath) }
            let initialIdx = imageEntries.firstIndex(where: { $0.relativePath == entry.relativePath }) ?? 0
            photoPresentation = PhotoGalleryPresentation(
                urls: urls.isEmpty ? [fileURL] : urls,
                initialIndex: initialIdx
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

private struct FnOSLibraryBrowserView: View {
    let account: FnOSServerAccount
    let onPlayURL: ((String, URL, TimeInterval) -> Void)?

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
                Text(errorMessage).foregroundStyle(.red).font(.footnote)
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
                                Color.secondary.opacity(0.2)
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
            PersonalMediaRecordsStore.shared.upsertHistory(WatchHistoryEntry(
                id: mediaID,
                title: item.title,
                fileName: item.title,
                sourceName: account.displayName,
                sourceKind: "fnos",
                category: .video,
                positionSeconds: startPosition,
                mediaURLString: streamURL.absoluteString
            ))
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
            errorMessage = error.localizedDescription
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
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let filtered = entries.filter { entry in
        guard showHidden || !entry.name.hasPrefix(".") else { return false }
        guard !trimmed.isEmpty else { return true }
        return entry.name.localizedCaseInsensitiveContains(trimmed)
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
        case .default, .nameAscending, .resolutionDescending:
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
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
