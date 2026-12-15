#if os(iOS)
import CoreModels
import CoreUI
import FeaturePersonalMedia
import MediaTransportCloudDrive
import MediaTransportLocal
import ProviderFnOS
import SwiftUI

/// iOS/iPadOS first-run onboarding — preserves Plozz's clean native provider
/// list look while adding Cloud Drives (Quark / Baidu / 123 / Local / fnOS)
/// alongside Emby / Jellyfin / Plex / MediaShare.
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
    @State private var pendingEnterAfterCloudSheet = false
    @State private var pendingShowAddShareAfterStorage = false
    @State private var baselineStorageCountBeforeSheet: Int?
    @State private var storagePresentationToken: UUID = UUID()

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
                    VStack(spacing: 28) {
                        Spacer(minLength: geo.size.height * (AppReleaseChannel.current.isBeta ? 0.02 : 0.06))
                        header
                        cloudProviderChoices
                        providerList
                        actionFooter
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
                if provider == .quarkPan {
                    QuarkPanSignInSheet { _ in
                        pendingEnterAfterCloudSheet = true
                    }
                } else {
                    CloudDriveSignInSheet(provider: provider) { _ in
                        pendingEnterAfterCloudSheet = true
                    }
                }
            }
        }
        .sheet(isPresented: $showAddNetworkStorage, onDismiss: {
            if pendingShowAddShareAfterStorage {
                pendingShowAddShareAfterStorage = false
                showAddShare = true
                return
            }
            let expectedToken = storagePresentationToken
            let baseline = baselineStorageCountBeforeSheet
            Task { @MainActor in
                async let clouds = CloudDriveAccountStore.shared.accounts()
                async let locals = LocalMediaSourceStore.shared.sources()
                async let fnos = FnOSAccountStore.shared.accounts()
                let (c, l, f) = await (clouds, locals, fnos)
                let userLocalCount = l.filter { $0.id != "local-inbox" }.count
                let totalNow = c.count + userLocalCount + f.count
                guard !showAddNetworkStorage,
                      storagePresentationToken == expectedToken,
                      let baseline,
                      totalNow > baseline else {
                    return
                }
                onEnterPersonalMedia(false)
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
        VStack(spacing: 14) {
            PlozzBrandArtwork(.neutral)
                .frame(width: 88, height: 88)
            PlozzBrandArtwork(.wordmark)
                .frame(height: 38)
                .foregroundStyle(palette.primaryText)
            Text("Free forever and open source.")
                .font(.subheadline)
                .foregroundStyle(palette.secondaryText)
        }
    }

    private var cloudProviderChoices: some View {
        SettingsSectionGroup {
            cloudRow(title: "夸克网盘", systemImage: "cloud.bolt.fill", tint: .blue) {
                directCloudProvider = .quarkPan
            }
            cloudRow(title: "百度网盘", systemImage: "cloud.fill", tint: .cyan) {
                directCloudProvider = .baiduPan
            }
            cloudRow(title: "123 云盘", systemImage: "externaldrive.badge.icloud", tint: .indigo) {
                directCloudProvider = .cloud123
            }
            cloudRow(title: "更多网盘 / 本机 / 飞牛", systemImage: "folder.badge.plus", tint: .teal) {
                storagePresentationToken = UUID()
                let token = storagePresentationToken
                Task { @MainActor in
                    async let clouds = CloudDriveAccountStore.shared.accounts()
                    async let locals = LocalMediaSourceStore.shared.sources()
                    async let fnos = FnOSAccountStore.shared.accounts()
                    let (c, l, f) = await (clouds, locals, fnos)
                    guard storagePresentationToken == token else { return }
                    baselineStorageCountBeforeSheet = c.count + l.filter { $0.id != "local-inbox" }.count + f.count
                    showAddNetworkStorage = true
                }
            }
        }
    }

    private func cloudRow(
        title: String,
        systemImage: String,
        tint: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.opacity(0.16))
                    .frame(width: 40, height: 40)
                    .overlay {
                        Image(systemName: systemImage)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(tint)
                    }
                Text(verbatim: title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
        }
    }

    private var providerList: some View {
        ServerProviderChoices { provider in
            if provider == .mediaShare {
                showAddShare = true
            } else {
                addProvider = OnboardingProvider(kind: provider)
            }
        }
    }

    private var actionFooter: some View {
        VStack(spacing: 12) {
            Button {
                showReceive = true
            } label: {
                Label("Set Up from Another Device", systemImage: "qrcode")
                    .plozzPageActionLabel()
            }
            .plozzPageActionButton(role: .secondary)
            .controlSize(.large)
            .tint(palette.accent)

            Button {
                onEnterPersonalMedia(false)
            } label: {
                Text("跳过，先进入首页")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.secondaryText)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
        }
    }
}

/// Identifiable wrapper so a chosen provider can drive `.fullScreenCover(item:)`.
private struct OnboardingProvider: Identifiable {
    let kind: ProviderKind
    var id: String { kind.rawValue }
}
#endif
