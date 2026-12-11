import SwiftUI
import FeatureAppleAI
import FeatureDanmaku
import MediaTransportLocal
#if canImport(UIKit)
import UIKit
#endif

/// Top-level Settings Hub matching ddPlayer parity (P14):
/// - Independent 4-tile quick preferences bar (avoids SwiftUI List HStack link collision)
/// - iCloud & Trakt sync status summary cards
/// - General, Home Layout (N15), Privacy Lock (N13), Danmaku, Local Library, Add Storage
public struct PersonalMediaSettingsHubView: View {
    private enum QuickDestination: Hashable, Identifiable {
        case playback
        case aiSubtitle
        case appearance
        case cache

        var id: Self { self }
    }

    @ObservedObject private var prefs: PersonalMediaPreferencesStore
    @ObservedObject private var privacyManager = PrivacyLockManager.shared
    public var onOpenDownloads: () -> Void
    public var onOpenSync: () -> Void
    public var onOpenTrakt: () -> Void
    public var onOpenPrivacy: () -> Void
    public var onOpenAddStorage: () -> Void
    public var iCloudSyncStatusText: String
    public var iCloudSyncActive: Bool
    public var traktSyncStatusText: String
    public var traktConnected: Bool

    @State private var activeQuickDestination: QuickDestination?

    public init(
        prefs: PersonalMediaPreferencesStore = .shared,
        onOpenDownloads: @escaping () -> Void = {},
        onOpenSync: @escaping () -> Void = {},
        onOpenTrakt: @escaping () -> Void = {},
        onOpenPrivacy: @escaping () -> Void = {},
        onOpenAddStorage: @escaping () -> Void = {},
        iCloudSyncStatusText: String = "已就绪",
        iCloudSyncActive: Bool = true,
        traktSyncStatusText: String = "未连接",
        traktConnected: Bool = false
    ) {
        self.prefs = prefs
        self.onOpenDownloads = onOpenDownloads
        self.onOpenSync = onOpenSync
        self.onOpenTrakt = onOpenTrakt
        self.onOpenPrivacy = onOpenPrivacy
        self.onOpenAddStorage = onOpenAddStorage
        self.iCloudSyncStatusText = iCloudSyncStatusText
        self.iCloudSyncActive = iCloudSyncActive
        self.traktSyncStatusText = traktSyncStatusText
        self.traktConnected = traktConnected
    }

    public var body: some View {
        List {
            Section("偏好设置") {
                HStack(spacing: 8) {
                    quickTile(title: "播放设置", icon: "play.rectangle", destination: .playback)
                    quickTile(title: "AI 字幕", icon: "captions.bubble", destination: .aiSubtitle)
                    quickTile(title: "外观", icon: "circle.lefthalf.filled", destination: .appearance)
                    quickTile(title: "缓存管理", icon: "internaldrive", destination: .cache)
                }
                .padding(.vertical, 6)
            }

            Section("同步状态") {
                HStack(spacing: 10) {
                    syncStatusCard(
                        title: "iCloud 同步",
                        status: iCloudSyncStatusText,
                        icon: "icloud.fill",
                        isActive: iCloudSyncActive,
                        tint: .blue,
                        action: onOpenSync
                    )
                    syncStatusCard(
                        title: "Trakt 记录",
                        status: traktSyncStatusText,
                        icon: "checkmark.seal.fill",
                        isActive: traktConnected,
                        tint: .red,
                        action: onOpenTrakt
                    )
                }
                .padding(.vertical, 4)
            }

            Section("更多") {
                Button(action: onOpenAddStorage) {
                    Label("添加网络存储", systemImage: "externaldrive.badge.plus")
                }
                Button(action: onOpenDownloads) {
                    Label("下载", systemImage: "arrow.down.circle")
                }
                NavigationLink {
                    GeneralMediaSettingsView(prefs: prefs)
                } label: {
                    Label("通用", systemImage: "slider.horizontal.3")
                }
                NavigationLink {
                    HomeLayoutEditorView(prefs: prefs)
                } label: {
                    Label("首页布局", systemImage: "rectangle.grid.1x2")
                }
                NavigationLink {
                    DanmakuSettingsView()
                } label: {
                    Label("弹幕", systemImage: "text.bubble")
                }
                NavigationLink {
                    LocalLibraryManagerView()
                } label: {
                    Label("本地媒体库", systemImage: "play.square.stack")
                }
                NavigationLink {
                    PrivacyLockSettingsView(manager: privacyManager)
                        .onAppear { onOpenPrivacy() }
                } label: {
                    HStack {
                        Label("隐私保护", systemImage: "lock.shield")
                        Spacer()
                        Text(privacyManager.isLockEnabled ? "已开启" : "未开启")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("个人媒体设置")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .navigationDestination(item: $activeQuickDestination) { destination in
            switch destination {
            case .playback:
                EnhancedPlaybackSettingsView(prefs: prefs)
            case .aiSubtitle:
                AISubtitleSettingsView()
            case .appearance:
                AppearanceMenuSettingsView(prefs: prefs)
            case .cache:
                EnhancedCacheManagerView(prefs: prefs)
            }
        }
    }

    private func quickTile(title: String, icon: String, destination: QuickDestination) -> some View {
        Button {
            activeQuickDestination = destination
        } label: {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func syncStatusCard(
        title: String,
        status: String,
        icon: String,
        isActive: Bool,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: icon)
                        .foregroundStyle(isActive ? tint : .secondary)
                    Spacer()
                    Circle()
                        .fill(isActive ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 8, height: 8)
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// Complete Playback Settings page including Apple AI Frame Interpolation benchmark.
public struct EnhancedPlaybackSettingsView: View {
    @ObservedObject private var prefs: PersonalMediaPreferencesStore
    @State private var benchmarkResult: AIFrameInterpolationBenchmarkResult?
    @State private var isBenchmarking = false

    public init(prefs: PersonalMediaPreferencesStore = .shared) {
        self.prefs = prefs
    }

    public var body: some View {
        Form {
            Section("播放") {
                Toggle("自动续播", isOn: $prefs.playback.autoContinueNextEpisode)
                Toggle("后台播放", isOn: $prefs.playback.backgroundPlayback)
                Toggle("自动进入画中画", isOn: $prefs.playback.autoEnterPiP)
                Toggle("预加载下一集", isOn: $prefs.playback.preloadNextEpisode)
                Toggle("短视频模式", isOn: $prefs.playback.shortVideoMode)
                Toggle("关闭播放器时清空视频缓存", isOn: $prefs.playback.clearVideoCacheOnClose)
                Picker("选片资源排序", selection: $prefs.playback.resourceSortOrder) {
                    ForEach(ResourceSortOrder.allCases) { order in
                        Text(order.rawValue).tag(order)
                    }
                }
            }

            Section("倍速") {
                Picker("默认倍速", selection: $prefs.playback.defaultPlaybackSpeed) {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0], id: \.self) { speed in
                        Text(String(format: "%.2gx", speed)).tag(speed)
                    }
                }
                Picker("长按加速", selection: $prefs.playback.longPressBoostSpeed) {
                    ForEach([1.5, 2.0, 2.5, 3.0, 4.0], id: \.self) { speed in
                        Text(String(format: "%.1fx", speed)).tag(speed)
                    }
                }
            }

            Section("播放器按钮") {
                NavigationLink("自定义播放器按钮布局") {
                    PlayerButtonsCustomizationView(prefs: prefs)
                }
                Picker("快退时长", selection: $prefs.playback.rewindSeconds) {
                    ForEach([5, 10, 15, 30, 60], id: \.self) { sec in
                        Text("\(sec) 秒").tag(sec)
                    }
                }
                Picker("快进时长", selection: $prefs.playback.forwardSeconds) {
                    ForEach([5, 10, 15, 30, 60], id: \.self) { sec in
                        Text("\(sec) 秒").tag(sec)
                    }
                }
            }

            Section("开片动画") {
                Toggle("开片动画", isOn: $prefs.playback.openingAnimationEnabled)
                Picker("开片风格", selection: $prefs.playback.openingAnimationStyle) {
                    ForEach(OpeningAnimationStyle.allCases) { style in
                        Text(style.rawValue).tag(style)
                    }
                }
            }

            Section("画面与亮度") {
                Toggle("跟随设备旋转", isOn: $prefs.playback.followDeviceRotation)
                Toggle("退出播放器还原系统亮度", isOn: $prefs.playback.restoreSystemBrightnessOnExit)
                Toggle("记住上次播放亮度", isOn: $prefs.playback.rememberLastPlaybackBrightness)
            }

            Section {
                Toggle("启用 AI 插帧", isOn: $prefs.playback.aiFrameInterpolationEnabled)
                Toggle("记住画质增强选择", isOn: $prefs.playback.rememberVideoEnhancementChoice)
                Button {
                    guard !isBenchmarking else { return }
                    Task {
                        isBenchmarking = true
                        defer { isBenchmarking = false }
                        benchmarkResult = await AppleFrameInterpolationEngine.shared.runBenchmark()
                    }
                } label: {
                    HStack {
                        Text("插帧能力检测")
                            .foregroundStyle(.primary)
                        Spacer()
                        if isBenchmarking {
                            ProgressView()
                        } else {
                            Text(benchmarkResult?.summaryLabel ?? "点击检测")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(isBenchmarking)
            } header: {
                Text("画质增强")
            } footer: {
                Text("适用于 1080P 及以下、30FPS 及以下的普通视频。")
            }

            Section("字幕与音轨") {
                Picker("默认音轨语言", selection: $prefs.playback.defaultAudioLanguage) {
                    ForEach(["不自动选择", "简体中文", "繁体中文", "英语", "日语", "韩语"], id: \.self) { lang in
                        Text(lang).tag(lang)
                    }
                }
                Picker("默认字幕语言", selection: $prefs.playback.defaultSubtitleLanguage) {
                    ForEach(["不自动选择", "简体中文", "繁体中文", "英语", "日语", "韩语"], id: \.self) { lang in
                        Text(lang).tag(lang)
                    }
                }
                Picker("音量增强", selection: $prefs.playback.volumeBoost) {
                    ForEach(VolumeBoostLevel.allCases) { level in
                        Text(level.displayName).tag(level)
                    }
                }
            }

            Section("片头片尾跳过") {
                Picker("跳过方式", selection: $prefs.playback.skipSegmentStyle) {
                    ForEach(SkipSegmentStyle.allCases) { style in
                        Text(style.rawValue).tag(style)
                    }
                }
                Toggle("云端片头片尾识别", isOn: $prefs.playback.cloudIntroOutroRecognition)
            }
        }
        .navigationTitle("播放设置")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            benchmarkResult = await AppleFrameInterpolationEngine.shared.cachedBenchmark()
        }
    }
}

public struct PlayerButtonsCustomizationView: View {
    @ObservedObject var prefs: PersonalMediaPreferencesStore

    public init(prefs: PersonalMediaPreferencesStore = .shared) {
        self.prefs = prefs
    }

    public var body: some View {
        List {
            ForEach(PlayerControlButtonKind.allCases) { kind in
                let isSelected = prefs.playback.enabledPlayerButtons.contains(kind)
                Button {
                    if isSelected {
                        prefs.playback.enabledPlayerButtons.removeAll { $0 == kind }
                    } else {
                        prefs.playback.enabledPlayerButtons.append(kind)
                    }
                } label: {
                    HStack {
                        Label(kind.rawValue, systemImage: kind.systemImage)
                        Spacer()
                        if isSelected {
                            Image(systemName: "checkmark")
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                }
                .foregroundStyle(.primary)
            }
        }
        .navigationTitle("播放器按钮")
    }
}

/// General metadata & file browsing settings matching the "通用" screen (P14).
public struct GeneralMediaSettingsView: View {
    @ObservedObject private var prefs: PersonalMediaPreferencesStore
    @State private var lastRefreshMessage: String?

    public init(prefs: PersonalMediaPreferencesStore = .shared) {
        self.prefs = prefs
    }

    public var body: some View {
        Form {
            Section("数据与资源") {
                Picker("元数据语言", selection: $prefs.general.metadataLanguage) {
                    ForEach(["系统默认", "简体中文", "繁体中文", "English", "日本語"], id: \.self) { Text($0).tag($0) }
                }
                Picker("Logo 语言", selection: $prefs.general.logoLanguage) {
                    ForEach(["跟随元数据语言", "简体中文", "English", "原声语言"], id: \.self) { Text($0).tag($0) }
                }
                Picker("海报语言", selection: $prefs.general.posterLanguage) {
                    ForEach(["跟随元数据语言", "简体中文", "English", "无文字海报"], id: \.self) { Text($0).tag($0) }
                }
                Button {
                    Task {
                        await CacheManagementService.shared.invalidateCache()
                        NotificationCenter.default.post(
                            name: .plozzPersonalMediaLibraryRefreshRequested,
                            object: nil
                        )
                        lastRefreshMessage = "已刷新"
                    }
                } label: {
                    HStack {
                        Text("刷新媒体库资料")
                        Spacer()
                        if let msg = lastRefreshMessage {
                            Text(msg).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("本地资料优先") {
                Toggle("优先使用本地海报图片", isOn: $prefs.general.preferLocalPosterImages)
                Toggle("优先使用 NFO 影视数据", isOn: $prefs.general.preferLocalNFOData)
            }

            Section {
                Toggle("文件夹置顶", isOn: $prefs.general.pinFoldersOnTop)
                Toggle("显示隐藏文件", isOn: $prefs.general.showHiddenFiles)
                Toggle("删除前确认", isOn: $prefs.general.confirmBeforeDelete)
                Toggle("重命名时编辑扩展名", isOn: $prefs.general.editExtensionWhenRenaming)
            } header: {
                Text("文件浏览")
            } footer: {
                Text("关闭扩展名编辑时，重命名会自动保留原扩展名。")
            }

            Section("高清图片") {
                Toggle("相邻图片预取", isOn: $prefs.general.prefetchAdjacentPhotos)
            }
        }
        .navigationTitle("通用")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

/// Appearance, Tab Bar customization, Home Layout, and Alternate App Icon settings (P14).
public struct AppearanceMenuSettingsView: View {
    @ObservedObject private var prefs: PersonalMediaPreferencesStore
    @State private var iconErrorMessage: String?

    public init(prefs: PersonalMediaPreferencesStore = .shared) {
        self.prefs = prefs
    }

    public var body: some View {
        Form {
            Section("外观") {
                Picker("界面外观", selection: $prefs.appearance.appearanceMode) {
                    ForEach(AppAppearanceMode.allCases) { mode in
                        Label(mode.rawValue, systemImage: mode.systemImage).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Picker("软件语言", selection: $prefs.appearance.appLanguageDisplay) {
                    ForEach(["跟随系统", "简体中文", "繁体中文", "English", "日本語"], id: \.self) { Text($0).tag($0) }
                }
            }

            Section {
                Toggle("首页", isOn: $prefs.appearance.showHomeTab)
                    .disabled(prefs.appearance.showHomeTab && prefs.appearance.visibleTabCount <= 1)
                Toggle("资源库", isOn: $prefs.appearance.showLibraryTab)
                    .disabled(prefs.appearance.showLibraryTab && prefs.appearance.visibleTabCount <= 1)
                Toggle("记录", isOn: $prefs.appearance.showRecordsTab)
                    .disabled(prefs.appearance.showRecordsTab && prefs.appearance.visibleTabCount <= 1)
                Toggle("音乐", isOn: $prefs.appearance.showMusicTab)
                    .disabled(prefs.appearance.showMusicTab && prefs.appearance.visibleTabCount <= 1)
                Toggle("搜索", isOn: $prefs.appearance.showSearchTab)
                    .disabled(prefs.appearance.showSearchTab && prefs.appearance.visibleTabCount <= 1)
            } header: {
                Text("菜单栏")
            } footer: {
                Text("至少保留一个显示栏目。")
            }

            Section("首页") {
                NavigationLink {
                    HomeLayoutEditorView(prefs: prefs)
                } label: {
                    Label("自定义首页栏目", systemImage: "rectangle.grid.1x2")
                }
            }

            Section("软件图标") {
                HStack(spacing: 16) {
                    ForEach(AppAlternateIconChoice.allCases) { choice in
                        Button {
                            let previous = prefs.appearance.iconChoice
                            prefs.appearance.iconChoice = choice
                            Task { await applyAppIcon(choice, fallback: previous) }
                        } label: {
                            VStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(choice == .defaultIcon ? Color.white : (choice == .darkIcon ? Color.black : Color(white: 0.18)))
                                    .frame(width: 60, height: 60)
                                    .overlay(
                                        Image(systemName: "play.fill")
                                            .font(.title2)
                                            .foregroundStyle(choice == .frostBlack ? .gray : .blue)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(
                                                prefs.appearance.iconChoice == choice ? Color.accentColor : Color.gray.opacity(0.3),
                                                lineWidth: prefs.appearance.iconChoice == choice ? 2.5 : 1
                                            )
                                    )
                                Text(choice.rawValue)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 6)

                if let iconErrorMessage {
                    Text(iconErrorMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("外观")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func applyAppIcon(_ choice: AppAlternateIconChoice, fallback: AppAlternateIconChoice) async {
        #if canImport(UIKit) && os(iOS)
        guard UIApplication.shared.supportsAlternateIcons else { return }
        do {
            try await UIApplication.shared.setAlternateIconName(choice.alternateIconName)
            iconErrorMessage = nil
        } catch {
            prefs.appearance.iconChoice = fallback
            iconErrorMessage = "图标切换未生效"
        }
        #endif
    }
}

/// Cache usage inspector and granular async cleanup view (P14 + CacheManagementService).
public struct EnhancedCacheManagerView: View {
    @ObservedObject private var prefs: PersonalMediaPreferencesStore
    @State private var snapshot = CacheUsageSnapshot()
    @State private var isScanning = false
    @State private var isClearing = false
    @State private var showingClearAllConfirm = false

    public init(prefs: PersonalMediaPreferencesStore = .shared) {
        self.prefs = prefs
    }

    private var breakdownSegments: [(color: Color, bytes: Int64)] {
        let raw: [(Color, Int64)] = [
            (.blue, snapshot.videoPrecacheBytes),
            (.cyan, snapshot.imageCacheBytes),
            (.indigo.opacity(0.65), snapshot.localMetadataBytes + snapshot.serverCacheBytes),
            (.purple.opacity(0.5), snapshot.musicArtworkBytes)
        ]
        return raw.filter { $0.1 > 0 }
    }

    public var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("已用缓存")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if isScanning || isClearing {
                            ProgressView()
                                #if !os(tvOS)
                                .controlSize(.small)
                                #endif
                        }
                    }

                    Text(formatBytes(snapshot.totalBytes))
                        .font(.title.bold())

                    GeometryReader { geo in
                        let segments = breakdownSegments
                        let total = max(1.0, Double(snapshot.totalBytes))
                        let spacing: CGFloat = 2
                        let totalSpacing = spacing * CGFloat(max(0, segments.count - 1))
                        let usableWidth = max(0, geo.size.width - totalSpacing)

                        if segments.isEmpty {
                            Capsule().fill(Color.secondary.opacity(0.15))
                        } else {
                            HStack(spacing: spacing) {
                                ForEach(Array(segments.enumerated()), id: \.offset) { _, seg in
                                    Rectangle()
                                        .fill(seg.color)
                                        .frame(width: max(2, usableWidth * (Double(seg.bytes) / total)))
                                }
                            }
                            .clipShape(Capsule())
                        }
                    }
                    .frame(height: 8)
                    .background(Color.secondary.opacity(0.15), in: Capsule())

                    HStack(spacing: 12) {
                        legendDot(color: .blue, label: "视频预缓存")
                        legendDot(color: .cyan, label: "图片缓存")
                        legendDot(color: .indigo.opacity(0.65), label: "媒体库资料")
                        legendDot(color: .purple.opacity(0.5), label: "音乐匹配")
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
            }

            Section("视频预缓存") {
                Text("\(formatBytes(snapshot.videoPrecacheBytes)) / \(formatGBLimit(prefs.cachePolicy.wifiVideoPrecacheLimitGB))")
                    .font(.headline)
                Picker("Wi-Fi 容量上限", selection: $prefs.cachePolicy.wifiVideoPrecacheLimitGB) {
                    ForEach([0.5, 1.0, 2.0, 4.0, 8.0], id: \.self) { gb in
                        Text(formatGBLimit(gb)).tag(gb)
                    }
                }
                Picker("蜂窝数据容量上限", selection: $prefs.cachePolicy.cellularVideoPrecacheLimitMB) {
                    ForEach([64, 128, 256, 512, 1024], id: \.self) { mb in
                        Text("\(mb) MB").tag(mb)
                    }
                }
                Button("清理视频预缓存", role: .destructive) {
                    Task { await clearCategories([.videoPrecache]) }
                }
                .disabled(isClearing || snapshot.videoPrecacheBytes == 0)
            }

            Section("图片缓存") {
                Text("\(formatBytes(snapshot.imageCacheBytes)) / \(formatGBLimit(prefs.cachePolicy.imageCacheLimitGB))")
                    .font(.headline)
                Picker("容量上限", selection: $prefs.cachePolicy.imageCacheLimitGB) {
                    ForEach([1.0, 2.0, 5.0, 10.0, 20.0], id: \.self) { gb in
                        Text(formatGBLimit(gb)).tag(gb)
                    }
                }
                Button("清理图片缓存", role: .destructive) {
                    Task { await clearCategories([.imageCache]) }
                }
                .disabled(isClearing || snapshot.imageCacheBytes == 0)
            }

            Section("媒体服务器缓存") {
                Text(formatBytes(snapshot.serverCacheBytes)).font(.headline)
                Button("清理媒体服务器缓存", role: .destructive) {
                    Task { await clearCategories([.serverCache]) }
                }
                .disabled(isClearing || snapshot.serverCacheBytes == 0)
            }

            Section("本地媒体库与资料") {
                Text(formatBytes(snapshot.localMetadataBytes)).font(.headline)
                NavigationLink("本地媒体库") {
                    LocalLibraryManagerView()
                }
            }

            Section("音乐封面与歌词") {
                Text(formatBytes(snapshot.musicArtworkBytes)).font(.headline)
                Button("清理匹配的封面与歌词", role: .destructive) {
                    Task { await clearCategories([.musicArtwork]) }
                }
                .disabled(isClearing || snapshot.musicArtworkBytes == 0)
            }

            Section {
                Button("清理全部缓存", role: .destructive) {
                    showingClearAllConfirm = true
                }
                .disabled(isClearing)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .navigationTitle("缓存管理")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            await scanSizes(forceRefresh: false)
        }
        .alert("清理全部缓存？", isPresented: $showingClearAllConfirm) {
            Button("取消", role: .cancel) {}
            Button("清理", role: .destructive) {
                Task { await clearAll() }
            }
        } message: {
            Text("将清理视频预缓存、图片缓存、服务器缓存与音乐封面，不影响本机已导入文件。")
        }
    }

    private func legendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
        }
    }

    private func scanSizes(forceRefresh: Bool) async {
        isScanning = true
        defer { isScanning = false }
        let result = await CacheManagementService.shared.scanSizes(forceRefresh: forceRefresh)
        guard !Task.isCancelled else { return }
        snapshot = result
    }

    private func clearCategories(_ categories: Set<CacheCategory>) async {
        isClearing = true
        defer { isClearing = false }
        if categories.contains(.imageCache) {
            await PhotoGalleryImageCache.shared.evictAll()
        }
        snapshot = await CacheManagementService.shared.clear(categories: categories)
    }

    private func clearAll() async {
        isClearing = true
        defer { isClearing = false }
        await PhotoGalleryImageCache.shared.evictAll()
        snapshot = await CacheManagementService.shared.clearAllDisposableCaches()
    }

    private func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 B" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func formatGBLimit(_ gb: Double) -> String {
        if gb.truncatingRemainder(dividingBy: 1) == 0 {
            return "\(Int(gb)) GB"
        }
        return String(format: "%.1f GB", gb)
    }
}

/// Local Media Library & Unmatched Files Resolution screen ("本地媒体库").
public struct LocalLibraryManagerView: View {
    @ObservedObject private var records: PersonalMediaRecordsStore
    @State private var localSources: [LocalMediaSource] = []
    @State private var editingUnmatched: UnmatchedMediaFile?
    @State private var manualTitle = ""
    @State private var manualTMDBID = ""
    @State private var showingResetConfirm = false

    public init(records: PersonalMediaRecordsStore = .shared) {
        self.records = records
    }

    public var body: some View {
        List {
            Section("我的媒体库") {
                HStack {
                    Text("已添加文件夹")
                    Spacer()
                    Text("\(localSources.count)").foregroundStyle(.secondary)
                }
                HStack {
                    Text("未识别文件")
                    Spacer()
                    Text("\(records.unmatchedFiles.count)").foregroundStyle(.secondary)
                }
                HStack {
                    Text("已手动匹配")
                    Spacer()
                    Text("\(records.resolvedOverrides.count)").foregroundStyle(.secondary)
                }
            }

            if !records.unmatchedFiles.isEmpty {
                Section("未识别文件") {
                    ForEach(records.unmatchedFiles) { file in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(file.fileName).font(.subheadline.weight(.medium))
                                Text("\(file.sourceName) · \(file.relativePath)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("去处理") {
                                manualTitle = file.fileName
                                manualTMDBID = file.manualTMDBID ?? ""
                                editingUnmatched = file
                            }
                            .buttonStyle(.borderedProminent)
                            #if !os(tvOS)
                            .controlSize(.small)
                            #endif
                        }
                    }
                }
            }

            Section("存储与清理") {
                Button("清理图片缓存") {
                    Task {
                        await PhotoGalleryImageCache.shared.evictAll()
                        _ = await CacheManagementService.shared.clear(categories: [.imageCache])
                    }
                }
                Button("重置本地媒体库", role: .destructive) {
                    showingResetConfirm = true
                }
            }
        }
        .navigationTitle("本地媒体库")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            localSources = await LocalMediaSourceStore.shared.sources()
        }
        .alert("重置本地媒体库？", isPresented: $showingResetConfirm) {
            Button("取消", role: .cancel) {}
            Button("重置", role: .destructive) {
                records.resetLocalLibraryIndex()
            }
        } message: {
            Text("将清除未识别列表与手动匹配记录。")
        }
        .sheet(item: $editingUnmatched) { file in
            NavigationStack {
                Form {
                    Section("文件信息") {
                        Text(file.fileName)
                        Text(file.relativePath).font(.caption).foregroundStyle(.secondary)
                    }
                    Section("手动匹配") {
                        TextField("影视名称", text: $manualTitle)
                        TextField("TMDB ID（可选）", text: $manualTMDBID)
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif
                    }
                }
                .navigationTitle("手动匹配")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { editingUnmatched = nil }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            records.resolveUnmatchedFile(
                                id: file.id,
                                title: manualTitle,
                                tmdbID: manualTMDBID.isEmpty ? nil : manualTMDBID
                            )
                            editingUnmatched = nil
                        }
                        .disabled(manualTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}
