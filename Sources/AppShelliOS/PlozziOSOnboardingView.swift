#if os(iOS)
import CoreModels
import CoreUI
import FeaturePersonalMedia
import MediaTransportCloudDrive
import MediaTransportLocal
import ProviderFnOS
import SwiftUI

/// iOS/iPadOS first-run onboarding: surfaces cloud drives (Quark / Baidu / 123 / Local / fnOS),
/// built-in Pan search, and a direct Skip entry right at the top, while keeping Emby/Jellyfin/Plex
/// and device-to-device pairing cleanly accessible below.
@MainActor
struct PlozziOSOnboardingView: View {
    @Environment(\.themePalette) private var palette
    let appModel: PlozziOSAppModel
    let onEnterPersonalMedia: (_ openPanSearch: Bool) -> Void
    @State private var addProvider: OnboardingProvider?
    @State private var showReceive = false
    @State private var showAddShare = false
    @State private var showAddNetworkStorage = false
    @State private var directCloudProvider: CloudDriveProvider?
    @State private var showMediaServers = false
    @State private var pendingEnterAfterCloudSheet = false
    @State private var pendingShowAddShareAfterStorage = false

    init(
        appModel: PlozziOSAppModel,
        onEnterPersonalMedia: @escaping (_ openPanSearch: Bool) -> Void = { _ in }
    ) {
        self.appModel = appModel
        self.onEnterPersonalMedia = onEnterPersonalMedia
    }

    var body: some View {
        ZStack {
            AppBackground(palette: palette)
            GeometryReader { geo in
                ScrollView {
                    VStack(spacing: 24) {
                        Spacer(minLength: geo.size.height * (AppReleaseChannel.current.isBeta ? 0.02 : 0.05))
                        header
                        cloudDriveQuickSection
                        skipButton
                        mediaServersDisclosure
                        receiveButton
                        Spacer(minLength: 28)
                    }
                    .frame(maxWidth: 640)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .frame(minHeight: geo.size.height)
                }
            }
        }
        .plozzFullScreenCover(item: $addProvider) { wrapped in
            AddServerView(appModel: appModel, initialProvider: wrapped.kind)
        }
        .plozzFullScreenCover(isPresented: $showReceive) {
            PlozziOSSyncSetupReceiveView(appModel: appModel) { showReceive = false }
        }
        .plozzFullScreenCover(isPresented: $showAddShare) {
            PlozziOSUnifiedAddShareView(appModel: appModel)
        }
        .sheet(item: $directCloudProvider, onDismiss: {
            if pendingEnterAfterCloudSheet {
                pendingEnterAfterCloudSheet = false
                onEnterPersonalMedia(false)
            }
        }) { provider in
            NavigationStack {
                CloudDriveSignInSheet(provider: provider) { _ in
                    pendingEnterAfterCloudSheet = true
                }
            }
        }
        .sheet(isPresented: $showAddNetworkStorage, onDismiss: {
            if pendingShowAddShareAfterStorage {
                pendingShowAddShareAfterStorage = false
                showAddShare = true
                return
            }
            Task {
                async let clouds = CloudDriveAccountStore.shared.accounts()
                async let locals = LocalMediaSourceStore.shared.sources()
                async let fnos = FnOSAccountStore.shared.accounts()
                let (c, l, f) = await (clouds, locals, fnos)
                let hasUserLocalFolder = l.contains { $0.id != "local-inbox" }
                if !c.isEmpty || hasUserLocalFolder || !f.isEmpty {
                    onEnterPersonalMedia(false)
                }
            }
        }) {
            NavigationStack {
                AddNetworkStorageView(
                    onSelectNativeShare: {
                        pendingShowAddShareAfterStorage = true
                        showAddNetworkStorage = false
                    },
                    onSelectNativeServer: {
                        showAddNetworkStorage = false
                        showMediaServers = true
                    }
                )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成") { showAddNetworkStorage = false }
                    }
                }
            }
        }
    }

    private var header: some View {
        VStack(spacing: 12) {
            PlozzBrandArtwork(.neutral)
                .frame(width: 80, height: 80)
            PlozzBrandArtwork(.wordmark)
                .frame(height: 34)
                .foregroundStyle(palette.primaryText)
            Text("网盘直连 · 本地媒体 · 全网搜盘")
                .font(.subheadline)
                .foregroundStyle(palette.secondaryText)
        }
    }

    private var cloudDriveQuickSection: some View {
        VStack(spacing: 10) {
            cloudActionButton(
                title: "夸克网盘",
                subtitle: "一键登录 / 扫码 · 支持转存直看",
                systemImage: "cloud.bolt.fill",
                prominent: true
            ) {
                directCloudProvider = .quarkPan
            }

            cloudActionButton(
                title: "百度网盘",
                subtitle: "网页一键登录 · 免配置直连播放",
                systemImage: "cloud.fill",
                prominent: false
            ) {
                directCloudProvider = .baiduPan
            }

            HStack(spacing: 10) {
                Button {
                    directCloudProvider = .cloud123
                } label: {
                    Label("123 云盘", systemImage: "externaldrive.badge.icloud")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.bordered)
                .tint(palette.primaryText)

                Button {
                    showAddNetworkStorage = true
                } label: {
                    Label("更多网盘 / 本机", systemImage: "folder.badge.plus")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.bordered)
                .tint(palette.primaryText)
            }

            Button {
                onEnterPersonalMedia(true)
            } label: {
                Label("全网搜盘", systemImage: "sparkle.magnifyingglass")
                    .plozzPageActionLabel()
            }
            .plozzPageActionButton(role: .secondary)
            .controlSize(.large)
            .tint(palette.accent)
        }
    }

    private func cloudActionButton(
        title: String,
        subtitle: String,
        systemImage: String,
        prominent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.headline)
                    Text(subtitle)
                        .font(.caption)
                        .opacity(0.8)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .opacity(0.6)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.borderedProminent)
        .tint(prominent ? PersonalMediaButtonTheme.primaryBlue : palette.primaryText.opacity(0.16))
        .foregroundStyle(prominent ? Color.white : palette.primaryText)
    }

    private var skipButton: some View {
        Button {
            onEnterPersonalMedia(false)
        } label: {
            Text("跳过，直接进入")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .foregroundStyle(PersonalMediaButtonTheme.primaryBlue)
    }

    private var mediaServersDisclosure: some View {
        DisclosureGroup(isExpanded: $showMediaServers) {
            ServerProviderChoices { provider in
                if provider == .mediaShare {
                    showAddShare = true
                } else {
                    addProvider = OnboardingProvider(kind: provider)
                }
            }
            .padding(.top, 12)
        } label: {
            Label("媒体服务器与局域网（Emby / Jellyfin / Plex / SMB）", systemImage: "server.rack")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(palette.primaryText)
        }
        .tint(palette.secondaryText)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(palette.primaryText.opacity(0.06), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var receiveButton: some View {
        Button {
            showReceive = true
        } label: {
            Label("从其他设备迁移设置", systemImage: "qrcode")
                .font(.footnote.weight(.medium))
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.secondaryText)
    }
}

/// Identifiable wrapper so a chosen provider can drive `.fullScreenCover(item:)`.
private struct OnboardingProvider: Identifiable {
    let kind: ProviderKind
    var id: String { kind.rawValue }
}
#endif
