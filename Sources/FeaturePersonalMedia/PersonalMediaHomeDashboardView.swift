import SwiftUI
import CoreUI
import MediaTransportCore
import MediaTransportCloudDrive
import MediaTransportLocal
import ProviderFnOS

/// Video showcase item discovered across connected Cloud Drives, Local folders, or fnOS servers.
private struct HomeShowcaseVideoItem: Identifiable, Hashable, Sendable {
    enum SourceOrigin: Hashable, Sendable {
        case cloud(account: CloudDriveAccount, entry: RemoteFileEntry)
        case local(source: LocalMediaSource, entry: RemoteFileEntry)
        case fnOS(account: FnOSServerAccount, item: FnOSMediaItem)
    }

    let id: String
    let title: String
    let fileName: String
    let sourceLabel: String
    let badgeText: String
    let byteSize: Int64
    var posterURL: URL?
    let origin: SourceOrigin
}

/// Video-first Home showcase rendered when connected cloud/local/fnOS sources or watch history exist
/// without requiring Emby/Jellyfin/Plex — matching Plozz's poster/hero Home aesthetic.
public struct PersonalMediaHomeDashboardView: View {
    public let onAddServer: () -> Void
    public var onReceiveSetup: (() -> Void)?

    @Environment(\.themePalette) private var palette
    @ObservedObject private var recordsStore = PersonalMediaRecordsStore.shared
    @State private var cloudAccounts: [CloudDriveAccount] = []
    @State private var localSources: [LocalMediaSource] = []
    @State private var fnOSAccounts: [FnOSServerAccount] = []
    @State private var discoveredVideos: [HomeShowcaseVideoItem] = []
    @State private var isScanningVideos = false
    @State private var openingVideoID: String?
    @State private var playbackRequestID: UUID?
    @State private var activePlayTask: Task<Void, Never>?
    @State private var reloadRevision = 0
    @State private var statusError: String?
    @State private var showingPanSearch = false
    @State private var activePlaybackItem: DirectPlaybackItem?

    private static let videoExtensions: Set<String> = [
        "mp4", "mkv", "mov", "m4v", "avi", "flv", "ts", "m2ts", "webm", "wmv", "rmvb", "mpg", "mpeg", "3gp"
    ]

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

    private var continueWatchingVideos: [WatchHistoryEntry] {
        recordsStore.history.filter { $0.category == .video || $0.category == .all }
    }

    private var featuredHistoryEntry: WatchHistoryEntry? {
        continueWatchingVideos.first { !$0.isCompleted } ?? continueWatchingVideos.first
    }

    private var featuredShowcaseItem: HomeShowcaseVideoItem? {
        discoveredVideos.first
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                heroShowcaseSection

                if let statusError {
                    Text(statusError)
                        .font(.footnote)
                        .foregroundStyle(palette.errorText)
                        .padding(.horizontal, 16)
                }

                if !continueWatchingVideos.isEmpty {
                    continueWatchingSection
                }

                discoveredVideosSection

                connectedSourcesSection
            }
            .padding(.bottom, 32)
        }
        .refreshable {
            await reload()
        }
        .sheet(isPresented: $showingPanSearch) {
            NavigationStack {
                PanResourceSearchView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("完成") { showingPanSearch = false }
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
        .task(id: reloadRevision) {
            await reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: .plozzCloudAccountsDidChange).receive(on: DispatchQueue.main)) { _ in
            reloadRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: .plozzPersonalMediaLibraryRefreshRequested).receive(on: DispatchQueue.main)) { _ in
            reloadRevision += 1
        }
        .onDisappear {
            activePlayTask?.cancel()
        }
    }

    // MARK: - Hero Stage

    @ViewBuilder
    private var heroShowcaseSection: some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            palette.raised.fill,
                            palette.isLight ? palette.backgroundSecondary : palette.backgroundBase
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(palette.raised.border ?? palette.cardBorder, lineWidth: 1)
                )
                .overlay(alignment: .topTrailing) {
                    if let posterURL = featuredShowcaseItem?.posterURL {
                        AsyncImage(url: posterURL) { phase in
                            if case .success(let image) = phase {
                                image
                                    .resizable()
                                    .scaledToFill()
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                        .overlay(
                            LinearGradient(
                                colors: [.clear, Color.black.opacity(0.75)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    } else {
                        Image(systemName: "film.stack")
                            .font(.system(size: 96, weight: .thin))
                            .foregroundStyle(.white.opacity(0.08))
                            .padding(24)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .frame(height: 240)

            VStack(alignment: .leading, spacing: 10) {
                if let entry = featuredHistoryEntry {
                    Text("继续观看 · \(entry.sourceName)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                    Text(entry.title)
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    Text(entry.remainingLabel)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.72))
                    heroButtons(
                        playTitle: "继续播放",
                        onPlay: { startPlaybackTask { await playHistoryEntry(entry) } }
                    )
                } else if let video = featuredShowcaseItem {
                    Text("精选影片 · \(video.sourceLabel)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                    Text(video.title)
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if video.byteSize > 0 {
                        Text(ByteCountFormatter.string(fromByteCount: video.byteSize, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    heroButtons(
                        playTitle: "立即播放",
                        onPlay: { startPlaybackTask { await playShowcaseItem(video) } }
                    )
                } else {
                    Text("个人媒体库已就绪")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                    Text("从网盘或本地选片播放")
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                    Text("已连接 \(cloudAccounts.count + localSources.count + fnOSAccounts.count) 个媒体源，也可前往全网搜盘直看。")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(2)
                    HStack(spacing: 10) {
                        Button {
                            showingPanSearch = true
                        } label: {
                            Label("全网搜盘", systemImage: "sparkle.magnifyingglass")
                                .font(.subheadline.weight(.semibold))
                        }
                        .plozzActionButton()

                        Button(action: onAddServer) {
                            Label("添加来源", systemImage: "plus")
                                .font(.subheadline.weight(.semibold))
                        }
                        .plozzActionButton(role: .secondary)
                    }
                }
            }
            .padding(20)
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
    }

    private func heroButtons(playTitle: String, onPlay: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Button(action: onPlay) {
                Label(playTitle, systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
            }
            .plozzActionButton()

            Button {
                showingPanSearch = true
            } label: {
                Label("全网搜盘", systemImage: "sparkle.magnifyingglass")
                    .font(.subheadline.weight(.semibold))
            }
            .plozzActionButton(role: .secondary)
        }
    }

    // MARK: - Continue Watching

    private var continueWatchingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("最近观看")
                .font(.title3.bold())
                .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(continueWatchingVideos.prefix(12)) { entry in
                        Button {
                            startPlaybackTask { await playHistoryEntry(entry) }
                        } label: {
                            continueWatchingCard(entry)
                        }
                        .buttonStyle(.plain)
                        .disabled(openingVideoID == entry.id)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func continueWatchingCard(_ entry: WatchHistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [palette.fill, palette.backgroundSecondary.opacity(palette.isLight ? 0.85 : 0.95)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 210, height: 118)
                    .overlay {
                        if openingVideoID == entry.id {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 32))
                                .foregroundStyle(.white.opacity(0.88))
                        }
                    }

                VStack(alignment: .leading, spacing: 4) {
                    if !entry.isCompleted {
                        Text(entry.remainingLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.55), in: Capsule())
                    }
                    if entry.progressRatio > 0 {
                        ProgressView(value: entry.progressRatio)
                            .tint(.white)
                    }
                }
                .padding(8)
            }

            Text(entry.title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(width: 210, alignment: .leading)

            Text(entry.sourceName)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 210, alignment: .leading)
        }
    }

    // MARK: - Discovered Videos Poster Rail

    @ViewBuilder
    private var discoveredVideosSection: some View {
        if isScanningVideos && discoveredVideos.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("最近添加与片库")
                    .font(.title3.bold())
                    .padding(.horizontal, 16)
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在扫描网盘与本地影片…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
            }
        } else if !discoveredVideos.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("最近添加与片库")
                    .font(.title3.bold())
                    .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(discoveredVideos) { item in
                            Button {
                                startPlaybackTask { await playShowcaseItem(item) }
                            } label: {
                                videoPosterCard(item)
                            }
                            .buttonStyle(.plain)
                            .disabled(openingVideoID == item.id)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    private func videoPosterCard(_ item: HomeShowcaseVideoItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(posterGradient(for: item.title))
                    .frame(width: 122, height: 176)
                    .overlay {
                        if let posterURL = item.posterURL {
                            AsyncImage(url: posterURL) { phase in
                                if case .success(let image) = phase {
                                    image
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    posterFallbackArtwork(item)
                                }
                            }
                            .frame(width: 122, height: 176)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else {
                            posterFallbackArtwork(item)
                        }
                    }
                    .overlay {
                        if openingVideoID == item.id {
                            Color.black.opacity(0.4)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                .overlay { ProgressView().tint(.white) }
                        }
                    }

                if !item.badgeText.isEmpty {
                    Text(item.badgeText)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.6), in: Capsule())
                        .padding(6)
                }
            }

            Text(item.title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .frame(width: 122, alignment: .leading)

            Text(item.sourceLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: 122, alignment: .leading)
        }
    }

    private func posterFallbackArtwork(_ item: HomeShowcaseVideoItem) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "play.rectangle.fill")
                .font(.title)
                .foregroundStyle(.white.opacity(0.85))
            Text(item.title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white.opacity(0.9))
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(.horizontal, 8)
        }
        .padding(8)
    }

    // MARK: - Connected Sources Strip

    private var connectedSourcesSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("我的媒体源")
                    .font(.title3.bold())
                Spacer()
                Button("添加来源", action: onAddServer)
                    .font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 16)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 10) {
                    ForEach(cloudAccounts) { account in
                        NavigationLink {
                            CloudDirectoryListingView(account: account, relativePath: "", onPlayURL: nil)
                        } label: {
                            sourceChip(
                                title: account.displayName,
                                subtitle: account.userName ?? account.provider.displayName,
                                systemImage: account.provider.systemImage,
                                tint: PersonalMediaButtonTheme.primaryBlue
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(fnOSAccounts) { account in
                        NavigationLink {
                            FnOSLibraryBrowserView(account: account, onPlayURL: nil)
                        } label: {
                            sourceChip(
                                title: account.displayName,
                                subtitle: "飞牛 fnOS",
                                systemImage: "server.rack",
                                tint: .teal
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    ForEach(localSources) { source in
                        NavigationLink {
                            LocalDirectoryListingView(source: source, relativePath: "", onPlayURL: nil)
                        } label: {
                            sourceChip(
                                title: source.displayName,
                                subtitle: "本机文件",
                                systemImage: "folder.fill",
                                tint: .blue
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    private func sourceChip(title: String, subtitle: String, systemImage: String, tint: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(palette.raised.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.raised.border ?? palette.cardBorder, lineWidth: 0.5)
        )
    }

    // MARK: - Loading & Playback Actions

    private func reload() async {
        async let clouds = CloudDriveAccountStore.shared.accounts()
        async let locals = LocalMediaSourceStore.shared.sources()
        async let fnos = FnOSAccountStore.shared.accounts()
        let (c, l, f) = await (clouds, locals, fnos)
        cloudAccounts = c
        localSources = l
        fnOSAccounts = f
        await scanShowcaseVideos(clouds: c, locals: l, fnOS: f)
    }

    private func scanShowcaseVideos(
        clouds: [CloudDriveAccount],
        locals: [LocalMediaSource],
        fnOS: [FnOSServerAccount]
    ) async {
        isScanningVideos = true
        defer { isScanningVideos = false }

        var collected: [HomeShowcaseVideoItem] = []

        // 1. fnOS items (already include poster artwork + normalized titles).
        for account in fnOS.prefix(2) {
            guard !Task.isCancelled else { return }
            if let token = await FnOSAccountStore.shared.token(for: account.id),
               let items = try? await FnOSClient().fetchLibraryItems(baseURL: account.baseURL, token: token) {
                for item in items.prefix(8) {
                    collected.append(HomeShowcaseVideoItem(
                        id: "fnos::\(account.id)::\(item.id)",
                        title: item.title,
                        fileName: "\(item.title).mp4",
                        sourceLabel: account.displayName,
                        badgeText: item.mediaType.uppercased(),
                        byteSize: 0,
                        posterURL: item.posterURL,
                        origin: .fnOS(account: account, item: item)
                    ))
                }
            }
        }

        // 2. Local folders.
        for source in locals.prefix(2) {
            guard !Task.isCancelled else { return }
            let fs = LocalFolderMediaFileSystem(rootURL: source.resolveURL(), includeHiddenFiles: false)
            if let entries = try? await fs.list(relativePath: "") {
                appendVideoEntries(
                    entries,
                    sourceLabel: source.displayName,
                    limit: 6,
                    to: &collected,
                    makeItem: { entry in
                        HomeShowcaseVideoItem(
                            id: "local::\(source.resolveURL().appendingPathComponent(entry.relativePath).path)",
                            title: cleanTitle(from: entry.name),
                            fileName: entry.name,
                            sourceLabel: source.displayName,
                            badgeText: badgeLabel(for: entry.name),
                            byteSize: entry.size ?? 0,
                            posterURL: nil,
                            origin: .local(source: source, entry: entry)
                        )
                    }
                )
            }
        }

        // 3. Connected Cloud Drives (scan root + top folders up to 12 videos total).
        for account in clouds.prefix(3) {
            guard !Task.isCancelled, collected.count < 18 else { break }
            let fs = CloudDriveMediaFileSystem(account: account, client: CloudDriveClientFactory.makeClient(for: account.provider))
            guard let rootEntries = try? await fs.list(relativePath: "") else { continue }
            appendVideoEntries(
                rootEntries,
                sourceLabel: account.displayName,
                limit: 8,
                to: &collected,
                makeItem: { entry in makeCloudShowcaseItem(account: account, entry: entry) }
            )
            for dir in rootEntries where dir.kind == .directory {
                guard !Task.isCancelled, collected.count < 18 else { break }
                if let subEntries = try? await fs.list(relativePath: dir.relativePath) {
                    appendVideoEntries(
                        subEntries,
                        sourceLabel: account.displayName,
                        limit: 4,
                        to: &collected,
                        makeItem: { entry in makeCloudShowcaseItem(account: account, entry: entry) }
                    )
                }
            }
        }

        if !Task.isCancelled {
            discoveredVideos = collected
            await enrichPostersIfConfigured(for: collected)
        }
    }

    private func enrichPostersIfConfigured(for snapshot: [HomeShowcaseVideoItem]) async {
        var updated = snapshot
        var anyChanged = false
        for idx in updated.indices where updated[idx].posterURL == nil {
            guard !Task.isCancelled else { return }
            let parsed = MediaFilenameParser.parse(updated[idx].fileName)
            if let resolved = await MediaPosterMetadataResolver.shared.resolvePosterURL(for: parsed) {
                updated[idx].posterURL = resolved
                anyChanged = true
            }
        }
        if anyChanged, !Task.isCancelled, discoveredVideos.map(\.id) == snapshot.map(\.id) {
            discoveredVideos = updated
        }
    }

    private func appendVideoEntries(
        _ entries: [RemoteFileEntry],
        sourceLabel _: String,
        limit: Int,
        to target: inout [HomeShowcaseVideoItem],
        makeItem: (RemoteFileEntry) -> HomeShowcaseVideoItem
    ) {
        var added = 0
        for entry in entries where entry.kind == .file && isVideoFile(entry.name) {
            let candidate = makeItem(entry)
            if !target.contains(where: { $0.id == candidate.id }) {
                target.append(candidate)
                added += 1
                if added >= limit { break }
            }
        }
    }

    private func makeCloudShowcaseItem(account: CloudDriveAccount, entry: RemoteFileEntry) -> HomeShowcaseVideoItem {
        HomeShowcaseVideoItem(
            id: "\(account.id)::\(entry.relativePath)",
            title: cleanTitle(from: entry.name),
            fileName: entry.name,
            sourceLabel: account.displayName,
            badgeText: badgeLabel(for: entry.name),
            byteSize: entry.size ?? 0,
            posterURL: nil,
            origin: .cloud(account: account, entry: entry)
        )
    }

    private func startPlaybackTask(_ operation: @escaping @MainActor () async -> Void) {
        activePlayTask?.cancel()
        activePlayTask = Task { @MainActor in
            await operation()
        }
    }

    private func playHistoryEntry(_ entry: WatchHistoryEntry) async {
        let requestID = UUID()
        playbackRequestID = requestID
        statusError = nil
        openingVideoID = entry.id
        defer {
            if playbackRequestID == requestID {
                openingVideoID = nil
                playbackRequestID = nil
            }
        }

        // Re-resolve fresh download URL when entry originates from a connected cloud account
        // so expired signed CDN links play reliably.
        if let sepRange = entry.id.range(of: "::"),
           !entry.id.hasPrefix("local::"),
           !entry.id.hasPrefix("fnos::") {
            let accountID = String(entry.id[..<sepRange.lowerBound])
            let relativePath = String(entry.id[sepRange.upperBound...])
            if let account = await CloudDriveAccountStore.shared.account(id: accountID),
               let initialTokens = await CloudDriveAccountStore.shared.tokens(for: accountID) {
                let fs = CloudDriveMediaFileSystem(
                    account: account,
                    client: CloudDriveClientFactory.makeClient(for: account.provider)
                )
                do {
                    let desc = try await fs.resolveDownload(relativePath: relativePath)
                    let latestTokens = (await CloudDriveAccountStore.shared.tokens(for: account.id)) ?? initialTokens
                    guard playbackRequestID == requestID, !Task.isCancelled else { return }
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
                    activePlaybackItem = DirectPlaybackItem(
                        id: entry.id,
                        title: entry.title,
                        fileName: entry.fileName,
                        url: desc.url,
                        startPosition: entry.isCompleted ? 0 : entry.positionSeconds,
                        httpHeaders: headers,
                        sourceName: entry.sourceName,
                        sourceKind: entry.sourceKind,
                        byteSize: desc.byteSize > 0 ? desc.byteSize : entry.byteSize,
                        cloudProvider: account.provider.rawValue,
                        cloudAccountID: account.id,
                        cloudFileID: nil
                    )
                    return
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled { return }
                }
            }
        }

        guard playbackRequestID == requestID, !Task.isCancelled else { return }
        guard let rawURL = entry.mediaURLString, let url = URL(string: rawURL) else {
            statusError = "无法播放：媒体地址已失效"
            return
        }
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
    }

    private func playShowcaseItem(_ item: HomeShowcaseVideoItem) async {
        let requestID = UUID()
        playbackRequestID = requestID
        statusError = nil
        openingVideoID = item.id
        defer {
            if playbackRequestID == requestID {
                openingVideoID = nil
                playbackRequestID = nil
            }
        }

        let resumePos = PersonalMediaRecordsStore.shared.historyEntry(for: item.id)?.positionSeconds ?? 0
        switch item.origin {
        case .cloud(let account, let entry):
            guard let initialTokens = await CloudDriveAccountStore.shared.tokens(for: account.id) else {
                guard playbackRequestID == requestID, !Task.isCancelled else { return }
                statusError = "登录凭证已失效，请重新登录 \(account.displayName)"
                return
            }
            let fs = CloudDriveMediaFileSystem(
                account: account,
                client: CloudDriveClientFactory.makeClient(for: account.provider)
            )
            do {
                let desc = try await fs.resolveDownload(relativePath: entry.relativePath)
                let latestTokens = (await CloudDriveAccountStore.shared.tokens(for: account.id)) ?? initialTokens
                guard playbackRequestID == requestID, !Task.isCancelled else { return }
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
                activePlaybackItem = DirectPlaybackItem(
                    id: item.id,
                    title: item.title,
                    fileName: entry.name,
                    url: desc.url,
                    startPosition: resumePos,
                    httpHeaders: headers,
                    sourceName: account.displayName,
                    sourceKind: account.provider.rawValue,
                    byteSize: desc.byteSize,
                    cloudProvider: account.provider.rawValue,
                    cloudAccountID: account.id,
                    cloudFileID: entry.stableFileID
                )
            } catch is CancellationError {
                return
            } catch {
                guard playbackRequestID == requestID, !Task.isCancelled else { return }
                statusError = "无法播放 \(item.title)：\(error.localizedDescription)"
            }

        case .local(let source, let entry):
            guard playbackRequestID == requestID, !Task.isCancelled else { return }
            let fileURL = source.resolveURL().appendingPathComponent(entry.relativePath)
            activePlaybackItem = DirectPlaybackItem(
                id: item.id,
                title: item.title,
                fileName: entry.name,
                url: fileURL,
                startPosition: resumePos,
                httpHeaders: [:],
                sourceName: source.displayName,
                sourceKind: "local",
                byteSize: entry.size ?? 0
            )

        case .fnOS(let account, let mediaItem):
            guard let token = await FnOSAccountStore.shared.token(for: account.id) else {
                guard playbackRequestID == requestID, !Task.isCancelled else { return }
                statusError = "飞牛登录已失效，请重新登录"
                return
            }
            do {
                let playback = try await FnOSClient().resolvePlaybackInfo(
                    baseURL: account.baseURL,
                    token: token,
                    itemGUID: mediaItem.id
                )
                guard playbackRequestID == requestID, !Task.isCancelled else { return }
                activePlaybackItem = DirectPlaybackItem(
                    id: item.id,
                    title: mediaItem.title,
                    fileName: item.fileName,
                    url: playback.streamURL,
                    startPosition: resumePos > 0 ? resumePos : (playback.resumeSeconds ?? mediaItem.resumeSeconds ?? 0),
                    httpHeaders: playback.authHeaders,
                    sourceName: account.displayName,
                    sourceKind: "fnos",
                    byteSize: 0
                )
            } catch is CancellationError {
                return
            } catch FnOSError.authenticationFailed {
                guard playbackRequestID == requestID, !Task.isCancelled else { return }
                statusError = "飞牛登录凭证已过期，请在「资源库」重新连接 \(account.displayName)"
            } catch {
                guard playbackRequestID == requestID, !Task.isCancelled else { return }
                statusError = "无法播放 \(mediaItem.title)：\(error.localizedDescription)"
            }
        }
    }

    private func isVideoFile(_ name: String) -> Bool {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        return Self.videoExtensions.contains(ext)
    }

    private func cleanTitle(from fileName: String) -> String {
        let parsed = MediaFilenameParser.parse(fileName)
        if let ep = parsed.episodeLabel {
            return "\(parsed.title) · \(ep)"
        }
        return parsed.title
    }

    private func badgeLabel(for fileName: String) -> String {
        let parsed = MediaFilenameParser.parse(fileName)
        if !parsed.compactBadge.isEmpty {
            return parsed.compactBadge
        }
        return URL(fileURLWithPath: fileName).pathExtension.uppercased()
    }

    private func posterGradient(for title: String) -> LinearGradient {
        let palettes: [(Color, Color)] = [
            (Color(red: 0.16, green: 0.25, blue: 0.44), Color(red: 0.08, green: 0.11, blue: 0.20)),
            (Color(red: 0.26, green: 0.18, blue: 0.36), Color(red: 0.11, green: 0.08, blue: 0.18)),
            (Color(red: 0.14, green: 0.30, blue: 0.32), Color(red: 0.06, green: 0.14, blue: 0.16)),
            (Color(red: 0.32, green: 0.18, blue: 0.22), Color(red: 0.14, green: 0.08, blue: 0.10))
        ]
        let idx = abs(title.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }) % palettes.count
        let pair = palettes[idx]
        return LinearGradient(colors: [pair.0, pair.1], startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}
