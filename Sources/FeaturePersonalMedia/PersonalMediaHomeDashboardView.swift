import SwiftUI
import CoreUI
import MediaTransportCore
import MediaTransportCloudDrive
import MediaTransportLocal
import ProviderFnOS

/// Categorized Home section matching the reference poster-wall layout.
private enum HomeMediaCategory: String, CaseIterable, Identifiable, Sendable {
    case movie = "电影"
    case series = "电视剧"
    case anime = "动漫"
    case documentary = "纪录片"

    var id: String { rawValue }
}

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
    let relativePath: String
    let sourceLabel: String
    let badgeText: String
    let metaLine: String
    let overview: String?
    let category: HomeMediaCategory
    let byteSize: Int64
    var posterURL: URL?
    var backdropURL: URL?
    var releaseDate: String?
    var richOverview: String?
    let origin: SourceOrigin

    var effectiveHeroURL: URL? { backdropURL ?? posterURL }
    var effectiveOverview: String {
        if let richOverview, !richOverview.isEmpty { return richOverview }
        if let overview, !overview.isEmpty { return overview }
        let sizeText = byteSize > 0 ? ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file) : ""
        if !sizeText.isEmpty {
            return "\(sourceLabel) · \(sizeText) · 点击立即播放"
        }
        return "来自 \(sourceLabel) · 点击立即播放"
    }

    var effectiveMetaLine: String {
        var parts: [String] = [category.rawValue]
        if let releaseDate, !releaseDate.isEmpty {
            parts.append(releaseDate)
        } else if !badgeText.isEmpty {
            parts.append(badgeText)
        }
        if parts.count < 3 && !sourceLabel.isEmpty {
            parts.append(sourceLabel)
        }
        return parts.joined(separator: " · ")
    }
}

/// Full-bleed Hero + Continue Watching + Categorized Poster Wall Home dashboard
/// aligned with the user's reference style and Plozz's Light / Dark / OLED palettes.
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
    @State private var heroIndex = 0
    @State private var showingPanSearch = false
    @State private var showingLibrarySwitcher = false
    @State private var showingRecordsCenter = false
    @State private var activeCategorySheet: HomeMediaCategory?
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

    private var heroItems: [HomeShowcaseVideoItem] {
        let withArtwork = discoveredVideos.filter { $0.effectiveHeroURL != nil }
        let ordered = withArtwork.isEmpty ? discoveredVideos : (withArtwork + discoveredVideos.filter { $0.effectiveHeroURL == nil })
        return Array(ordered.prefix(6))
    }

    private var categorizedSections: [(category: HomeMediaCategory, items: [HomeShowcaseVideoItem])] {
        HomeMediaCategory.allCases.compactMap { category in
            let matches = discoveredVideos.filter { $0.category == category }
            return matches.isEmpty ? nil : (category, matches)
        }
    }

    private var posterLookupByID: [String: URL] {
        var map: [String: URL] = [:]
        for item in discoveredVideos {
            if let url = item.backdropURL ?? item.posterURL {
                map[item.id] = url
            }
        }
        return map
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            palette.backgroundBase.ignoresSafeArea()

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 26) {
                    heroStageSection

                    if let statusError {
                        Text(statusError)
                            .font(.footnote)
                            .foregroundStyle(palette.errorText)
                            .padding(.horizontal, 16)
                    }

                    if !continueWatchingVideos.isEmpty {
                        continueWatchingSection
                    }

                    categorizedPostersContent
                }
                .padding(.bottom, 110)
            }
            .ignoresSafeArea(edges: .top)
            .refreshable {
                await reload()
            }

            floatingLibraryButton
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
        .sheet(isPresented: $showingLibrarySwitcher) {
            HomeLibrarySwitcherSheet(
                cloudAccounts: cloudAccounts,
                fnOSAccounts: fnOSAccounts,
                localSources: localSources,
                onOpenPanSearch: {
                    showingLibrarySwitcher = false
                    showingPanSearch = true
                },
                onAddServer: {
                    showingLibrarySwitcher = false
                    onAddServer()
                }
            )
        }
        .sheet(isPresented: $showingRecordsCenter) {
            NavigationStack {
                RecordsCenterView()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("关闭") { showingRecordsCenter = false }
                        }
                    }
            }
        }
        .sheet(item: $activeCategorySheet) { category in
            HomeCategoryGridSheet(
                category: category,
                items: discoveredVideos.filter { $0.category == category },
                openingVideoID: openingVideoID,
                onPlay: { item in
                    activeCategorySheet = nil
                    startPlaybackTask { await playShowcaseItem(item) }
                }
            )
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

    // MARK: - Top Floating Glass Pill

    private var floatingLibraryButton: some View {
        Button {
            showingLibrarySwitcher = true
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "play.rectangle.on.rectangle")
                    .font(.subheadline.weight(.semibold))
                Text("媒体库")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .background(Color.black.opacity(0.28), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.white.opacity(0.32), lineWidth: 0.7)
            )
        }
        .buttonStyle(.plain)
        .padding(.leading, 16)
        .padding(.top, 8)
        .accessibilityLabel("打开媒体库切换")
    }

    // MARK: - Full-Bleed Hero Carousel

    @ViewBuilder
    private var heroStageSection: some View {
        let items = heroItems
        if items.isEmpty {
            HomeEmptyHeroStage(
                sourceCount: cloudAccounts.count + localSources.count + fnOSAccounts.count,
                isScanning: isScanningVideos,
                onPanSearch: { showingPanSearch = true },
                onAddServer: onAddServer
            )
        } else {
            ZStack(alignment: .bottom) {
                TabView(selection: $heroIndex) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        HomeHeroSlideView(
                            item: item,
                            isOpening: openingVideoID == item.id,
                            onTap: { startPlaybackTask { await playShowcaseItem(item) } }
                        )
                        .tag(index)
                    }
                }
                #if os(iOS) || os(tvOS)
                .tabViewStyle(.page(indexDisplayMode: .never))
                #endif
                .frame(height: 500)

                if items.count > 1 {
                    HomeHeroPageIndicator(count: items.count, currentIndex: min(heroIndex, items.count - 1))
                        .padding(.bottom, 14)
                }
            }
            .frame(height: 500)
        }
    }

    // MARK: - Continue Watching (16:9 Wide Cards)

    private var continueWatchingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                showingRecordsCenter = true
            } label: {
                HStack(spacing: 4) {
                    Text("最近观看")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(palette.primaryText)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                }
                .padding(.horizontal, 16)
            }
            .buttonStyle(.plain)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(continueWatchingVideos.prefix(12)) { entry in
                        HomeContinueWatchingCardView(
                            entry: entry,
                            thumbnailURL: entry.thumbnailURLString.flatMap(URL.init(string:)) ?? posterLookupByID[entry.id],
                            isOpening: openingVideoID == entry.id,
                            onTap: { startPlaybackTask { await playHistoryEntry(entry) } }
                        )
                        .disabled(openingVideoID == entry.id)
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: - Categorized Poster Wall (电影 / 电视剧 / 动漫 / 纪录片)

    @ViewBuilder
    private var categorizedPostersContent: some View {
        if isScanningVideos && discoveredVideos.isEmpty {
            HStack(spacing: 10) {
                ProgressView()
                Text("正在扫描网盘与本地影片…")
                    .font(.subheadline)
                    .foregroundStyle(palette.secondaryText)
            }
            .padding(.horizontal, 16)
        } else if !categorizedSections.isEmpty {
            VStack(alignment: .leading, spacing: 26) {
                ForEach(categorizedSections, id: \.category.id) { section in
                    HomePosterCategoryRailView(
                        category: section.category,
                        items: section.items,
                        openingVideoID: openingVideoID,
                        onOpenAll: { activeCategorySheet = section.category },
                        onPlay: { item in startPlaybackTask { await playShowcaseItem(item) } }
                    )
                }
            }
        }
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
                for item in items.prefix(16) {
                    let cat = Self.inferCategory(title: item.title, fileName: item.title, path: item.mediaType, mediaType: item.mediaType)
                    collected.append(HomeShowcaseVideoItem(
                        id: "fnos::\(account.id)::\(item.id)",
                        title: item.title,
                        fileName: "\(item.title).mp4",
                        relativePath: item.title,
                        sourceLabel: account.displayName,
                        badgeText: item.mediaType.uppercased(),
                        metaLine: "\(cat.rawValue) · \(account.displayName)",
                        overview: nil,
                        category: cat,
                        byteSize: 0,
                        posterURL: item.posterURL,
                        backdropURL: nil,
                        releaseDate: item.year.map(String.init),
                        richOverview: nil,
                        origin: .fnOS(account: account, item: item)
                    ))
                }
            }
        }

        // 2. Local folders.
        for source in locals.prefix(3) {
            guard !Task.isCancelled else { return }
            let fs = LocalFolderMediaFileSystem(rootURL: source.resolveURL(), includeHiddenFiles: false)
            if let entries = try? await fs.list(relativePath: "") {
                appendVideoEntries(
                    entries,
                    limit: 12,
                    to: &collected,
                    makeItem: { entry in
                        let displayTitle = cleanTitle(from: entry.name, relativePath: entry.relativePath)
                        let cat = Self.inferCategory(title: displayTitle, fileName: entry.name, path: entry.relativePath, mediaType: nil)
                        return HomeShowcaseVideoItem(
                            id: "local::\(source.resolveURL().appendingPathComponent(entry.relativePath).path)",
                            title: displayTitle,
                            fileName: entry.name,
                            relativePath: entry.relativePath,
                            sourceLabel: source.displayName,
                            badgeText: badgeLabel(for: entry.name),
                            metaLine: "\(cat.rawValue) · \(source.displayName)",
                            overview: nil,
                            category: cat,
                            byteSize: entry.size ?? 0,
                            posterURL: nil,
                            backdropURL: nil,
                            releaseDate: nil,
                            richOverview: nil,
                            origin: .local(source: source, entry: entry)
                        )
                    }
                )
            }
        }

        // 3. Connected Cloud Drives (scan root + top folders up to 36 videos total).
        for account in clouds.prefix(4) {
            guard !Task.isCancelled, collected.count < 36 else { break }
            let fs = CloudDriveMediaFileSystem(account: account, client: CloudDriveClientFactory.makeClient(for: account.provider))
            guard let rootEntries = try? await fs.list(relativePath: "") else { continue }
            appendVideoEntries(
                rootEntries,
                limit: 12,
                to: &collected,
                makeItem: { entry in makeCloudShowcaseItem(account: account, entry: entry) }
            )
            for dir in rootEntries where dir.kind == .directory {
                guard !Task.isCancelled, collected.count < 36 else { break }
                if let subEntries = try? await fs.list(relativePath: dir.relativePath) {
                    appendVideoEntries(
                        subEntries,
                        limit: 8,
                        to: &collected,
                        makeItem: { entry in makeCloudShowcaseItem(account: account, entry: entry) }
                    )
                }
            }
        }

        if !Task.isCancelled {
            discoveredVideos = collected
            if heroIndex >= heroItems.count { heroIndex = 0 }
            await enrichPostersIfConfigured(for: collected)
        }
    }

    private func enrichPostersIfConfigured(for snapshot: [HomeShowcaseVideoItem]) async {
        var updated = snapshot
        var anyChanged = false
        for idx in updated.indices where updated[idx].posterURL == nil || updated[idx].backdropURL == nil {
            guard !Task.isCancelled else { return }
            let parsed = MediaFilenameParser.resolveDisplayTitle(fileName: updated[idx].fileName, relativePath: updated[idx].relativePath)
            if let rich = await MediaPosterMetadataResolver.shared.resolveRichMetadata(for: parsed) {
                if updated[idx].posterURL == nil { updated[idx].posterURL = rich.posterURL }
                if updated[idx].backdropURL == nil { updated[idx].backdropURL = rich.backdropURL }
                if updated[idx].richOverview == nil { updated[idx].richOverview = rich.overview }
                if updated[idx].releaseDate == nil { updated[idx].releaseDate = rich.releaseDate }
                anyChanged = true
            }
        }
        if anyChanged, !Task.isCancelled, discoveredVideos.map(\.id) == snapshot.map(\.id) {
            discoveredVideos = updated
        }
    }

    private func appendVideoEntries(
        _ entries: [RemoteFileEntry],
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
        let title = cleanTitle(from: entry.name, relativePath: entry.relativePath)
        let cat = Self.inferCategory(title: title, fileName: entry.name, path: entry.relativePath, mediaType: nil)
        return HomeShowcaseVideoItem(
            id: "\(account.id)::\(entry.relativePath)",
            title: title,
            fileName: entry.name,
            relativePath: entry.relativePath,
            sourceLabel: account.displayName,
            badgeText: badgeLabel(for: entry.name),
            metaLine: "\(cat.rawValue) · \(account.displayName)",
            overview: nil,
            category: cat,
            byteSize: entry.size ?? 0,
            posterURL: nil,
            backdropURL: nil,
            releaseDate: nil,
            richOverview: nil,
            origin: .cloud(account: account, entry: entry)
        )
    }

    private static func inferCategory(title: String, fileName: String, path: String, mediaType: String?) -> HomeMediaCategory {
        let haystack = "\(title) \(fileName) \(path) \(mediaType ?? "")".lowercased()
        let docKeywords = ["纪录片", "记录片", "documentary", "bbc", "nhk", "national geographic", "国家地理"]
        if docKeywords.contains(where: { haystack.contains($0) }) {
            return .documentary
        }
        let animeKeywords = ["动漫", "动画", "番剧", "anime", "animation", "cartoon", "新番", "国漫", "日漫"]
        if animeKeywords.contains(where: { haystack.contains($0) }) {
            return .anime
        }
        let parsed = MediaFilenameParser.parse(fileName)
        let lowerType = (mediaType ?? "").lowercased()
        if parsed.season != nil || parsed.episode != nil || lowerType.contains("tv") || lowerType.contains("series") || lowerType.contains("episode") || haystack.contains("电视剧") || haystack.contains("剧集") {
            return .series
        }
        return .movie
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
                    let matchingFileID = discoveredVideos.first(where: { $0.id == entry.id }).flatMap { item -> String? in
                        if case .cloud(_, let remoteEntry) = item.origin { return remoteEntry.stableFileID }
                        return nil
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
                        cloudFileID: matchingFileID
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

    private func cleanTitle(from fileName: String, relativePath: String = "") -> String {
        let parsed = relativePath.isEmpty
            ? MediaFilenameParser.parse(fileName)
            : MediaFilenameParser.resolveDisplayTitle(fileName: fileName, relativePath: relativePath)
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
}

// MARK: - Modular Home Subviews (C2 Fast Type-Check + R2 ThemePalette)

private func homePosterGradient(for title: String) -> LinearGradient {
    let palettes: [(Color, Color)] = [
        (Color(red: 0.42, green: 0.36, blue: 0.24), Color(red: 0.20, green: 0.16, blue: 0.11)),
        (Color(red: 0.20, green: 0.28, blue: 0.44), Color(red: 0.09, green: 0.13, blue: 0.22)),
        (Color(red: 0.34, green: 0.22, blue: 0.38), Color(red: 0.14, green: 0.09, blue: 0.17)),
        (Color(red: 0.16, green: 0.34, blue: 0.34), Color(red: 0.07, green: 0.15, blue: 0.17)),
        (Color(red: 0.40, green: 0.22, blue: 0.26), Color(red: 0.16, green: 0.09, blue: 0.11))
    ]
    let idx = abs(title.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }) % palettes.count
    let pair = palettes[idx]
    return LinearGradient(colors: [pair.0, pair.1], startPoint: .topLeading, endPoint: .bottomTrailing)
}

private func homeHeroAccentColor(for title: String) -> Color {
    let colors: [Color] = [
        Color(red: 0.54, green: 0.46, blue: 0.32),
        Color(red: 0.22, green: 0.30, blue: 0.42),
        Color(red: 0.36, green: 0.25, blue: 0.34),
        Color(red: 0.18, green: 0.32, blue: 0.32)
    ]
    let idx = abs(title.unicodeScalars.reduce(0) { $0 &+ Int($1.value) }) % colors.count
    return colors[idx]
}

private struct HomeEmptyHeroStage: View {
    let sourceCount: Int
    let isScanning: Bool
    let onPanSearch: () -> Void
    let onAddServer: () -> Void
    @Environment(\.themePalette) private var palette

    var body: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(
                colors: [
                    Color(red: 0.24, green: 0.28, blue: 0.36),
                    Color(red: 0.14, green: 0.16, blue: 0.22),
                    palette.backgroundBase
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 440)

            VStack(spacing: 12) {
                if isScanning {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "film.stack")
                        .font(.system(size: 52, weight: .light))
                        .foregroundStyle(.white.opacity(0.85))
                }
                Text("个人影视库")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(.white)
                Text("已连接 \(sourceCount) 个媒体源")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.82))
                HStack(spacing: 12) {
                    Button(action: onPanSearch) {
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
                .padding(.top, 4)
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 52)
        }
    }
}

private struct HomeHeroSlideView: View {
    let item: HomeShowcaseVideoItem
    let isOpening: Bool
    let onTap: () -> Void
    @Environment(\.themePalette) private var palette

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .bottom) {
                Group {
                    if let artworkURL = item.effectiveHeroURL {
                        AsyncImage(url: artworkURL) { phase in
                            switch phase {
                            case .success(let image):
                                image
                                    .resizable()
                                    .scaledToFill()
                            default:
                                homePosterGradient(for: item.title)
                            }
                        }
                        .id(artworkURL)
                    } else {
                        homePosterGradient(for: item.title)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 500, maxHeight: 500)
                .clipped()

                // Seamless multi-stop bottom wash matching the reference hero transition.
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .clear, location: 0.44),
                        .init(color: homeHeroAccentColor(for: item.title).opacity(0.72), location: 0.72),
                        .init(color: homeHeroAccentColor(for: item.title).opacity(0.92), location: 0.88),
                        .init(color: palette.backgroundBase, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                VStack(spacing: 8) {
                    if isOpening {
                        ProgressView().tint(.white)
                    }
                    Text(item.title)
                        .font(.system(size: 30, weight: .bold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 2)

                    Text(item.effectiveMetaLine)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)

                    Text(item.effectiveOverview)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.82))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 28)
                }
                .padding(.bottom, 36)
            }
            .frame(maxWidth: .infinity, minHeight: 500, maxHeight: 500)
            .clipped()
        }
        .buttonStyle(.plain)
    }
}

private struct HomeHeroPageIndicator: View {
    let count: Int
    let currentIndex: Int

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<count, id: \.self) { index in
                if index == currentIndex {
                    Capsule()
                        .fill(Color.white)
                        .frame(width: 18, height: 5)
                } else {
                    Circle()
                        .fill(Color.white.opacity(0.42))
                        .frame(width: 5, height: 5)
                }
            }
        }
    }
}

private struct HomeContinueWatchingCardView: View {
    let entry: WatchHistoryEntry
    let thumbnailURL: URL?
    let isOpening: Bool
    let onTap: () -> Void
    @Environment(\.themePalette) private var palette

    private var watchedLabel: String {
        if entry.isCompleted { return "已看完" }
        let secs = entry.positionSeconds.isFinite ? max(0, Int(entry.positionSeconds)) : 0
        let h = secs / 3600
        let m = (secs % 3600) / 60
        let s = secs % 60
        if h > 0 {
            return String(format: "已看 %d:%02d:%02d", h, m, s)
        }
        return String(format: "已看 %02d:%02d", m, s)
    }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .bottomLeading) {
                    Group {
                        if let thumbnailURL {
                            AsyncImage(url: thumbnailURL) { phase in
                                if case .success(let image) = phase {
                                    image
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    homePosterGradient(for: entry.title)
                                }
                            }
                        } else {
                            homePosterGradient(for: entry.title)
                        }
                    }
                    .frame(width: 214, height: 120)
                    .clipped()

                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.72)],
                        startPoint: .center,
                        endPoint: .bottom
                    )
                    .frame(width: 214, height: 120)

                    if isOpening {
                        ProgressView()
                            .tint(.white)
                            .frame(width: 214, height: 120)
                    }

                    VStack(alignment: .leading, spacing: 5) {
                        Text(watchedLabel)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.5), radius: 2, y: 1)

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.white.opacity(0.35))
                                Capsule()
                                    .fill(Color.white)
                                    .frame(width: geo.size.width * max(0.04, entry.progressRatio))
                            }
                        }
                        .frame(height: 3)
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 9)
                }
                .frame(width: 214, height: 120)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                Text(entry.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                    .lineLimit(1)
                    .frame(width: 214, alignment: .leading)

                Text("\(entry.sourceName) · \(entry.remainingLabel)")
                    .font(.caption2)
                    .foregroundStyle(palette.secondaryText)
                    .lineLimit(1)
                    .frame(width: 214, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
    }
}

private struct HomePosterCategoryRailView: View {
    let category: HomeMediaCategory
    let items: [HomeShowcaseVideoItem]
    let openingVideoID: String?
    let onOpenAll: () -> Void
    let onPlay: (HomeShowcaseVideoItem) -> Void
    @Environment(\.themePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button(action: onOpenAll) {
                HStack(spacing: 4) {
                    Text(category.rawValue)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(palette.primaryText)
                    Spacer()
                    Text("\(items.count)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.secondaryText)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.secondaryText)
                }
                .padding(.horizontal, 16)
            }
            .buttonStyle(.plain)

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 10) {
                    ForEach(items) { item in
                        HomePosterTileView(
                            item: item,
                            isOpening: openingVideoID == item.id,
                            width: 108,
                            height: 162,
                            onTap: { onPlay(item) }
                        )
                    }
                }
                .padding(.horizontal, 16)
            }
        }
    }
}

private struct HomePosterTileView: View {
    let item: HomeShowcaseVideoItem
    let isOpening: Bool
    let width: CGFloat
    let height: CGFloat
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .center) {
                Group {
                    if let posterURL = item.posterURL {
                        AsyncImage(url: posterURL) { phase in
                            if case .success(let image) = phase {
                                image
                                    .resizable()
                                    .scaledToFill()
                            } else {
                                fallbackPoster
                            }
                        }
                        .id(posterURL)
                    } else {
                        fallbackPoster
                    }
                }
                .frame(width: width, height: height)
                .clipped()

                if isOpening {
                    Color.black.opacity(0.45)
                    ProgressView().tint(.white)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isOpening)
        .accessibilityLabel(item.title)
    }

    private var fallbackPoster: some View {
        ZStack(alignment: .bottomLeading) {
            homePosterGradient(for: item.title)
            VStack(alignment: .leading, spacing: 4) {
                if !item.badgeText.isEmpty {
                    Text(item.badgeText)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                }
                Text(item.title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(3)
            }
            .padding(9)
        }
    }
}

private struct HomeLibrarySwitcherSheet: View {
    let cloudAccounts: [CloudDriveAccount]
    let fnOSAccounts: [FnOSServerAccount]
    let localSources: [LocalMediaSource]
    let onOpenPanSearch: () -> Void
    let onAddServer: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("快捷操作") {
                    Button {
                        onOpenPanSearch()
                    } label: {
                        Label("全网搜盘", systemImage: "sparkle.magnifyingglass")
                    }
                    Button {
                        onAddServer()
                    } label: {
                        Label("添加存储来源", systemImage: "plus.circle")
                    }
                }

                if !cloudAccounts.isEmpty {
                    Section("网盘") {
                        ForEach(cloudAccounts) { account in
                            NavigationLink {
                                CloudDirectoryListingView(account: account, relativePath: "", onPlayURL: nil)
                            } label: {
                                Label(account.displayName, systemImage: account.provider.systemImage)
                            }
                        }
                    }
                }

                if !fnOSAccounts.isEmpty {
                    Section("飞牛影视") {
                        ForEach(fnOSAccounts) { account in
                            NavigationLink {
                                FnOSLibraryBrowserView(account: account, onPlayURL: nil)
                            } label: {
                                Label(account.displayName, systemImage: "server.rack")
                            }
                        }
                    }
                }

                if !localSources.isEmpty {
                    Section("本机存储") {
                        ForEach(localSources) { source in
                            NavigationLink {
                                LocalDirectoryListingView(source: source, relativePath: "", onPlayURL: nil)
                            } label: {
                                Label(source.displayName, systemImage: "folder.fill")
                            }
                        }
                    }
                }
            }
            .navigationTitle("媒体库")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}

private struct HomeCategoryGridSheet: View {
    let category: HomeMediaCategory
    let items: [HomeShowcaseVideoItem]
    let openingVideoID: String?
    let onPlay: (HomeShowcaseVideoItem) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 12)], spacing: 14) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HomePosterTileView(
                                item: item,
                                isOpening: openingVideoID == item.id,
                                width: 108,
                                height: 162,
                                onTap: { onPlay(item) }
                            )
                            Text(item.title)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                    }
                }
                .padding(16)
            }
            .navigationTitle(category.rawValue)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
