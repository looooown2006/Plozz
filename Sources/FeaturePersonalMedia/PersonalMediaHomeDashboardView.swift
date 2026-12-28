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
    @State private var heroAccentColors: [URL: Color] = [:]
    @State private var scanGeneration = 0
    @State private var showingPanSearch = false
    @State private var showingLibrarySwitcher = false
    @State private var showingRecordsCenter = false
    @State private var activeCategorySheet: HomeMediaCategory?
    @State private var activePlaybackItem: DirectPlaybackItem?

    nonisolated private static let videoExtensions: Set<String> = [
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

    private var currentHeroAccentColor: Color? {
        let items = heroItems
        guard !items.isEmpty else { return nil }
        let safeIndex = min(max(0, heroIndex), items.count - 1)
        guard let url = items[safeIndex].effectiveHeroURL else { return nil }
        return heroAccentColors[url] ?? HeroDominantColorCache.color(for: url, variant: .heroBackdrop)
    }

    public var body: some View {
        GeometryReader { proxy in
            let viewportHeight = max(proxy.size.height, 480)
            let isLandscape = proxy.size.width > proxy.size.height
            let heroHeight: CGFloat = isLandscape
                ? min(max(viewportHeight * 0.72, 300), 420)
                : min(max(viewportHeight * 0.64, 420), 620)
            let heroTint = currentHeroAccentColor

            ZStack(alignment: .topLeading) {
                palette.backgroundBase.ignoresSafeArea()

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 0) {
                            heroStageSection(height: heroHeight, accentColor: heroTint)

                            if let statusError {
                                Text(statusError)
                                    .font(.footnote)
                                    .foregroundStyle(palette.errorText)
                                    .padding(.horizontal, 16)
                                    .padding(.top, 12)
                            }

                            if !continueWatchingVideos.isEmpty {
                                continueWatchingSection(overTintedBackdrop: heroTint != nil)
                                    .padding(.top, 18)
                                    .padding(.bottom, 22)
                            }
                        }
                        .background {
                            if let heroTint {
                                LinearGradient(
                                    stops: [
                                        .init(color: heroTint.opacity(0.0), location: 0.0),
                                        .init(color: heroTint.opacity(0.86), location: 0.62),
                                        .init(color: heroTint.opacity(0.55), location: 0.84),
                                        .init(color: palette.backgroundBase, location: 1.0)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            } else {
                                Color.clear
                            }
                        }

                        categorizedPostersContent
                            .padding(.top, continueWatchingVideos.isEmpty ? 20 : 6)
                    }
                    .padding(.bottom, 116 + proxy.safeAreaInsets.bottom)
                }
                .ignoresSafeArea(edges: .top)
                .refreshable {
                    await reload()
                }

                floatingLibraryButton
                    .padding(.top, max(8, proxy.safeAreaInsets.top > 0 ? 4 : 10))
            }
        }
        .animation(.easeInOut(duration: 0.4), value: heroIndex)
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
        .accessibilityLabel("打开媒体库切换")
    }

    // MARK: - Full-Bleed Hero Carousel

    @ViewBuilder
    private func heroStageSection(height: CGFloat, accentColor: Color?) -> some View {
        let items = heroItems
        if items.isEmpty {
            HomeEmptyHeroStage(
                sourceCount: cloudAccounts.count + localSources.count + fnOSAccounts.count,
                isScanning: isScanningVideos,
                height: min(height, 460),
                onPanSearch: { showingPanSearch = true },
                onAddServer: onAddServer
            )
        } else {
            ZStack(alignment: .bottom) {
                TabView(selection: $heroIndex) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        HomeHeroSlideView(
                            item: item,
                            height: height,
                            accentColor: item.effectiveHeroURL.flatMap { heroAccentColors[$0] ?? HeroDominantColorCache.color(for: $0, variant: .heroBackdrop) } ?? accentColor,
                            isOpening: openingVideoID == item.id,
                            onDominantColor: { url, color in
                                guard heroAccentColors[url] == nil else { return }
                                if heroAccentColors.count >= 64 {
                                    heroAccentColors.removeAll(keepingCapacity: true)
                                }
                                heroAccentColors[url] = color
                            },
                            onTap: { startPlaybackTask { await playShowcaseItem(item) } }
                        )
                        .tag(index)
                    }
                }
                #if os(iOS) || os(tvOS)
                .tabViewStyle(.page(indexDisplayMode: .never))
                #endif
                .frame(height: height)

                if items.count > 1 {
                    HomeHeroPageIndicator(count: items.count, currentIndex: min(heroIndex, items.count - 1))
                        .padding(.bottom, 12)
                }
            }
            .frame(height: height)
        }
    }

    // MARK: - Continue Watching (16:9 Wide Cards)

    private func continueWatchingSection(overTintedBackdrop: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                showingRecordsCenter = true
            } label: {
                HStack(spacing: 4) {
                    Text("最近观看")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(overTintedBackdrop ? Color.white : palette.primaryText)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(overTintedBackdrop ? Color.white.opacity(0.85) : palette.secondaryText)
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
                            overTintedBackdrop: overTintedBackdrop,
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
        scanGeneration &+= 1
        let activeGeneration = scanGeneration
        async let clouds = CloudDriveAccountStore.shared.accounts()
        async let locals = LocalMediaSourceStore.shared.sources()
        async let fnos = FnOSAccountStore.shared.accounts()
        let (c, l, f) = await (clouds, locals, fnos)
        guard !Task.isCancelled, scanGeneration == activeGeneration else { return }
        cloudAccounts = c
        localSources = l
        fnOSAccounts = f

        let signature = HomeShowcaseSnapshotStore.sourceSignature(
            cloudIDs: c.map(\.id),
            localIDs: l.map(\.id),
            fnOSIDs: f.map(\.id)
        )
        if c.isEmpty && l.isEmpty && f.isEmpty {
            isScanningVideos = false
            discoveredVideos = []
            heroIndex = 0
            await HomeShowcaseSnapshotStore.shared.clear()
            return
        }

        // PERF-07: Restore validated snapshot immediately so cold launch avoids blank hero.
        if discoveredVideos.isEmpty {
            let cachedRecords = await HomeShowcaseSnapshotStore.shared.load(expectedSignature: signature)
            guard !Task.isCancelled, scanGeneration == activeGeneration else { return }
            if let cachedRecords {
                let restored = Self.restoreShowcaseItems(
                    from: cachedRecords,
                    clouds: c,
                    locals: l,
                    fnOS: f
                )
                if !restored.isEmpty {
                    discoveredVideos = restored
                    if heroIndex >= heroItems.count { heroIndex = 0 }
                }
            }
        }

        await scanShowcaseVideos(clouds: c, locals: l, fnOS: f, signature: signature, generation: activeGeneration)
    }

    private enum ScanSourceResult: Sendable {
        case succeeded(sourceKey: String, sortKey: Int, items: [HomeShowcaseVideoItem])
        case failed(sourceKey: String)
    }

    private func scanShowcaseVideos(
        clouds: [CloudDriveAccount],
        locals: [LocalMediaSource],
        fnOS: [FnOSServerAccount],
        signature: String,
        generation: Int
    ) async {
        isScanningVideos = true
        defer {
            if scanGeneration == generation {
                isScanningVideos = false
            }
        }

        // H-02: Compute active source keys first so removed sources are pruned even when remaining sources fail offline.
        let activeSourceKeys: Set<String> = Set(
            fnOS.prefix(2).map { "fnos::\($0.id)" }
            + locals.prefix(3).map { "local::\($0.id)" }
            + clouds.prefix(4).map { "cloud::\($0.id)" }
        )
        let activeOnlyExisting = discoveredVideos.filter { item in
            let key: String
            switch item.origin {
            case .fnOS(let account, _): key = "fnos::\(account.id)"
            case .local(let source, _): key = "local::\(source.id)"
            case .cloud(let account, _): key = "cloud::\(account.id)"
            }
            return activeSourceKeys.contains(key)
        }
        if activeOnlyExisting.count != discoveredVideos.count {
            discoveredVideos = activeOnlyExisting
            if heroIndex >= heroItems.count { heroIndex = 0 }
        }

        // PERF-02 + H-02 + H-06 + R2-01: Distinguish success vs failure per source, keep deterministic order,
        // and enqueue all subdirectories (bounded by 4-way concurrency) so videos in dir #13+ are never dropped.
        var initialWork: [BoundedWorkQueue.WorkItem<ScanSourceResult>] = []

        for (idx, account) in fnOS.prefix(2).enumerated() {
            let sourceKey = "fnos::\(account.id)"
            initialWork.append(BoundedWorkQueue.WorkItem(priority: 0, order: idx) {
                do {
                    guard let token = await FnOSAccountStore.shared.token(for: account.id) else {
                        return ([.failed(sourceKey: sourceKey)], [])
                    }
                    let items = try await FnOSClient().fetchLibraryItems(baseURL: account.baseURL, token: token)
                    let mapped: [HomeShowcaseVideoItem] = items.prefix(16).map { item in
                        let cat = Self.inferCategory(title: item.title, fileName: item.title, path: item.mediaType, mediaType: item.mediaType)
                        return HomeShowcaseVideoItem(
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
                        )
                    }
                    return ([.succeeded(sourceKey: sourceKey, sortKey: idx, items: mapped)], [])
                } catch {
                    return ([.failed(sourceKey: sourceKey)], [])
                }
            })
        }

        for (idx, source) in locals.prefix(3).enumerated() {
            let sourceKey = "local::\(source.id)"
            initialWork.append(BoundedWorkQueue.WorkItem(priority: 1, order: idx) {
                do {
                    let fs = LocalFolderMediaFileSystem(rootURL: source.resolveURL(), includeHiddenFiles: false)
                    let entries = try await fs.list(relativePath: "")
                    var mapped: [HomeShowcaseVideoItem] = []
                    for entry in entries where entry.kind == .file && Self.isVideoFileName(entry.name) {
                        let displayTitle = Self.cleanDisplayTitle(from: entry.name, relativePath: entry.relativePath)
                        let cat = Self.inferCategory(title: displayTitle, fileName: entry.name, path: entry.relativePath, mediaType: nil)
                        mapped.append(HomeShowcaseVideoItem(
                            id: "local::\(source.resolveURL().appendingPathComponent(entry.relativePath).path)",
                            title: displayTitle,
                            fileName: entry.name,
                            relativePath: entry.relativePath,
                            sourceLabel: source.displayName,
                            badgeText: Self.badgeText(for: entry.name),
                            metaLine: "\(cat.rawValue) · \(source.displayName)",
                            overview: nil,
                            category: cat,
                            byteSize: entry.size ?? 0,
                            posterURL: nil,
                            backdropURL: nil,
                            releaseDate: nil,
                            richOverview: nil,
                            origin: .local(source: source, entry: entry)
                        ))
                        if mapped.count >= 12 { break }
                    }
                    return ([.succeeded(sourceKey: sourceKey, sortKey: 100 + idx, items: mapped)], [])
                } catch {
                    return ([.failed(sourceKey: sourceKey)], [])
                }
            })
        }

        for (accountIdx, account) in clouds.prefix(4).enumerated() {
            let sourceKey = "cloud::\(account.id)"
            initialWork.append(BoundedWorkQueue.WorkItem(priority: 2, order: accountIdx) {
                do {
                    let fs = CloudDriveMediaFileSystem(account: account, client: CloudDriveClientFactory.makeClient(for: account.provider))
                    let rootEntries = try await fs.list(relativePath: "")
                    var mapped: [HomeShowcaseVideoItem] = []
                    for entry in rootEntries where entry.kind == .file && Self.isVideoFileName(entry.name) {
                        mapped.append(Self.makeCloudShowcaseItem(account: account, entry: entry))
                        if mapped.count >= 12 { break }
                    }
                    let subDirs = rootEntries.filter { $0.kind == .directory }
                    let followUps: [BoundedWorkQueue.WorkItem<ScanSourceResult>] = subDirs.enumerated().map { dirIdx, dir in
                        BoundedWorkQueue.WorkItem(priority: 3, order: accountIdx * 10_000 + dirIdx) {
                            do {
                                let subEntries = try await fs.list(relativePath: dir.relativePath)
                                var subItems: [HomeShowcaseVideoItem] = []
                                for entry in subEntries where entry.kind == .file && Self.isVideoFileName(entry.name) {
                                    subItems.append(Self.makeCloudShowcaseItem(account: account, entry: entry))
                                    if subItems.count >= 8 { break }
                                }
                                return ([.succeeded(sourceKey: sourceKey, sortKey: 10_000 + accountIdx * 10_000 + dirIdx, items: subItems)], [])
                            } catch {
                                return ([.failed(sourceKey: sourceKey)], [])
                            }
                        }
                    }
                    return ([.succeeded(sourceKey: sourceKey, sortKey: 1_000 + accountIdx, items: mapped)], followUps)
                } catch {
                    return ([.failed(sourceKey: sourceKey)], [])
                }
            })
        }

        let rawOutcomes = await BoundedWorkQueue.run(
            maxConcurrency: 4,
            initial: initialWork
        ) { outcomes, earliestRemaining in
            // Only count completed batches whose sortKey strictly precedes every in-flight/pending WorkRank.
            let cutoffSortKey: Int
            if let earliestRemaining {
                switch earliestRemaining.priority {
                case 0: cutoffSortKey = earliestRemaining.order
                case 1: cutoffSortKey = 100 + earliestRemaining.order
                case 2: cutoffSortKey = 1_000 + earliestRemaining.order
                default: cutoffSortKey = 10_000 + earliestRemaining.order
                }
            } else {
                cutoffSortKey = Int.max
            }
            var uniqueIDs: Set<String> = []
            for outcome in outcomes {
                if case .succeeded(_, let sortKey, let items) = outcome, sortKey < cutoffSortKey {
                    for item in items {
                        uniqueIDs.insert(item.id)
                        if uniqueIDs.count >= 36 { return true }
                    }
                }
            }
            return false
        }
        guard !Task.isCancelled, scanGeneration == generation else { return }

        var succeededBatches: [(sortKey: Int, items: [HomeShowcaseVideoItem])] = []
        var failedSourceKeys: Set<String> = []
        var anySourceSucceeded = false
        for outcome in rawOutcomes {
            switch outcome {
            case .succeeded(_, let sortKey, let items):
                anySourceSucceeded = true
                succeededBatches.append((sortKey: sortKey, items: items))
            case .failed(let sourceKey):
                failedSourceKeys.insert(sourceKey)
            }
        }

        // H-02: If every remaining source failed (e.g., offline), keep only active cached entries.
        if !anySourceSucceeded && !activeOnlyExisting.isEmpty {
            discoveredVideos = activeOnlyExisting
            if heroIndex >= heroItems.count { heroIndex = 0 }
            return
        }

        let sortedNewItems = succeededBatches
            .sorted { $0.sortKey < $1.sortKey }
            .flatMap(\.items)

        // Preserve valid cached entries from active sources that failed in this pass.
        let preservedFromFailed = activeOnlyExisting.filter { item in
            let key: String
            switch item.origin {
            case .fnOS(let account, _): key = "fnos::\(account.id)"
            case .local(let source, _): key = "local::\(source.id)"
            case .cloud(let account, _): key = "cloud::\(account.id)"
            }
            return failedSourceKeys.contains(key)
        }

        var seenIDs: Set<String> = []
        var collected: [HomeShowcaseVideoItem] = []
        collected.reserveCapacity(36)
        for item in sortedNewItems + preservedFromFailed {
            guard seenIDs.insert(item.id).inserted else { continue }
            collected.append(item)
            if collected.count >= 36 { break }
        }

        // Preserve any already-resolved artwork from snapshot while re-scanning.
        let existingMetaByID = Dictionary(
            discoveredVideos.map { ($0.id, ($0.posterURL, $0.backdropURL, $0.releaseDate, $0.richOverview)) },
            uniquingKeysWith: { first, _ in first }
        )
        for idx in collected.indices {
            if let existing = existingMetaByID[collected[idx].id] {
                if collected[idx].posterURL == nil { collected[idx].posterURL = existing.0 }
                if collected[idx].backdropURL == nil { collected[idx].backdropURL = existing.1 }
                if collected[idx].releaseDate == nil { collected[idx].releaseDate = existing.2 }
                if collected[idx].richOverview == nil { collected[idx].richOverview = existing.3 }
            }
        }

        discoveredVideos = collected
        if heroIndex >= heroItems.count { heroIndex = 0 }

        if anySourceSucceeded {
            await HomeShowcaseSnapshotStore.shared.save(
                records: Self.snapshotRecords(from: collected),
                sourceSignature: signature
            )
        }
        await enrichPostersProgressively(for: collected, signature: signature, generation: generation)
    }

    private func enrichPostersProgressively(
        for snapshot: [HomeShowcaseVideoItem],
        signature: String,
        generation: Int
    ) async {
        struct EnrichResult: Sendable {
            let id: String
            let metadata: HomeMediaMetadata
        }

        let targets = snapshot
            .prefix(36)
            .filter { $0.posterURL == nil || $0.backdropURL == nil }
            .map { (id: $0.id, fileName: $0.fileName, relativePath: $0.relativePath) }
        guard !targets.isEmpty else { return }

        var working = discoveredVideos
        var pendingBatch: [EnrichResult] = []
        var anyCommitted = false
        var lastFlushAt = Date()

        func flushBatch() {
            guard !pendingBatch.isEmpty, !Task.isCancelled, scanGeneration == generation else { return }
            let byID = Dictionary(working.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            var updated = working
            var changed = false
            for hit in pendingBatch {
                guard let idx = byID[hit.id] else { continue }
                if updated[idx].posterURL == nil { updated[idx].posterURL = hit.metadata.posterURL; changed = true }
                if updated[idx].backdropURL == nil { updated[idx].backdropURL = hit.metadata.backdropURL; changed = true }
                if updated[idx].richOverview == nil { updated[idx].richOverview = hit.metadata.overview; changed = true }
                if updated[idx].releaseDate == nil { updated[idx].releaseDate = hit.metadata.releaseDate; changed = true }
                if let thumb = (hit.metadata.backdropURL ?? hit.metadata.posterURL)?.absoluteString {
                    PersonalMediaRecordsStore.shared.backfillThumbnailIfEmpty(id: hit.id, thumbnailURLString: thumb)
                }
            }
            pendingBatch.removeAll(keepingCapacity: true)
            lastFlushAt = Date()
            if changed {
                working = updated
                discoveredVideos = updated
                anyCommitted = true
            }
        }

        // PERF-04: Bounded 4-way progressive enrichment; fast items paint without waiting for slow ones.
        await withTaskGroup(of: EnrichResult?.self) { group in
            var iterator = targets.makeIterator()
            var inFlight = 0

            while inFlight < 4, !Task.isCancelled, let target = iterator.next() {
                inFlight += 1
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    let parsed = MediaFilenameParser.resolveDisplayTitle(fileName: target.fileName, relativePath: target.relativePath)
                    guard let meta = await MediaPosterMetadataResolver.shared.resolveRichMetadata(for: parsed) else {
                        return nil
                    }
                    return EnrichResult(id: target.id, metadata: meta)
                }
            }

            while let maybeResult = await group.next() {
                inFlight -= 1
                guard !Task.isCancelled, scanGeneration == generation else {
                    group.cancelAll()
                    break
                }
                if let result = maybeResult {
                    pendingBatch.append(result)
                    // H-07: Flush first hit immediately so Hero artwork appears without waiting for slow lookups.
                    if !anyCommitted || pendingBatch.count >= 4 || Date().timeIntervalSince(lastFlushAt) >= 0.18 {
                        flushBatch()
                    }
                }
                if let next = iterator.next() {
                    inFlight += 1
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        let parsed = MediaFilenameParser.resolveDisplayTitle(fileName: next.fileName, relativePath: next.relativePath)
                        guard let meta = await MediaPosterMetadataResolver.shared.resolveRichMetadata(for: parsed) else {
                            return nil
                        }
                        return EnrichResult(id: next.id, metadata: meta)
                    }
                }
            }
        }

        flushBatch()
        if anyCommitted, !Task.isCancelled, scanGeneration == generation {
            await HomeShowcaseSnapshotStore.shared.save(
                records: Self.snapshotRecords(from: discoveredVideos),
                sourceSignature: signature
            )
        }
    }

    private static func snapshotRecords(from items: [HomeShowcaseVideoItem]) -> [HomeShowcaseSnapshotRecord] {
        items.prefix(36).map { item in
            let originKind: String
            let originAccountID: String
            let originFileID: String?
            let originStablePath: String?
            switch item.origin {
            case .fnOS(let account, let media):
                originKind = "fnos"
                originAccountID = account.id
                originFileID = media.id
                originStablePath = nil
            case .local(let source, let entry):
                originKind = "local"
                originAccountID = source.id
                originFileID = nil
                originStablePath = entry.relativePath
            case .cloud(let account, let entry):
                originKind = "cloud"
                originAccountID = account.id
                originFileID = entry.stableFileID
                originStablePath = entry.relativePath
            }
            return HomeShowcaseSnapshotRecord(
                id: item.id,
                title: item.title,
                fileName: item.fileName,
                relativePath: item.relativePath,
                sourceLabel: item.sourceLabel,
                badgeText: item.badgeText,
                metaLine: item.metaLine,
                overview: item.overview,
                categoryRawValue: item.category.rawValue,
                byteSize: item.byteSize,
                posterURLString: item.posterURL?.absoluteString,
                backdropURLString: item.backdropURL?.absoluteString,
                releaseDate: item.releaseDate,
                richOverview: item.richOverview,
                originKind: originKind,
                originAccountID: originAccountID,
                originFileID: originFileID,
                originStablePath: originStablePath
            )
        }
    }

    private static func restoreShowcaseItems(
        from records: [HomeShowcaseSnapshotRecord],
        clouds: [CloudDriveAccount],
        locals: [LocalMediaSource],
        fnOS: [FnOSServerAccount]
    ) -> [HomeShowcaseVideoItem] {
        let cloudByID = Dictionary(clouds.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let localByID = Dictionary(locals.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let fnOSByID = Dictionary(fnOS.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        return records.compactMap { rec in
            let category = HomeMediaCategory(rawValue: rec.categoryRawValue) ?? .movie
            let origin: HomeShowcaseVideoItem.SourceOrigin
            switch rec.originKind {
            case "cloud":
                guard let account = cloudByID[rec.originAccountID],
                      let entry = try? RemoteFileEntry(
                          relativePath: rec.originStablePath ?? rec.relativePath,
                          kind: .file,
                          size: rec.byteSize > 0 ? rec.byteSize : nil,
                          stableFileID: rec.originFileID
                      ) else { return nil }
                origin = .cloud(account: account, entry: entry)
            case "local":
                guard let source = localByID[rec.originAccountID],
                      let entry = try? RemoteFileEntry(
                          relativePath: rec.originStablePath ?? rec.relativePath,
                          kind: .file,
                          size: rec.byteSize > 0 ? rec.byteSize : nil
                      ) else { return nil }
                origin = .local(source: source, entry: entry)
            case "fnos":
                guard let account = fnOSByID[rec.originAccountID], let fileID = rec.originFileID else { return nil }
                let item = FnOSMediaItem(
                    id: fileID,
                    title: rec.title,
                    year: rec.releaseDate.flatMap { Int($0.prefix(4)) },
                    mediaType: rec.badgeText.lowercased(),
                    posterURL: rec.posterURLString.flatMap(URL.init(string:))
                )
                origin = .fnOS(account: account, item: item)
            default:
                return nil
            }
            return HomeShowcaseVideoItem(
                id: rec.id,
                title: rec.title,
                fileName: rec.fileName,
                relativePath: rec.relativePath,
                sourceLabel: rec.sourceLabel,
                badgeText: rec.badgeText,
                metaLine: rec.metaLine,
                overview: rec.overview,
                category: category,
                byteSize: rec.byteSize,
                posterURL: rec.posterURLString.flatMap(URL.init(string:)),
                backdropURL: rec.backdropURLString.flatMap(URL.init(string:)),
                releaseDate: rec.releaseDate,
                richOverview: rec.richOverview,
                origin: origin
            )
        }
    }

    nonisolated private static func makeCloudShowcaseItem(account: CloudDriveAccount, entry: RemoteFileEntry) -> HomeShowcaseVideoItem {
        let title = cleanDisplayTitle(from: entry.name, relativePath: entry.relativePath)
        let cat = inferCategory(title: title, fileName: entry.name, path: entry.relativePath, mediaType: nil)
        return HomeShowcaseVideoItem(
            id: "\(account.id)::\(entry.relativePath)",
            title: title,
            fileName: entry.name,
            relativePath: entry.relativePath,
            sourceLabel: account.displayName,
            badgeText: badgeText(for: entry.name),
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

    nonisolated private static func matchesWordBoundary(_ term: String, in haystack: String) -> Bool {
        haystack.range(of: #"\b\#(term)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    nonisolated private static func inferCategory(title: String, fileName: String, path: String, mediaType: String?) -> HomeMediaCategory {
        let haystack = "\(title) \(fileName) \(path) \(mediaType ?? "")".lowercased()
        let docCJK = ["纪录片", "记录片", "国家地理"]
        let docEnglish = ["documentary", "bbc", "nhk"]
        if docCJK.contains(where: { haystack.contains($0) })
            || haystack.contains("national geographic")
            || docEnglish.contains(where: { matchesWordBoundary($0, in: haystack) }) {
            return .documentary
        }
        let animeCJK = ["动漫", "动画", "番剧", "新番", "国漫", "日漫"]
        let animeEnglish = ["anime", "animation", "cartoon"]
        if animeCJK.contains(where: { haystack.contains($0) })
            || animeEnglish.contains(where: { matchesWordBoundary($0, in: haystack) }) {
            return .anime
        }
        let parsed = MediaFilenameParser.parse(fileName)
        let lowerType = (mediaType ?? "").lowercased()
        if parsed.season != nil
            || parsed.episode != nil
            || matchesWordBoundary("tv", in: lowerType)
            || matchesWordBoundary("series", in: lowerType)
            || matchesWordBoundary("episode", in: lowerType)
            || haystack.contains("电视剧")
            || haystack.contains("剧集") {
            return .series
        }
        return .movie
    }

    private static func resolvedCloudHeaders(
        baseHeaders: [String: String],
        account: CloudDriveAccount,
        downloadURL: URL,
        tokens: CloudDriveTokens
    ) -> [String: String] {
        var headers = baseHeaders
        if account.provider == .quarkPan,
           let quarkHeaders = try? QuarkPanClient.scopedDownloadHeaders(for: downloadURL, tokens: tokens) {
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
        return headers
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
                    let headers = Self.resolvedCloudHeaders(
                        baseHeaders: desc.headers,
                        account: account,
                        downloadURL: desc.url,
                        tokens: latestTokens
                    )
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
                let headers = Self.resolvedCloudHeaders(
                    baseHeaders: desc.headers,
                    account: account,
                    downloadURL: desc.url,
                    tokens: latestTokens
                )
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

    nonisolated private static func isVideoFileName(_ name: String) -> Bool {
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        return videoExtensions.contains(ext)
    }

    nonisolated private static func cleanDisplayTitle(from fileName: String, relativePath: String = "") -> String {
        let parsed = relativePath.isEmpty
            ? MediaFilenameParser.parse(fileName)
            : MediaFilenameParser.resolveDisplayTitle(fileName: fileName, relativePath: relativePath)
        if let ep = parsed.episodeLabel {
            return "\(parsed.title) · \(ep)"
        }
        return parsed.title
    }

    nonisolated private static func badgeText(for fileName: String) -> String {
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
    let height: CGFloat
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
            .frame(height: height)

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
    let height: CGFloat
    let accentColor: Color?
    let isOpening: Bool
    let onDominantColor: @MainActor (URL, Color) -> Void
    let onTap: () -> Void

    var body: some View {
        let washColor = accentColor ?? homeHeroAccentColor(for: item.title)

        Button(action: onTap) {
            ZStack(alignment: .bottom) {
                Group {
                    if let artworkURL = item.effectiveHeroURL {
                        CachedPosterImage(
                            url: artworkURL,
                            variant: .heroBackdrop,
                            contentMode: .fill,
                            onDecodedColor: { color in
                                onDominantColor(artworkURL, color)
                            }
                        ) {
                            homePosterGradient(for: item.title)
                        }
                    } else {
                        homePosterGradient(for: item.title)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
                .clipped()

                // Seamless bottom wash sampled from actual poster color with legibility veil for bright artwork.
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .clear, location: 0.42),
                        .init(color: Color.black.opacity(0.24), location: 0.62),
                        .init(color: washColor.opacity(0.76), location: 0.80),
                        .init(color: washColor.opacity(0.94), location: 1.0)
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
                        .shadow(color: .black.opacity(0.38), radius: 8, y: 2)

                    Text(item.effectiveMetaLine)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.90))
                        .lineLimit(1)

                    Text(item.effectiveOverview)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.84))
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 28)
                }
                .padding(.bottom, 34)
            }
            .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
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
    var overTintedBackdrop: Bool = false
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
                            CachedPosterImage(url: thumbnailURL, variant: .landscapeCard, contentMode: .fill) {
                                homePosterGradient(for: entry.title)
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
                    .foregroundStyle(overTintedBackdrop ? Color.white : palette.primaryText)
                    .lineLimit(1)
                    .frame(width: 214, alignment: .leading)

                Text("\(entry.sourceName) · \(entry.remainingLabel)")
                    .font(.caption2)
                    .foregroundStyle(overTintedBackdrop ? Color.white.opacity(0.78) : palette.secondaryText)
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
    var width: CGFloat? = nil
    var height: CGFloat? = nil
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .center) {
                Group {
                    if let posterURL = item.posterURL {
                        CachedPosterImage(url: posterURL, variant: .posterCard, contentMode: .fill) {
                            fallbackPoster
                        }
                    } else {
                        fallbackPoster
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()

                if isOpening {
                    Color.black.opacity(0.45)
                    ProgressView().tint(.white)
                }
            }
            .modifier(PosterTileSizingModifier(width: width, height: height))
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

private struct PosterTileSizingModifier: ViewModifier {
    let width: CGFloat?
    let height: CGFloat?

    func body(content: Content) -> some View {
        if let width, let height {
            content.frame(width: width, height: height)
        } else {
            content.aspectRatio(2.0 / 3.0, contentMode: .fit)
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
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 108, maximum: 160), spacing: 12)], spacing: 14) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HomePosterTileView(
                                item: item,
                                isOpening: openingVideoID == item.id,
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
