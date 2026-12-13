import Foundation
import SwiftUI

// MARK: - N067: DanmakuQuickPanelView

/// Compact SwiftUI floating control drawer for live player danmaku controls:
/// speed, display area, opacity, burst folding, spoiler shield, style presets,
/// time offset nudges, mini heatmap scrubber, search, and local comment composition.
@MainActor
public struct DanmakuQuickPanelView: View {
    @ObservedObject private var store: DanmakuSettingsStore
    public let heatmap: DanmakuHeatmapData
    public let currentTime: TimeInterval
    public let mediaKey: String?
    public let comments: [DanmakuComment]
    public let onSeek: ((TimeInterval) -> Void)?
    public let onLocalCommentAdded: ((DanmakuComment) -> Void)?
    public let onDismiss: (() -> Void)?

    @State private var searchQuery: String = ""
    @State private var composeText: String = ""
    @State private var activeTab: PanelTab = .controls
    @State private var cachedSearchIndex: DanmakuSearchIndex = .empty
    @State private var cachedIndexCount: Int = -1
    @State private var cachedFirstID: String?

    private enum PanelTab: String, CaseIterable, Identifiable {
        case controls = "调节"
        case search = "搜索"
        case compose = "发弹幕"

        var id: String { rawValue }
    }

    public init(
        store: DanmakuSettingsStore? = nil,
        heatmap: DanmakuHeatmapData = .empty,
        currentTime: TimeInterval = 0,
        mediaKey: String? = nil,
        comments: [DanmakuComment] = [],
        onSeek: ((TimeInterval) -> Void)? = nil,
        onLocalCommentAdded: ((DanmakuComment) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.store = store ?? .shared
        self.heatmap = heatmap
        self.currentTime = currentTime
        self.mediaKey = mediaKey
        self.comments = comments
        self.onSeek = onSeek
        self.onLocalCommentAdded = onLocalCommentAdded
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            tabStrip
            ScrollView {
                tabContent
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .frame(maxWidth: 380)
    }

    // MARK: - Split Subviews

    private var headerBar: some View {
        HStack {
            Text("弹幕面板")
                .font(.headline)
            Spacer()
            Toggle("", isOn: $store.settings.isOverlayActive)
                .labelsHidden()
            if let onDismiss {
                Button("完成") {
                    onDismiss()
                }
                .font(.subheadline.weight(.semibold))
            }
        }
    }

    private var tabStrip: some View {
        Picker("面板", selection: $activeTab) {
            ForEach(PanelTab.allCases) { tab in
                Text(tab.rawValue).tag(tab)
            }
        }
        .pickerStyle(.segmented)
    }

    @ViewBuilder
    private var tabContent: some View {
        switch activeTab {
        case .controls:
            controlsTab
        case .search:
            searchTab
        case .compose:
            composeTab
        }
    }

    private var controlsTab: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !heatmap.buckets.isEmpty {
                heatmapCard
            }
            presetRow
            togglesCard
            metricsCard
            offsetCard
        }
    }

    private var heatmapCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("高能热力")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            DanmakuHeatmapBarView(
                heatmap: heatmap,
                currentTime: currentTime,
                onSeek: onSeek
            )
        }
    }

    private var presetRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(DanmakuStylePreset.builtInPresets) { preset in
                    let isSelected = store.settings.stylePresetID == preset.id
                    Button {
                        store.applyStylePreset(preset)
                    } label: {
                        Text(preset.name)
                            .font(.caption.weight(isSelected ? .bold : .medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.14),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var togglesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("折叠刷屏（×N）", isOn: $store.settings.foldRepeatedBursts)
                .font(.subheadline)
            Toggle("防剧透护盾", isOn: $store.settings.enableSpoilerShield)
                .font(.subheadline)
            Toggle("避让字幕区", isOn: $store.settings.reserveSubtitleSafeZone)
                .font(.subheadline)
        }
    }

    private var metricsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if os(iOS)
            quickSlider(
                title: "不透明度",
                label: "\(Int((store.settings.opacity * 100).rounded()))%",
                value: $store.settings.opacity,
                range: 0.1...1.0,
                step: 0.05
            )
            quickSlider(
                title: "速度",
                label: String(format: "%.1fx", store.settings.speedMultiplier),
                value: $store.settings.speedMultiplier,
                range: 0.4...4.0,
                step: 0.1
            )
            quickSlider(
                title: "区域",
                label: "\(Int((store.settings.displayAreaRatio * 100).rounded()))%",
                value: $store.settings.displayAreaRatio,
                range: 0.1...1.0,
                step: 0.05
            )
            #else
            tvOSStepRow(title: "不透明度", label: "\(Int((store.settings.opacity * 100).rounded()))%") {
                store.settings.opacity = max(0.1, store.settings.opacity - 0.1)
            } onPlus: {
                store.settings.opacity = min(1.0, store.settings.opacity + 0.1)
            }
            tvOSStepRow(title: "速度", label: String(format: "%.1fx", store.settings.speedMultiplier)) {
                store.settings.speedMultiplier = max(0.4, store.settings.speedMultiplier - 0.2)
            } onPlus: {
                store.settings.speedMultiplier = min(3.0, store.settings.speedMultiplier + 0.2)
            }
            tvOSStepRow(title: "区域", label: "\(Int((store.settings.displayAreaRatio * 100).rounded()))%") {
                store.settings.displayAreaRatio = max(0.25, store.settings.displayAreaRatio - 0.25)
            } onPlus: {
                store.settings.displayAreaRatio = min(1.0, store.settings.displayAreaRatio + 0.25)
            }
            #endif
        }
    }

    private var offsetCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("时间轴偏移")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(format: "%+.1fs", store.settings.timeOffsetSeconds))
                    .font(.caption.monospacedDigit())
            }
            HStack(spacing: 6) {
                offsetButton("-1s", delta: -1.0)
                offsetButton("-0.5s", delta: -0.5)
                Button("归零") {
                    updateOffset(0.0)
                }
                .font(.caption)
                .buttonStyle(.bordered)
                offsetButton("+0.5s", delta: 0.5)
                offsetButton("+1s", delta: 1.0)
            }
        }
    }

    private var searchTab: some View {
        let hits = searchQuery.isEmpty ? [] : cachedSearchIndex.search(searchQuery, limit: 30)
        return VStack(alignment: .leading, spacing: 8) {
            TextField("搜索已加载弹幕", text: $searchQuery)
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .autocorrectionDisabled()
            if hits.isEmpty {
                Text(searchQuery.isEmpty ? "输入关键词跳转对应时刻" : "无匹配弹幕")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(hits) { hit in
                    Button {
                        onSeek?(hit.timeSeconds)
                    } label: {
                        HStack {
                            Text(Self.formatTime(hit.timeSeconds))
                                .font(.caption.monospacedDigit().weight(.semibold))
                            Text(hit.matchedText)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .onAppear {
            refreshSearchIndexIfNeeded()
        }
        .onChange(of: comments.count) { _, _ in
            refreshSearchIndexIfNeeded()
        }
    }

    private var composeTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("当前时刻 \(Self.formatTime(currentTime))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            TextField("添加本地弹幕标记", text: $composeText)
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
            Button("发送本地弹幕") {
                submitLocalComment()
            }
            .buttonStyle(.borderedProminent)
            .tint(.blue)
            .foregroundStyle(.white)
            .disabled(composeText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func refreshSearchIndexIfNeeded() {
        let firstID = comments.first?.id
        if cachedIndexCount == comments.count && cachedFirstID == firstID {
            return
        }
        cachedIndexCount = comments.count
        cachedFirstID = firstID
        cachedSearchIndex = DanmakuSearchIndex(comments: comments)
    }

    // MARK: - Controls Helpers

    #if os(iOS)
    private func quickSlider(
        title: String,
        label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(label).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, step: step)
        }
    }
    #else
    private func tvOSStepRow(
        title: String,
        label: String,
        onMinus: @escaping @MainActor () -> Void,
        onPlus: @escaping @MainActor () -> Void
    ) -> some View {
        HStack {
            Text(title).font(.caption)
            Spacer()
            Button("-") { onMinus() }
            Text(label).font(.caption.monospacedDigit()).frame(minWidth: 44)
            Button("+") { onPlus() }
        }
    }
    #endif

    private func offsetButton(_ label: String, delta: TimeInterval) -> some View {
        Button(label) {
            updateOffset(store.settings.timeOffsetSeconds + delta)
        }
        .font(.caption)
        .buttonStyle(.bordered)
    }

    private func updateOffset(_ newOffset: TimeInterval) {
        let clamped = max(-3600.0, min(3600.0, (newOffset * 10.0).rounded() / 10.0))
        store.settings.timeOffsetSeconds = clamped
        if let mediaKey, !mediaKey.isEmpty {
            DanmakuOffsetMemoryStore.shared.setEpisodeOffset(clamped, for: mediaKey)
        }
    }

    private func submitLocalComment() {
        let key = mediaKey ?? "default"
        guard let created = DanmakuLocalComposer.shared.addComment(
            mediaKey: key,
            text: composeText,
            at: currentTime
        ) else { return }
        composeText = ""
        onLocalCommentAdded?(created)
    }

    private static func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
