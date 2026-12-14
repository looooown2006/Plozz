import SwiftUI
import MediaTransportCore
import MediaTransportCloudDrive
import MediaTransportLocal
import ProviderFnOS

/// Personal-media landing dashboard rendered on Home when connected cloud/local/fnOS sources or watch history exist
/// even when no Emby/Jellyfin/Plex server is configured.
public struct PersonalMediaHomeDashboardView: View {
    public let onAddServer: () -> Void
    public var onReceiveSetup: (() -> Void)?

    @ObservedObject private var recordsStore = PersonalMediaRecordsStore.shared
    @State private var cloudAccounts: [CloudDriveAccount] = []
    @State private var localSources: [LocalMediaSource] = []
    @State private var fnOSAccounts: [FnOSServerAccount] = []
    @State private var showingAddStorage = false
    @State private var pendingAddServer = false
    @State private var showingLiveDebug = false
    @State private var activePlaybackItem: DirectPlaybackItem?

    public init(onAddServer: @escaping () -> Void, onReceiveSetup: (() -> Void)? = nil) {
        self.onAddServer = onAddServer
        self.onReceiveSetup = onReceiveSetup
    }

    /// Returns whether any personal-media source or watch history exists to display on Home.
    public static func hasAnyContent() async -> Bool {
        async let clouds = CloudDriveAccountStore.shared.accounts()
        async let locals = LocalMediaSourceStore.shared.sources()
        async let fnos = FnOSAccountStore.shared.accounts()
        let (c, l, f) = await (clouds, locals, fnos)
        if !c.isEmpty || !f.isEmpty {
            return true
        }
        let hasUserLocalFolder = l.contains { $0.id != "local-inbox" }
        if hasUserLocalFolder {
            return true
        }
        let hasInboxFiles = await Task.detached(priority: .utility) {
            let inbox = LocalMediaSourceStore.defaultInboxDirectory
            let items = (try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []
            return items.contains { !$0.hasPrefix(".") }
        }.value
        if hasInboxFiles {
            return true
        }
        return await MainActor.run { !PersonalMediaRecordsStore.shared.history.isEmpty }
    }

    public var body: some View {
        List {
            quickToolsSection
            if !cloudAccounts.isEmpty || !localSources.isEmpty || !fnOSAccounts.isEmpty {
                connectedSourcesSection
            }
            if !recordsStore.history.isEmpty {
                recentWatchSection
            }
            mediaServerOnboardingSection
        }
        .refreshable {
            await reload()
        }
        .sheet(isPresented: $showingAddStorage, onDismiss: {
            if pendingAddServer {
                pendingAddServer = false
                onAddServer()
            }
            Task { await reload() }
        }) {
            NavigationStack {
                AddNetworkStorageView(
                    onSelectNativeShare: {
                        pendingAddServer = true
                        showingAddStorage = false
                    },
                    onSelectNativeServer: {
                        pendingAddServer = true
                        showingAddStorage = false
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { showingAddStorage = false }
                    }
                }
            }
        }
        .sheet(isPresented: $showingLiveDebug) {
            PlozzLiveDebugSheet()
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
        .task {
            await reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .plozzCloudAccountsDidChange)) { _ in
            Task { await reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .plozzPersonalMediaLibraryRefreshRequested)) { _ in
            Task { await reload() }
        }
    }

    private var quickToolsSection: some View {
        Section("快捷功能") {
            NavigationLink {
                PanResourceSearchView()
            } label: {
                Label("全网搜盘（一键转存直看）", systemImage: "sparkle.magnifyingglass")
            }

            NavigationLink {
                OfflineDownloadsCenterView()
            } label: {
                Label("离线下载中心", systemImage: "arrow.down.circle")
            }

            Button {
                showingAddStorage = true
            } label: {
                Label("添加网盘 / 本地 / 网络存储", systemImage: "plus.circle")
            }

            Button {
                showingLiveDebug = true
            } label: {
                Label("实时远程调试（局域网传日志）", systemImage: "ladybug.fill")
            }
        }
    }

    private var connectedSourcesSection: some View {
        Section("我的网盘与存储") {
            ForEach(cloudAccounts) { account in
                NavigationLink {
                    CloudDirectoryListingView(account: account, relativePath: "", onPlayURL: nil)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: account.provider.systemImage)
                            .foregroundStyle(PersonalMediaButtonTheme.primaryBlue)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.displayName)
                                .font(.body.weight(.medium))
                            Text(account.userName ?? account.provider.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            ForEach(localSources) { source in
                NavigationLink {
                    LocalDirectoryListingView(source: source, relativePath: "", onPlayURL: nil)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.blue)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.displayName)
                                .font(.body.weight(.medium))
                            Text("本机文件")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            ForEach(fnOSAccounts) { account in
                NavigationLink {
                    FnOSLibraryBrowserView(account: account, onPlayURL: nil)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "server.rack")
                            .foregroundStyle(.teal)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.displayName)
                                .font(.body.weight(.medium))
                            Text("飞牛 fnOS · \(account.username)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var recentWatchSection: some View {
        Section("最近观看") {
            ForEach(recordsStore.history.prefix(6)) { entry in
                Button {
                    guard let rawURL = entry.mediaURLString,
                          let url = URL(string: rawURL) else { return }
                    activePlaybackItem = DirectPlaybackItem(
                        id: entry.id,
                        title: entry.title,
                        fileName: entry.fileName,
                        url: url,
                        startPosition: entry.isCompleted ? 0 : entry.positionSeconds,
                        httpHeaders: entry.httpHeaders ?? [:],
                        sourceName: entry.sourceName,
                        sourceKind: entry.sourceKind,
                        byteSize: entry.byteSize
                    )
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.title)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text("\(entry.sourceName) · \(entry.remainingLabel)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "play.circle.fill")
                            .foregroundStyle(PersonalMediaButtonTheme.primaryBlue)
                    }
                }
                .disabled(entry.mediaURLString == nil)
            }
        }
    }

    private var mediaServerOnboardingSection: some View {
        Section {
            Button(action: onAddServer) {
                Label("连接 Emby / Jellyfin / Plex 媒体库", systemImage: "film.stack")
            }
            if let onReceiveSetup {
                Button(action: onReceiveSetup) {
                    Label("从其他设备迁移设置", systemImage: "qrcode")
                }
            }
        }
    }

    private func reload() async {
        async let clouds = CloudDriveAccountStore.shared.accounts()
        async let locals = LocalMediaSourceStore.shared.sources()
        async let fnos = FnOSAccountStore.shared.accounts()
        let (c, l, f) = await (clouds, locals, fnos)
        cloudAccounts = c
        localSources = l
        fnOSAccounts = f
    }
}
