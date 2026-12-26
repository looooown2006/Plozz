import Foundation
import SwiftUI
import CoreUI

// MARK: - N073: PlaybackPresetProfileStore

/// Content-oriented playback preset category (N073).
public enum PlaybackPresetKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case movie = "电影"
    case anime = "番剧"
    case documentary = "纪录片"
    case course = "课程"
    case podcast = "播客"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .movie: return "film"
        case .anime: return "sparkles.tv"
        case .documentary: return "globe.asia.australia"
        case .course: return "graduationcap"
        case .podcast: return "headphones"
        }
    }
}

/// Complete playback profile bundling speed, danmaku, skip, picture, and audio defaults (N073).
public struct PlaybackPresetProfile: Codable, Hashable, Identifiable, Sendable {
    public var id: String { kind.rawValue }
    public let kind: PlaybackPresetKind
    public var playbackSpeed: Double
    public var enableDanmaku: Bool
    public var skipSegmentStyle: SkipSegmentStyle
    public var picturePreset: VideoPicturePreset
    public var volumeBoost: VolumeBoostLevel
    public var autoContinueNext: Bool

    public init(
        kind: PlaybackPresetKind,
        playbackSpeed: Double = 1.0,
        enableDanmaku: Bool = false,
        skipSegmentStyle: SkipSegmentStyle = .promptButton,
        picturePreset: VideoPicturePreset = .standard,
        volumeBoost: VolumeBoostLevel = .off,
        autoContinueNext: Bool = true
    ) {
        self.kind = kind
        self.playbackSpeed = playbackSpeed
        self.enableDanmaku = enableDanmaku
        self.skipSegmentStyle = skipSegmentStyle
        self.picturePreset = picturePreset
        self.volumeBoost = volumeBoost
        self.autoContinueNext = autoContinueNext
    }

    public static var defaults: [PlaybackPresetKind: PlaybackPresetProfile] {
        [
            .movie: PlaybackPresetProfile(kind: .movie, playbackSpeed: 1.0, enableDanmaku: false, skipSegmentStyle: .promptButton, picturePreset: .cinema, volumeBoost: .off, autoContinueNext: false),
            .anime: PlaybackPresetProfile(kind: .anime, playbackSpeed: 1.0, enableDanmaku: true, skipSegmentStyle: .automatic, picturePreset: .vivid, volumeBoost: .off, autoContinueNext: true),
            .documentary: PlaybackPresetProfile(kind: .documentary, playbackSpeed: 1.25, enableDanmaku: false, skipSegmentStyle: .promptButton, picturePreset: .standard, volumeBoost: .off, autoContinueNext: true),
            .course: PlaybackPresetProfile(kind: .course, playbackSpeed: 1.5, enableDanmaku: false, skipSegmentStyle: .off, picturePreset: .standard, volumeBoost: .boost150, autoContinueNext: true),
            .podcast: PlaybackPresetProfile(kind: .podcast, playbackSpeed: 1.25, enableDanmaku: false, skipSegmentStyle: .off, picturePreset: .night, volumeBoost: .boost150, autoContinueNext: true)
        ]
    }
}

/// Stores and applies per-content-type playback presets (N073).
@MainActor
public final class PlaybackPresetProfileStore: ObservableObject {
    public static let shared = PlaybackPresetProfileStore()

    @Published public private(set) var profiles: [PlaybackPresetKind: PlaybackPresetProfile]
    @Published public var activePresetKind: PlaybackPresetKind = .movie

    private let defaults: UserDefaults
    private let persistence: PersonalMediaPersistenceActor
    private let fileURL: URL?
    private let storageKey = "plozz.pm.playback_presets.v1"

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.fileURL = storageDirectory.appendingPathComponent("playback_presets.json")
        } else if defaults === UserDefaults.standard {
            self.fileURL = PersonalMediaPersistenceActor.defaultStorageDirectory()
                .appendingPathComponent("playback_presets.json")
        } else {
            self.fileURL = nil
        }

        let loaded: [PlaybackPresetKind: PlaybackPresetProfile]? = PersonalMediaPersistenceActor.loadInitial(
            fileURL: self.fileURL,
            legacyData: defaults.data(forKey: storageKey)
        )
        var merged = PlaybackPresetProfile.defaults
        if let loaded {
            for (kind, profile) in loaded {
                merged[kind] = profile
            }
        }
        self.profiles = merged
    }

    public func profile(for kind: PlaybackPresetKind) -> PlaybackPresetProfile {
        profiles[kind] ?? PlaybackPresetProfile.defaults[kind] ?? PlaybackPresetProfile(kind: kind)
    }

    public func update(_ profile: PlaybackPresetProfile) {
        profiles[profile.kind] = profile
        persist()
    }

    /// Applies the chosen preset to preferences & picture adjustments store.
    @discardableResult
    public func apply(
        _ kind: PlaybackPresetKind,
        to prefs: PersonalMediaPreferencesStore = .shared,
        pictureStore: VideoPictureAdjustmentsStore = .shared
    ) -> PlaybackPresetProfile {
        activePresetKind = kind
        let chosen = profile(for: kind)
        prefs.playback.defaultPlaybackSpeed = chosen.playbackSpeed
        prefs.playback.skipSegmentStyle = chosen.skipSegmentStyle
        prefs.playback.volumeBoost = chosen.volumeBoost
        prefs.playback.autoContinueNextEpisode = chosen.autoContinueNext
        pictureStore.applyPreset(chosen.picturePreset)
        return chosen
    }

    public func resetDefaults() {
        profiles = PlaybackPresetProfile.defaults
        persist()
    }

    private func persist() {
        let snapshot = profiles
        let key = storageKey
        let targetURL = fileURL
        let actor = persistence
        if let targetURL {
            Task { await actor.scheduleSave(snapshot, key: key, fileURL: targetURL, onEncoded: nil) }
        } else {
            Task { [weak self] in
                await actor.scheduleSave(snapshot, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in self?.defaults.set(data, forKey: key) }
                }
            }
        }
    }
}

// MARK: - N074: VideoPictureAdjustments

/// Named color & tone presets for real-time video picture tuning (N074).
public enum VideoPicturePreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard = "标准"
    case cinema = "影院"
    case vivid = "鲜艳"
    case night = "夜间护眼"
    case custom = "自定义"

    public var id: String { rawValue }
}

/// Real-time picture adjustments applied over the video canvas (N074).
public struct VideoPictureAdjustments: Codable, Equatable, Hashable, Sendable {
    public var brightness: Double = 0.0   // -0.35 ... 0.35
    public var contrast: Double = 1.0     // 0.6 ... 1.5
    public var saturation: Double = 1.0   // 0.0 ... 1.8
    public var gamma: Double = 1.0        // 0.6 ... 1.5
    public var warmth: Double = 0.0       // -1.0 (cool) ... 1.0 (warm)
    public var preset: VideoPicturePreset = .standard

    public init(
        brightness: Double = 0.0,
        contrast: Double = 1.0,
        saturation: Double = 1.0,
        gamma: Double = 1.0,
        warmth: Double = 0.0,
        preset: VideoPicturePreset = .standard
    ) {
        self.brightness = Self.clamp(brightness, min: -0.35, max: 0.35)
        self.contrast = Self.clamp(contrast, min: 0.6, max: 1.5)
        self.saturation = Self.clamp(saturation, min: 0.0, max: 1.8)
        self.gamma = Self.clamp(gamma, min: 0.6, max: 1.5)
        self.warmth = Self.clamp(warmth, min: -1.0, max: 1.0)
        self.preset = preset
    }

    public var isNeutral: Bool {
        abs(brightness) < 0.005
            && abs(contrast - 1.0) < 0.005
            && abs(saturation - 1.0) < 0.005
            && abs(gamma - 1.0) < 0.005
            && abs(warmth) < 0.005
    }

    public static func forPreset(_ preset: VideoPicturePreset) -> VideoPictureAdjustments {
        switch preset {
        case .standard, .custom:
            return VideoPictureAdjustments(preset: preset)
        case .cinema:
            return VideoPictureAdjustments(brightness: -0.04, contrast: 1.12, saturation: 0.96, gamma: 1.08, warmth: 0.12, preset: .cinema)
        case .vivid:
            return VideoPictureAdjustments(brightness: 0.03, contrast: 1.16, saturation: 1.28, gamma: 0.96, warmth: 0.04, preset: .vivid)
        case .night:
            return VideoPictureAdjustments(brightness: -0.10, contrast: 0.94, saturation: 0.88, gamma: 1.12, warmth: 0.32, preset: .night)
        }
    }

    private static func clamp(_ value: Double, min lo: Double, max hi: Double) -> Double {
        guard value.isFinite else { return lo }
        return Swift.max(lo, Swift.min(hi, value))
    }
}

@MainActor
public final class VideoPictureAdjustmentsStore: ObservableObject {
    public static let shared = VideoPictureAdjustmentsStore()

    @Published public var adjustments: VideoPictureAdjustments {
        didSet {
            guard !isBootstrapping, adjustments != oldValue else { return }
            persist()
        }
    }

    private var isBootstrapping = true
    private let defaults: UserDefaults
    private let persistence: PersonalMediaPersistenceActor
    private let fileURL: URL?
    private let storageKey = "plozz.pm.picture_adjustments.v1"

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.fileURL = storageDirectory.appendingPathComponent("picture_adjustments.json")
        } else if defaults === UserDefaults.standard {
            self.fileURL = PersonalMediaPersistenceActor.defaultStorageDirectory()
                .appendingPathComponent("picture_adjustments.json")
        } else {
            self.fileURL = nil
        }
        self.adjustments = PersonalMediaPersistenceActor.loadInitial(
            fileURL: self.fileURL,
            legacyData: defaults.data(forKey: storageKey)
        ) ?? VideoPictureAdjustments()
        self.isBootstrapping = false
    }

    public func applyPreset(_ preset: VideoPicturePreset) {
        adjustments = VideoPictureAdjustments.forPreset(preset)
    }

    public func reset() {
        adjustments = VideoPictureAdjustments()
    }

    private func persist() {
        let snapshot = adjustments
        let key = storageKey
        let targetURL = fileURL
        let actor = persistence
        if let targetURL {
            Task { await actor.scheduleSave(snapshot, key: key, fileURL: targetURL, onEncoded: nil) }
        } else {
            Task { [weak self] in
                await actor.scheduleSave(snapshot, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in self?.defaults.set(data, forKey: key) }
                }
            }
        }
    }
}

/// Compact picture adjustments control strip (N074) usable in player sheets or settings.
public struct VideoPictureAdjustmentsStrip: View {
    @Environment(\.themePalette) private var palette
    @ObservedObject private var store: VideoPictureAdjustmentsStore

    public init(store: VideoPictureAdjustmentsStore = .shared) {
        self.store = store
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            presetPickerRow
            adjustmentControls
            if !store.adjustments.isNeutral {
                Button("恢复默认画面", role: .destructive) {
                    store.reset()
                }
                .font(.caption)
            }
        }
    }

    private var presetPickerRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(VideoPicturePreset.allCases.filter { $0 != .custom }) { preset in
                    let isSelected = store.adjustments.preset == preset
                    Button {
                        store.applyPreset(preset)
                    } label: {
                        Text(preset.rawValue)
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                isSelected ? palette.accent : palette.fill,
                                in: Capsule()
                            )
                            .foregroundStyle(isSelected ? palette.onAccent : palette.primaryText)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var adjustmentControls: some View {
        VStack(spacing: 8) {
            pictureControlRow(
                label: "亮度",
                valueText: String(format: "%+.0f%%", store.adjustments.brightness * 100),
                value: Binding(
                    get: { store.adjustments.brightness },
                    set: { store.adjustments.brightness = $0; store.adjustments.preset = .custom }
                ),
                range: -0.35...0.35,
                step: 0.05
            )
            pictureControlRow(
                label: "对比度",
                valueText: String(format: "%.0f%%", store.adjustments.contrast * 100),
                value: Binding(
                    get: { store.adjustments.contrast },
                    set: { store.adjustments.contrast = $0; store.adjustments.preset = .custom }
                ),
                range: 0.6...1.5,
                step: 0.05
            )
            pictureControlRow(
                label: "饱和度",
                valueText: String(format: "%.0f%%", store.adjustments.saturation * 100),
                value: Binding(
                    get: { store.adjustments.saturation },
                    set: { store.adjustments.saturation = $0; store.adjustments.preset = .custom }
                ),
                range: 0.0...1.8,
                step: 0.05
            )
            pictureControlRow(
                label: "伽马",
                valueText: String(format: "%.2f", store.adjustments.gamma),
                value: Binding(
                    get: { store.adjustments.gamma },
                    set: { store.adjustments.gamma = $0; store.adjustments.preset = .custom }
                ),
                range: 0.6...1.5,
                step: 0.05
            )
            pictureControlRow(
                label: "色温",
                valueText: String(format: "%+.0f", store.adjustments.warmth * 100),
                value: Binding(
                    get: { store.adjustments.warmth },
                    set: { store.adjustments.warmth = $0; store.adjustments.preset = .custom }
                ),
                range: -1.0...1.0,
                step: 0.1
            )
        }
    }

    private func pictureControlRow(
        label: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.caption)
                Spacer()
                Text(valueText).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            #if !os(tvOS)
            Slider(value: value, in: range, step: step)
            #else
            HStack(spacing: 8) {
                Button("-") { value.wrappedValue = max(range.lowerBound, value.wrappedValue - step) }
                Button("+") { value.wrappedValue = min(range.upperBound, value.wrappedValue + step) }
            }
            #endif
        }
    }
}

// MARK: - N075: SubtitleAppearanceStudio

public enum SubtitleFontWeightOption: String, Codable, CaseIterable, Identifiable, Sendable {
    case regular = "常规"
    case medium = "中等"
    case semibold = "半粗"
    case bold = "粗体"

    public var id: String { rawValue }

    public var fontWeight: Font.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }
}

public enum SubtitleColorOption: String, Codable, CaseIterable, Identifiable, Sendable {
    case white = "纯白"
    case yellow = "暖黄"
    case cyan = "青蓝"
    case mint = "薄荷"

    public var id: String { rawValue }

    public var swiftUIColor: Color {
        switch self {
        case .white: return .white
        case .yellow: return .yellow
        case .cyan: return .cyan
        case .mint: return .mint
        }
    }
}

/// Customizable external subtitle visual styling (N075).
public struct SubtitleAppearanceConfig: Codable, Equatable, Hashable, Sendable {
    public var fontSize: Double = 18.0
    public var fontWeight: SubtitleFontWeightOption = .semibold
    public var textColor: SubtitleColorOption = .white
    public var backgroundOpacity: Double = 0.65
    public var outlineEnabled: Bool = true
    public var bottomOffset: Double = 58.0

    public init(
        fontSize: Double = 18.0,
        fontWeight: SubtitleFontWeightOption = .semibold,
        textColor: SubtitleColorOption = .white,
        backgroundOpacity: Double = 0.65,
        outlineEnabled: Bool = true,
        bottomOffset: Double = 58.0
    ) {
        self.fontSize = max(12, min(42, fontSize.isFinite ? fontSize : 18))
        self.fontWeight = fontWeight
        self.textColor = textColor
        self.backgroundOpacity = max(0, min(1, backgroundOpacity.isFinite ? backgroundOpacity : 0.65))
        self.outlineEnabled = outlineEnabled
        self.bottomOffset = max(12, min(180, bottomOffset.isFinite ? bottomOffset : 58))
    }
}

@MainActor
public final class SubtitleAppearanceStudio: ObservableObject {
    public static let shared = SubtitleAppearanceStudio()

    @Published public var config: SubtitleAppearanceConfig {
        didSet {
            guard !isBootstrapping, config != oldValue else { return }
            persist()
        }
    }

    private var isBootstrapping = true
    private let defaults: UserDefaults
    private let persistence: PersonalMediaPersistenceActor
    private let fileURL: URL?
    private let storageKey = "plozz.pm.subtitle_appearance.v1"

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.fileURL = storageDirectory.appendingPathComponent("subtitle_appearance.json")
        } else if defaults === UserDefaults.standard {
            self.fileURL = PersonalMediaPersistenceActor.defaultStorageDirectory()
                .appendingPathComponent("subtitle_appearance.json")
        } else {
            self.fileURL = nil
        }
        self.config = PersonalMediaPersistenceActor.loadInitial(
            fileURL: self.fileURL,
            legacyData: defaults.data(forKey: storageKey)
        ) ?? SubtitleAppearanceConfig()
        self.isBootstrapping = false
    }

    public func reset() {
        config = SubtitleAppearanceConfig()
    }

    private func persist() {
        let snapshot = config
        let key = storageKey
        let targetURL = fileURL
        let actor = persistence
        if let targetURL {
            Task { await actor.scheduleSave(snapshot, key: key, fileURL: targetURL, onEncoded: nil) }
        } else {
            Task { [weak self] in
                await actor.scheduleSave(snapshot, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in self?.defaults.set(data, forKey: key) }
                }
            }
        }
    }
}

/// Interactive Subtitle Appearance Studio with live preview (N075).
public struct SubtitleAppearanceStudioView: View {
    @ObservedObject private var studio: SubtitleAppearanceStudio

    public init(studio: SubtitleAppearanceStudio = .shared) {
        self.studio = studio
    }

    public var body: some View {
        Form {
            previewSection
            typographySection
            backgroundAndPositionSection
            Section {
                Button("恢复默认样式", role: .destructive) {
                    studio.reset()
                }
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .navigationTitle("字幕样式")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var previewSection: some View {
        Section("实时预览") {
            ZStack(alignment: .bottom) {
                LinearGradient(
                    colors: [.black.opacity(0.85), .indigo.opacity(0.45), .black.opacity(0.9)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .frame(height: 120)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                Text("这是一句双语字幕预览\nSubtitle Appearance Preview")
                    .font(.system(size: studio.config.fontSize, weight: studio.config.fontWeight.fontWeight))
                    .foregroundStyle(studio.config.textColor.swiftUIColor)
                    .multilineTextAlignment(.center)
                    .shadow(
                        color: studio.config.outlineEnabled ? .black.opacity(0.9) : .clear,
                        radius: studio.config.outlineEnabled ? 2 : 0,
                        x: 0,
                        y: 1
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        Color.black.opacity(studio.config.backgroundOpacity),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .padding(.bottom, min(32, studio.config.bottomOffset * 0.25))
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        }
    }

    private var typographySection: some View {
        Section("字体与配色") {
            HStack {
                Text("字号")
                Spacer()
                Text("\(Int(studio.config.fontSize)) pt").foregroundStyle(.secondary).monospacedDigit()
            }
            #if !os(tvOS)
            Slider(value: $studio.config.fontSize, in: 12...36, step: 1)
            #endif

            Picker("字重", selection: $studio.config.fontWeight) {
                ForEach(SubtitleFontWeightOption.allCases) { opt in
                    Text(opt.rawValue).tag(opt)
                }
            }

            Picker("颜色", selection: $studio.config.textColor) {
                ForEach(SubtitleColorOption.allCases) { opt in
                    Text(opt.rawValue).tag(opt)
                }
            }

            Toggle("文字描边阴影", isOn: $studio.config.outlineEnabled)
        }
    }

    private var backgroundAndPositionSection: some View {
        Section("背景与位置") {
            HStack {
                Text("背景不透明度")
                Spacer()
                Text("\(Int(studio.config.backgroundOpacity * 100))%").foregroundStyle(.secondary).monospacedDigit()
            }
            #if !os(tvOS)
            Slider(value: $studio.config.backgroundOpacity, in: 0...1, step: 0.05)
            #endif

            HStack {
                Text("底部边距")
                Spacer()
                Text("\(Int(studio.config.bottomOffset)) pt").foregroundStyle(.secondary).monospacedDigit()
            }
            #if !os(tvOS)
            Slider(value: $studio.config.bottomOffset, in: 16...140, step: 4)
            #endif
        }
    }
}

// MARK: - N076: GestureCustomizationConfig

/// Fine-grained player gesture settings (N076).
public struct GestureCustomizationConfig: Codable, Equatable, Hashable, Sendable {
    public var doubleTapSeekSeconds: Int = 10
    public var edgeSwipeSensitivity: Double = 1.0  // 0.5 ... 2.0
    public var longPressHoldSpeed: Double = 2.0    // 1.5 ... 4.0
    public var holdToLockEnabled: Bool = false
    public var verticalSwipeBrightnessEnabled: Bool = true
    public var verticalSwipeVolumeEnabled: Bool = true

    public init(
        doubleTapSeekSeconds: Int = 10,
        edgeSwipeSensitivity: Double = 1.0,
        longPressHoldSpeed: Double = 2.0,
        holdToLockEnabled: Bool = false,
        verticalSwipeBrightnessEnabled: Bool = true,
        verticalSwipeVolumeEnabled: Bool = true
    ) {
        self.doubleTapSeekSeconds = max(5, min(90, doubleTapSeekSeconds))
        self.edgeSwipeSensitivity = max(0.5, min(2.0, edgeSwipeSensitivity.isFinite ? edgeSwipeSensitivity : 1.0))
        self.longPressHoldSpeed = max(1.5, min(4.0, longPressHoldSpeed.isFinite ? longPressHoldSpeed : 2.0))
        self.holdToLockEnabled = holdToLockEnabled
        self.verticalSwipeBrightnessEnabled = verticalSwipeBrightnessEnabled
        self.verticalSwipeVolumeEnabled = verticalSwipeVolumeEnabled
    }
}

@MainActor
public final class GestureCustomizationStore: ObservableObject {
    public static let shared = GestureCustomizationStore()

    @Published public var config: GestureCustomizationConfig {
        didSet {
            guard !isBootstrapping, config != oldValue else { return }
            persist()
        }
    }

    private var isBootstrapping = true
    private let defaults: UserDefaults
    private let persistence: PersonalMediaPersistenceActor
    private let fileURL: URL?
    private let storageKey = "plozz.pm.gesture_config.v1"

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.fileURL = storageDirectory.appendingPathComponent("gesture_config.json")
        } else if defaults === UserDefaults.standard {
            self.fileURL = PersonalMediaPersistenceActor.defaultStorageDirectory()
                .appendingPathComponent("gesture_config.json")
        } else {
            self.fileURL = nil
        }
        self.config = PersonalMediaPersistenceActor.loadInitial(
            fileURL: self.fileURL,
            legacyData: defaults.data(forKey: storageKey)
        ) ?? GestureCustomizationConfig()
        self.isBootstrapping = false
    }

    private func persist() {
        let snapshot = config
        let key = storageKey
        let targetURL = fileURL
        let actor = persistence
        if let targetURL {
            Task { await actor.scheduleSave(snapshot, key: key, fileURL: targetURL, onEncoded: nil) }
        } else {
            Task { [weak self] in
                await actor.scheduleSave(snapshot, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in self?.defaults.set(data, forKey: key) }
                }
            }
        }
    }
}

// MARK: - N077: ChapterScrubberModel

public enum ChapterTimelineMarkerKind: String, Codable, Hashable, Sendable {
    case chapter
    case intro
    case outro
    case danmakuPeak
    case note
}

public struct ChapterTimelineMarker: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let startSeconds: TimeInterval
    public let endSeconds: TimeInterval?
    public let kind: ChapterTimelineMarkerKind

    public init(
        id: String = UUID().uuidString,
        title: String,
        startSeconds: TimeInterval,
        endSeconds: TimeInterval? = nil,
        kind: ChapterTimelineMarkerKind
    ) {
        self.id = id
        self.title = title
        let safeStart = startSeconds.isFinite ? max(0, startSeconds) : 0
        self.startSeconds = safeStart
        self.endSeconds = endSeconds.flatMap { $0.isFinite ? max(safeStart, $0) : nil }
        self.kind = kind
    }

    public var color: Color {
        switch kind {
        case .chapter: return .white
        case .intro: return .cyan
        case .outro: return .orange
        case .danmakuPeak: return .pink
        case .note: return .yellow
        }
    }
}

/// Unified timeline scrubber combining chapters, intro/outro spans, danmaku peaks, and video notes (N077).
public struct ChapterScrubberModel: Equatable, Sendable {
    public let duration: TimeInterval
    public let markers: [ChapterTimelineMarker]

    public init(
        duration: TimeInterval,
        chapters: [MediaChapterSpan] = [],
        introOutro: IntroOutroMarkers? = nil,
        danmakuPeaks: [TimeInterval] = [],
        notes: [VideoNoteEntry] = []
    ) {
        self.duration = duration.isFinite ? max(0, duration) : 0
        var combined: [ChapterTimelineMarker] = []
        combined.reserveCapacity(chapters.count + danmakuPeaks.count + notes.count + 2)

        for (idx, chapter) in chapters.enumerated() {
            combined.append(ChapterTimelineMarker(
                id: "ch-\(idx)-\(Int(chapter.startSeconds))",
                title: chapter.title,
                startSeconds: chapter.startSeconds,
                endSeconds: chapter.endSeconds,
                kind: .chapter
            ))
        }
        if let io = introOutro {
            if let s = io.introStart, let e = io.introEnd, e > s {
                combined.append(ChapterTimelineMarker(id: "intro", title: "片头", startSeconds: s, endSeconds: e, kind: .intro))
            }
            if let s = io.outroStart {
                combined.append(ChapterTimelineMarker(id: "outro", title: "片尾", startSeconds: s, endSeconds: io.outroEnd, kind: .outro))
            }
        }
        for (idx, peak) in danmakuPeaks.enumerated() where peak.isFinite && peak >= 0 {
            combined.append(ChapterTimelineMarker(id: "peak-\(idx)", title: "高能弹幕", startSeconds: peak, kind: .danmakuPeak))
        }
        for note in notes {
            combined.append(ChapterTimelineMarker(id: "note-\(note.id)", title: note.content, startSeconds: note.timestampSeconds, kind: .note))
        }
        self.markers = combined.sorted { $0.startSeconds < $1.startSeconds }
    }

    /// Returns the active chapter at `time` using binary search / reverse scan.
    public func activeChapter(at time: TimeInterval) -> ChapterTimelineMarker? {
        guard time.isFinite else { return nil }
        let chapters = markers.filter { $0.kind == .chapter }
        for chapter in chapters.reversed() where time >= chapter.startSeconds {
            if let end = chapter.endSeconds, time > end { continue }
            return chapter
        }
        return nil
    }

    public func normalizedPosition(for seconds: TimeInterval) -> Double {
        guard duration > 0, seconds.isFinite else { return 0 }
        return max(0, min(1, seconds / duration))
    }
}

/// Interactive timeline bar showing chapter / intro / outro / danmaku-peak markers (N077).
public struct ChapterScrubberBarView: View {
    @Environment(\.themePalette) private var palette
    public let model: ChapterScrubberModel
    public let currentTime: TimeInterval
    public var onSeekTo: (TimeInterval) -> Void

    public init(
        model: ChapterScrubberModel,
        currentTime: TimeInterval,
        onSeekTo: @escaping (TimeInterval) -> Void
    ) {
        self.model = model
        self.currentTime = currentTime
        self.onSeekTo = onSeekTo
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let active = model.activeChapter(at: currentTime) {
                Text("当前章节：\(active.title)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let progressWidth = width * model.normalizedPosition(for: currentTime)
                ZStack(alignment: .leading) {
                    Capsule().fill(palette.fill)
                    Capsule().fill(ThemePalette.brandBlue).frame(width: progressWidth)

                    ForEach(model.markers) { marker in
                        let x = width * model.normalizedPosition(for: marker.startSeconds)
                        Circle()
                            .fill(marker.color)
                            .frame(width: 6, height: 6)
                            .offset(x: max(0, min(width - 6, x - 3)))
                    }
                }
            }
            .frame(height: 10)

            if !model.markers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.markers) { marker in
                            Button {
                                onSeekTo(marker.startSeconds)
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(marker.color).frame(width: 6, height: 6)
                                    Text(MediaClipMarker.formatTime(marker.startSeconds))
                                        .font(.caption2.monospacedDigit())
                                    Text(marker.title)
                                        .font(.caption2)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(palette.fill, in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - N081: PiPAutoBehaviorConfig

public enum PiPBackgroundPolicy: String, Codable, CaseIterable, Identifiable, Sendable {
    case autoEnterPiP = "自动画中画"
    case audioOnlyInBackground = "仅后台音频"
    case pauseOnBackground = "退后台暂停"

    public var id: String { rawValue }
}

/// Fine-grained Picture-in-Picture and background audio behavior policy (N081).
public struct PiPAutoBehaviorConfig: Codable, Equatable, Hashable, Sendable {
    public var policy: PiPBackgroundPolicy = .autoEnterPiP
    public var autoExitPiPOnForeground: Bool = true
    public var keepAudioAliveWhenPiPCloses: Bool = false
    public var hideControlsWhileInPiP: Bool = true

    public init(
        policy: PiPBackgroundPolicy = .autoEnterPiP,
        autoExitPiPOnForeground: Bool = true,
        keepAudioAliveWhenPiPCloses: Bool = false,
        hideControlsWhileInPiP: Bool = true
    ) {
        self.policy = policy
        self.autoExitPiPOnForeground = autoExitPiPOnForeground
        self.keepAudioAliveWhenPiPCloses = keepAudioAliveWhenPiPCloses
        self.hideControlsWhileInPiP = hideControlsWhileInPiP
    }

    public var shouldAutoEnterPiP: Bool {
        policy == .autoEnterPiP
    }

    public var shouldKeepBackgroundAudio: Bool {
        policy == .audioOnlyInBackground || keepAudioAliveWhenPiPCloses
    }
}

@MainActor
public final class PiPAutoBehaviorStore: ObservableObject {
    public static let shared = PiPAutoBehaviorStore()

    @Published public var config: PiPAutoBehaviorConfig {
        didSet {
            guard !isBootstrapping, config != oldValue else { return }
            persist()
        }
    }

    private var isBootstrapping = true
    private let defaults: UserDefaults
    private let persistence: PersonalMediaPersistenceActor
    private let fileURL: URL?
    private let storageKey = "plozz.pm.pip_behavior.v1"

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.fileURL = storageDirectory.appendingPathComponent("pip_behavior.json")
        } else if defaults === UserDefaults.standard {
            self.fileURL = PersonalMediaPersistenceActor.defaultStorageDirectory()
                .appendingPathComponent("pip_behavior.json")
        } else {
            self.fileURL = nil
        }
        self.config = PersonalMediaPersistenceActor.loadInitial(
            fileURL: self.fileURL,
            legacyData: defaults.data(forKey: storageKey)
        ) ?? PiPAutoBehaviorConfig()
        self.isBootstrapping = false
    }

    private func persist() {
        let snapshot = config
        let key = storageKey
        let targetURL = fileURL
        let actor = persistence
        if let targetURL {
            Task { await actor.scheduleSave(snapshot, key: key, fileURL: targetURL, onEncoded: nil) }
        } else {
            Task { [weak self] in
                await actor.scheduleSave(snapshot, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in self?.defaults.set(data, forKey: key) }
                }
            }
        }
    }
}
