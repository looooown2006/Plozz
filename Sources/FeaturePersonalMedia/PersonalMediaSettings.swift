import Foundation
import SwiftUI

public extension Notification.Name {
    static let plozzPersonalMediaLibraryRefreshRequested = Notification.Name(
        "plozz.personalMedia.libraryRefreshRequested"
    )
}

public enum ResourceSortOrder: String, Codable, CaseIterable, Identifiable, Sendable {
    case `default` = "默认"
    case nameAscending = "名称升序"
    case sizeDescending = "体积最大优先"
    case resolutionDescending = "画质最高优先"

    public var id: String { rawValue }
}

public enum OpeningAnimationStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case transparent = "透明"
    case cinemaFade = "影院渐显"
    case minimal = "极简"

    public var id: String { rawValue }
}

public enum VolumeBoostLevel: Int, Codable, CaseIterable, Identifiable, Sendable {
    case off = 100
    case boost150 = 150
    case boost200 = 200
    case boost300 = 300

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "关闭"
        case .boost150: return "150%"
        case .boost200: return "200%"
        case .boost300: return "300%"
        }
    }
}

public enum SkipSegmentStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case promptButton = "显示跳过按钮"
    case automatic = "自动跳过"
    case off = "关闭"

    public var id: String { rawValue }
}

public enum PlayerAspectRatioMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case fit = "适应"
    case fill = "铺满"
    case ratio16x9 = "16:9"
    case ratio21x9 = "21:9"

    public var id: String { rawValue }

    public var next: PlayerAspectRatioMode {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .fit }
        return all[(idx + 1) % all.count]
    }
}

public enum PlayerControlButtonKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case danmaku = "弹幕"
    case aiSubtitle = "AI 字幕"
    case frameInterpolation = "AI 插帧"
    case playbackSpeed = "倍速"
    case videoNote = "视频笔记"
    case audioTrack = "音轨"
    case subtitleTrack = "字幕"
    case pip = "画中画"
    case aspectRatio = "画面比例"
    case sleepTimer = "睡眠定时"
    case abLoop = "AB 循环"
    case screenLock = "锁屏"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .danmaku: return "captions.bubble"
        case .aiSubtitle: return "sparkles.rectangle.stack"
        case .frameInterpolation: return "wand.and.stars"
        case .playbackSpeed: return "gauge.with.needle"
        case .videoNote: return "note.text.badge.plus"
        case .audioTrack: return "speaker.wave.2"
        case .subtitleTrack: return "text.bubble"
        case .pip: return "pip.enter"
        case .aspectRatio: return "aspectratio"
        case .sleepTimer: return "moon.zzz"
        case .abLoop: return "repeat"
        case .screenLock: return "lock"
        }
    }
}

public struct EnhancedPlaybackPreferences: Codable, Equatable, Sendable {
    // 播放行为
    public var autoContinueNextEpisode: Bool = true
    public var backgroundPlayback: Bool = true
    public var autoEnterPiP: Bool = true
    public var preloadNextEpisode: Bool = false
    public var shortVideoMode: Bool = false
    public var clearVideoCacheOnClose: Bool = false
    public var resourceSortOrder: ResourceSortOrder = .default

    // 倍速
    public var defaultPlaybackSpeed: Double = 1.0
    public var longPressBoostSpeed: Double = 2.0

    // 播放器按钮与快进/快退
    public var enabledPlayerButtons: [PlayerControlButtonKind] = PlayerControlButtonKind.allCases
    public var rewindSeconds: Int = 10
    public var forwardSeconds: Int = 10

    // 开片动画
    public var openingAnimationEnabled: Bool = true
    public var openingAnimationStyle: OpeningAnimationStyle = .transparent

    // 画面与亮度
    public var followDeviceRotation: Bool = false
    public var restoreSystemBrightnessOnExit: Bool = false
    public var rememberLastPlaybackBrightness: Bool = false
    public var savedPlaybackBrightness: Double = 0.65

    // 画质增强（苹果自带 AI 插帧）
    public var rememberVideoEnhancementChoice: Bool = false
    public var aiFrameInterpolationEnabled: Bool = false

    // 字幕与音轨
    public var defaultAudioLanguage: String = "不自动选择"
    public var defaultSubtitleLanguage: String = "简体中文"
    public var volumeBoost: VolumeBoostLevel = .off

    // 片头片尾跳过
    public var skipSegmentStyle: SkipSegmentStyle = .promptButton
    public var cloudIntroOutroRecognition: Bool = true

    public init() {}
}

public struct GeneralMediaPreferences: Codable, Equatable, Sendable {
    public var metadataLanguage: String = "系统默认"
    public var logoLanguage: String = "跟随元数据语言"
    public var posterLanguage: String = "跟随元数据语言"
    public var preferLocalPosterImages: Bool = false
    public var preferLocalNFOData: Bool = false

    // 文件浏览
    public var pinFoldersOnTop: Bool = true
    public var showHiddenFiles: Bool = false
    public var confirmBeforeDelete: Bool = true
    public var editExtensionWhenRenaming: Bool = false

    // 高清图片
    public var prefetchAdjacentPhotos: Bool = true

    public init() {}
}

public enum AppAppearanceMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case light = "浅色"
    case dark = "深色"
    case system = "跟随系统"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .light: return "sun.max"
        case .dark: return "moon"
        case .system: return "circle.lefthalf.filled"
        }
    }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .light: return .light
        case .dark: return .dark
        case .system: return nil
        }
    }
}

public enum AppAlternateIconChoice: String, Codable, CaseIterable, Identifiable, Sendable {
    case defaultIcon = "默认"
    case darkIcon = "深色"
    case frostBlack = "霜黑"

    public var id: String { rawValue }

    public var alternateIconName: String? {
        switch self {
        case .defaultIcon: return nil
        case .darkIcon: return "Classic"
        case .frostBlack: return "Mascot"
        }
    }
}

public struct AppearanceMenuPreferences: Codable, Equatable, Sendable {
    public var appearanceMode: AppAppearanceMode = .system
    public var appLanguageDisplay: String = "跟随系统"
    public var showHomeTab: Bool = true
    public var showLibraryTab: Bool = true
    public var showRecordsTab: Bool = true
    public var showMusicTab: Bool = false
    public var showSearchTab: Bool = true
    public var iconChoice: AppAlternateIconChoice = .defaultIcon

    public init() {}

    public var visibleTabCount: Int {
        [showHomeTab, showLibraryTab, showRecordsTab, showMusicTab, showSearchTab].filter { $0 }.count
    }
}

public struct CachePolicyPreferences: Codable, Equatable, Sendable {
    public var wifiVideoPrecacheLimitGB: Double = 2.0
    public var cellularVideoPrecacheLimitMB: Int = 256
    public var imageCacheLimitGB: Double = 10.0

    public init() {}
}

/// Central reactive store for all personal media preferences with debounced off-MainActor atomic persistence.
@MainActor
public final class PersonalMediaPreferencesStore: ObservableObject {
    public static let shared = PersonalMediaPreferencesStore()

    private enum Keys {
        static let playback = "plozz.pm.playback.v1"
        static let general = "plozz.pm.general.v1"
        static let appearance = "plozz.pm.appearance.v1"
        static let cachePolicy = "plozz.pm.cache_policy.v1"
        static let homeLayout = "plozz.pm.home_layout.v1"
    }

    private var isBootstrapping = true

    @Published public var playback: EnhancedPlaybackPreferences {
        didSet {
            guard !isBootstrapping, playback != oldValue else { return }
            scheduleSave(playback, key: Keys.playback, fileName: "prefs_playback.json")
        }
    }
    @Published public var general: GeneralMediaPreferences {
        didSet {
            guard !isBootstrapping, general != oldValue else { return }
            scheduleSave(general, key: Keys.general, fileName: "prefs_general.json")
        }
    }
    @Published public var appearance: AppearanceMenuPreferences {
        didSet {
            guard !isBootstrapping, appearance != oldValue else { return }
            if appearance.visibleTabCount == 0 {
                appearance.showHomeTab = true
            }
            scheduleSave(appearance, key: Keys.appearance, fileName: "prefs_appearance.json")
        }
    }
    @Published public var cachePolicy: CachePolicyPreferences {
        didSet {
            guard !isBootstrapping, cachePolicy != oldValue else { return }
            scheduleSave(cachePolicy, key: Keys.cachePolicy, fileName: "prefs_cache_policy.json")
        }
    }
    @Published public var homeLayout: [HomeSectionConfig] {
        didSet {
            guard !isBootstrapping, homeLayout != oldValue else { return }
            scheduleSave(homeLayout, key: Keys.homeLayout, fileName: "prefs_home_layout.json")
        }
    }

    private let defaults: UserDefaults
    private let storageDirectory: URL?
    private let persistence: PersonalMediaPersistenceActor

    public init(
        defaults: UserDefaults = .standard,
        storageDirectory: URL? = nil,
        persistence: PersonalMediaPersistenceActor = .shared
    ) {
        self.defaults = defaults
        self.persistence = persistence
        if let storageDirectory {
            self.storageDirectory = storageDirectory
        } else if defaults === UserDefaults.standard {
            self.storageDirectory = PersonalMediaPersistenceActor.defaultStorageDirectory()
        } else {
            self.storageDirectory = nil
        }

        let dir = self.storageDirectory
        self.playback = PersonalMediaPersistenceActor.loadInitial(
            fileURL: dir?.appendingPathComponent("prefs_playback.json"),
            legacyData: defaults.data(forKey: Keys.playback)
        ) ?? EnhancedPlaybackPreferences()
        self.general = PersonalMediaPersistenceActor.loadInitial(
            fileURL: dir?.appendingPathComponent("prefs_general.json"),
            legacyData: defaults.data(forKey: Keys.general)
        ) ?? GeneralMediaPreferences()
        var loadedAppearance: AppearanceMenuPreferences = PersonalMediaPersistenceActor.loadInitial(
            fileURL: dir?.appendingPathComponent("prefs_appearance.json"),
            legacyData: defaults.data(forKey: Keys.appearance)
        ) ?? AppearanceMenuPreferences()
        if loadedAppearance.visibleTabCount == 0 {
            loadedAppearance.showHomeTab = true
        }
        self.appearance = loadedAppearance
        self.cachePolicy = PersonalMediaPersistenceActor.loadInitial(
            fileURL: dir?.appendingPathComponent("prefs_cache_policy.json"),
            legacyData: defaults.data(forKey: Keys.cachePolicy)
        ) ?? CachePolicyPreferences()

        let loadedHomeLayout: [HomeSectionConfig]? = PersonalMediaPersistenceActor.loadInitial(
            fileURL: dir?.appendingPathComponent("prefs_home_layout.json"),
            legacyData: defaults.data(forKey: Keys.homeLayout)
        )
        self.homeLayout = HomeSectionConfig.normalized(loadedHomeLayout ?? HomeSectionConfig.defaultSections)
        self.isBootstrapping = false
    }

    // MARK: - Home Layout Helpers (N15)

    public var visibleHomeSections: [HomeSectionConfig] {
        homeLayout.filter(\.isVisible)
    }

    public func moveHomeSections(fromOffsets source: IndexSet, toOffset destination: Int) {
        var updated = homeLayout
        updated.move(fromOffsets: source, toOffset: destination)
        for idx in updated.indices {
            updated[idx].order = idx
        }
        homeLayout = updated
    }

    public func setHomeSectionVisibility(kind: HomeSectionKind, isVisible: Bool) {
        guard let idx = homeLayout.firstIndex(where: { $0.kind == kind }) else { return }
        if !isVisible {
            let currentlyVisible = homeLayout.filter(\.isVisible).count
            guard currentlyVisible > 1 else { return }
        }
        var updated = homeLayout
        updated[idx].isVisible = isVisible
        homeLayout = updated
    }

    public func resetHomeLayoutToDefault() {
        homeLayout = HomeSectionConfig.defaultSections
    }

    /// Awaits all pending debounced background writes.
    public func flushPersistence() async {
        await persistence.flush(key: Keys.playback)
        await persistence.flush(key: Keys.general)
        await persistence.flush(key: Keys.appearance)
        await persistence.flush(key: Keys.cachePolicy)
        await persistence.flush(key: Keys.homeLayout)
    }

    private func scheduleSave<T: Encodable & Sendable>(_ value: T, key: String, fileName: String) {
        let targetURL = storageDirectory?.appendingPathComponent(fileName)
        let actor = persistence
        if let targetURL {
            // Zero-MainActor-I/O atomic disk persistence (B069).
            Task {
                await actor.scheduleSave(value, key: key, fileURL: targetURL, onEncoded: nil)
            }
        } else {
            Task { [weak self] in
                await actor.scheduleSave(value, key: key, fileURL: nil) { [weak self] data in
                    await MainActor.run { [weak self] in
                        self?.defaults.set(data, forKey: key)
                    }
                }
            }
        }
    }
}
