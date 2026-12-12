import Foundation
import Combine
import SwiftUI

/// Display motion mode for a danmaku comment.
/// Numeric raw values follow the Bilibili / DanDanPlay convention.
public enum DanmakuMode: Int, Codable, Hashable, CaseIterable, Sendable {
    case scroll = 1
    case bottom = 4
    case top = 5
    case reverse = 6
}

/// Core immutable danmaku comment model.
/// Conforms to `Codable`, `Hashable`, `Identifiable`, and `Sendable` for zero-friction caching and rendering.
public struct DanmakuComment: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let timeSeconds: TimeInterval
    public let mode: DanmakuMode
    public let colorRGB: UInt32
    public let text: String
    /// Optional hashed sender identifier (e.g. Bilibili CRC32b hash, Niconico user_id, or DanDanPlay uid).
    public let userIDHash: String?
    /// Optional per-comment font size hint from source payload.
    public let fontSize: Double?
    /// Folded occurrence count or priority weight (>= 1). Values > 1 represent burst-folded danmaku.
    public let weight: Int
    /// Indicates a locally composed user marker/comment rather than a remote stream comment.
    public let isLocal: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case timeSeconds
        case mode
        case colorRGB
        case text
        case userIDHash
        case fontSize
        case weight
        case isLocal
    }

    public init(
        id: String = UUID().uuidString,
        timeSeconds: TimeInterval,
        mode: DanmakuMode = .scroll,
        colorRGB: UInt32 = 0xFFFFFF,
        text: String,
        userIDHash: String? = nil,
        fontSize: Double? = nil,
        weight: Int = 1,
        isLocal: Bool = false
    ) {
        self.id = id
        self.timeSeconds = timeSeconds
        self.mode = mode
        self.colorRGB = colorRGB & 0xFFFFFF
        self.text = text
        self.userIDHash = userIDHash
        if let fontSize, fontSize.isFinite, fontSize > 0 {
            self.fontSize = fontSize
        } else {
            self.fontSize = nil
        }
        self.weight = max(1, weight)
        self.isLocal = isLocal
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        let rawTime = try container.decode(TimeInterval.self, forKey: .timeSeconds)
        self.timeSeconds = rawTime.isFinite ? rawTime : 0.0
        self.mode = try container.decodeIfPresent(DanmakuMode.self, forKey: .mode) ?? .scroll
        let rawColor = try container.decodeIfPresent(UInt32.self, forKey: .colorRGB) ?? 0xFFFFFF
        self.colorRGB = rawColor & 0xFFFFFF
        self.text = try container.decode(String.self, forKey: .text)
        self.userIDHash = try container.decodeIfPresent(String.self, forKey: .userIDHash)
        let rawFont = try container.decodeIfPresent(Double.self, forKey: .fontSize)
        self.fontSize = (rawFont?.isFinite == true && (rawFont ?? 0) > 0) ? rawFont : nil
        self.weight = max(1, try container.decodeIfPresent(Int.self, forKey: .weight) ?? 1)
        self.isLocal = try container.decodeIfPresent(Bool.self, forKey: .isLocal) ?? false
    }

    public var swiftUIColor: Color {
        let r = Double((colorRGB >> 16) & 0xFF) / 255.0
        let g = Double((colorRGB >> 8) & 0xFF) / 255.0
        let b = Double(colorRGB & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    /// Returns a copy with updated timestamp and/or folded display text and weight.
    public func with(
        timeSeconds: TimeInterval? = nil,
        text: String? = nil,
        weight: Int? = nil
    ) -> DanmakuComment {
        DanmakuComment(
            id: id,
            timeSeconds: timeSeconds ?? self.timeSeconds,
            mode: mode,
            colorRGB: colorRGB,
            text: text ?? self.text,
            userIDHash: userIDHash,
            fontSize: fontSize,
            weight: weight ?? self.weight,
            isLocal: isLocal
        )
    }
}

public struct DanmakuAPIEndpoint: Codable, Equatable, Identifiable, Sendable {
    public let id: Int
    public var title: String
    public var urlString: String
    public var isEnabled: Bool

    public init(id: Int, title: String, urlString: String = "", isEnabled: Bool = false) {
        self.id = id
        self.title = title
        self.urlString = urlString
        self.isEnabled = isEnabled
    }
}

public struct DanmakuSettings: Codable, Equatable, Sendable {
    public var showDanmakuButton: Bool
    public var useBuiltInDanmaku: Bool
    public var isOverlayActive: Bool
    public var apiEndpoints: [DanmakuAPIEndpoint]
    public var opacity: Double
    public var fontSize: Double
    public var speedMultiplier: Double
    public var displayAreaRatio: Double
    public var allowScrollComments: Bool
    public var allowTopComments: Bool
    public var allowBottomComments: Bool
    public var allowReverseComments: Bool
    public var blockedKeywords: [String]
    public var blockedRegexPatterns: [String]
    public var blockedColorsRGB: [UInt32]
    public var maxVisibleOnScreen: Int
    public var maxCommentsPerSecond: Int
    public var deduplicateRepeatedText: Bool
    public var foldRepeatedBursts: Bool
    public var enableSpoilerShield: Bool
    public var reserveSubtitleSafeZone: Bool
    public var stylePresetID: String
    public var timeOffsetSeconds: TimeInterval

    private enum CodingKeys: String, CodingKey {
        case showDanmakuButton
        case useBuiltInDanmaku
        case isOverlayActive
        case apiEndpoints
        case opacity
        case fontSize
        case speedMultiplier
        case displayAreaRatio
        case allowScrollComments
        case allowTopComments
        case allowBottomComments
        case allowReverseComments
        case blockedKeywords
        case blockedRegexPatterns
        case blockedColorsRGB
        case maxVisibleOnScreen
        case maxCommentsPerSecond
        case deduplicateRepeatedText
        case foldRepeatedBursts
        case enableSpoilerShield
        case reserveSubtitleSafeZone
        case stylePresetID
        case timeOffsetSeconds
    }

    public init(
        showDanmakuButton: Bool = true,
        useBuiltInDanmaku: Bool = true,
        isOverlayActive: Bool = true,
        apiEndpoints: [DanmakuAPIEndpoint] = [
            DanmakuAPIEndpoint(id: 1, title: "API 1"),
            DanmakuAPIEndpoint(id: 2, title: "API 2"),
            DanmakuAPIEndpoint(id: 3, title: "API 3")
        ],
        opacity: Double = 0.85,
        fontSize: Double = 18,
        speedMultiplier: Double = 1.0,
        displayAreaRatio: Double = 0.5,
        allowScrollComments: Bool = true,
        allowTopComments: Bool = true,
        allowBottomComments: Bool = true,
        allowReverseComments: Bool = true,
        blockedKeywords: [String] = [],
        blockedRegexPatterns: [String] = [],
        blockedColorsRGB: [UInt32] = [],
        maxVisibleOnScreen: Int = 80,
        maxCommentsPerSecond: Int = 0,
        deduplicateRepeatedText: Bool = false,
        foldRepeatedBursts: Bool = true,
        enableSpoilerShield: Bool = false,
        reserveSubtitleSafeZone: Bool = true,
        stylePresetID: String = "bilibili",
        timeOffsetSeconds: TimeInterval = 0.0
    ) {
        self.showDanmakuButton = showDanmakuButton
        self.useBuiltInDanmaku = useBuiltInDanmaku
        self.isOverlayActive = isOverlayActive
        self.apiEndpoints = apiEndpoints
        self.opacity = Self.clamp(opacity, min: 0.1, max: 1.0, fallback: 0.85)
        self.fontSize = Self.clamp(fontSize, min: 10.0, max: 48.0, fallback: 18.0)
        self.speedMultiplier = Self.clamp(speedMultiplier, min: 0.4, max: 4.0, fallback: 1.0)
        self.displayAreaRatio = Self.clamp(displayAreaRatio, min: 0.1, max: 1.0, fallback: 0.5)
        self.allowScrollComments = allowScrollComments
        self.allowTopComments = allowTopComments
        self.allowBottomComments = allowBottomComments
        self.allowReverseComments = allowReverseComments
        self.blockedKeywords = blockedKeywords
        self.blockedRegexPatterns = blockedRegexPatterns
        self.blockedColorsRGB = blockedColorsRGB
        self.maxVisibleOnScreen = max(5, min(500, maxVisibleOnScreen))
        self.maxCommentsPerSecond = max(0, maxCommentsPerSecond)
        self.deduplicateRepeatedText = deduplicateRepeatedText
        self.foldRepeatedBursts = foldRepeatedBursts
        self.enableSpoilerShield = enableSpoilerShield
        self.reserveSubtitleSafeZone = reserveSubtitleSafeZone
        self.stylePresetID = stylePresetID.isEmpty ? "bilibili" : stylePresetID
        self.timeOffsetSeconds = timeOffsetSeconds.isFinite ? max(-3600.0, min(3600.0, timeOffsetSeconds)) : 0.0
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = DanmakuSettings()
        self.showDanmakuButton = try container.decodeIfPresent(Bool.self, forKey: .showDanmakuButton) ?? defaults.showDanmakuButton
        self.useBuiltInDanmaku = try container.decodeIfPresent(Bool.self, forKey: .useBuiltInDanmaku) ?? defaults.useBuiltInDanmaku
        self.isOverlayActive = try container.decodeIfPresent(Bool.self, forKey: .isOverlayActive) ?? defaults.isOverlayActive
        self.apiEndpoints = try container.decodeIfPresent([DanmakuAPIEndpoint].self, forKey: .apiEndpoints) ?? defaults.apiEndpoints
        let rawOpacity = try container.decodeIfPresent(Double.self, forKey: .opacity) ?? defaults.opacity
        let rawFont = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? defaults.fontSize
        let rawSpeed = try container.decodeIfPresent(Double.self, forKey: .speedMultiplier) ?? defaults.speedMultiplier
        let rawArea = try container.decodeIfPresent(Double.self, forKey: .displayAreaRatio) ?? defaults.displayAreaRatio
        self.opacity = Self.clamp(rawOpacity, min: 0.1, max: 1.0, fallback: defaults.opacity)
        self.fontSize = Self.clamp(rawFont, min: 10.0, max: 48.0, fallback: defaults.fontSize)
        self.speedMultiplier = Self.clamp(rawSpeed, min: 0.4, max: 4.0, fallback: defaults.speedMultiplier)
        self.displayAreaRatio = Self.clamp(rawArea, min: 0.1, max: 1.0, fallback: defaults.displayAreaRatio)
        self.allowScrollComments = try container.decodeIfPresent(Bool.self, forKey: .allowScrollComments) ?? defaults.allowScrollComments
        self.allowTopComments = try container.decodeIfPresent(Bool.self, forKey: .allowTopComments) ?? defaults.allowTopComments
        self.allowBottomComments = try container.decodeIfPresent(Bool.self, forKey: .allowBottomComments) ?? defaults.allowBottomComments
        self.allowReverseComments = try container.decodeIfPresent(Bool.self, forKey: .allowReverseComments) ?? defaults.allowReverseComments
        self.blockedKeywords = try container.decodeIfPresent([String].self, forKey: .blockedKeywords) ?? defaults.blockedKeywords
        self.blockedRegexPatterns = try container.decodeIfPresent([String].self, forKey: .blockedRegexPatterns) ?? defaults.blockedRegexPatterns
        self.blockedColorsRGB = try container.decodeIfPresent([UInt32].self, forKey: .blockedColorsRGB) ?? defaults.blockedColorsRGB
        let rawMaxVis = try container.decodeIfPresent(Int.self, forKey: .maxVisibleOnScreen) ?? defaults.maxVisibleOnScreen
        self.maxVisibleOnScreen = max(5, min(500, rawMaxVis))
        let rawPerSec = try container.decodeIfPresent(Int.self, forKey: .maxCommentsPerSecond) ?? defaults.maxCommentsPerSecond
        self.maxCommentsPerSecond = max(0, rawPerSec)
        self.deduplicateRepeatedText = try container.decodeIfPresent(Bool.self, forKey: .deduplicateRepeatedText) ?? defaults.deduplicateRepeatedText
        self.foldRepeatedBursts = try container.decodeIfPresent(Bool.self, forKey: .foldRepeatedBursts) ?? defaults.foldRepeatedBursts
        self.enableSpoilerShield = try container.decodeIfPresent(Bool.self, forKey: .enableSpoilerShield) ?? defaults.enableSpoilerShield
        self.reserveSubtitleSafeZone = try container.decodeIfPresent(Bool.self, forKey: .reserveSubtitleSafeZone) ?? defaults.reserveSubtitleSafeZone
        self.stylePresetID = try container.decodeIfPresent(String.self, forKey: .stylePresetID) ?? defaults.stylePresetID
        let rawOffset = try container.decodeIfPresent(TimeInterval.self, forKey: .timeOffsetSeconds) ?? defaults.timeOffsetSeconds
        self.timeOffsetSeconds = rawOffset.isFinite ? max(-3600.0, min(3600.0, rawOffset)) : 0.0
    }

    /// Returns a sanitized copy with all numeric properties safely clamped inside valid bounds.
    public func sanitized() -> DanmakuSettings {
        var copy = self
        copy.opacity = Self.clamp(opacity, min: 0.1, max: 1.0, fallback: 0.85)
        copy.fontSize = Self.clamp(fontSize, min: 10.0, max: 48.0, fallback: 18.0)
        copy.speedMultiplier = Self.clamp(speedMultiplier, min: 0.4, max: 4.0, fallback: 1.0)
        copy.displayAreaRatio = Self.clamp(displayAreaRatio, min: 0.1, max: 1.0, fallback: 0.5)
        copy.maxVisibleOnScreen = max(5, min(500, maxVisibleOnScreen))
        copy.maxCommentsPerSecond = max(0, maxCommentsPerSecond)
        copy.timeOffsetSeconds = timeOffsetSeconds.isFinite ? max(-3600.0, min(3600.0, timeOffsetSeconds)) : 0.0
        if copy.stylePresetID.isEmpty { copy.stylePresetID = "bilibili" }
        return copy
    }

    /// Snapshot of all filtering and density rules used to compile a `DanmakuFilterEngine`.
    public var filterRuleSet: DanmakuFilterRuleSet {
        DanmakuFilterRuleSet(
            allowScroll: allowScrollComments,
            allowTop: allowTopComments,
            allowBottom: allowBottomComments,
            allowReverse: allowReverseComments,
            blockedKeywords: blockedKeywords,
            blockedRegexPatterns: blockedRegexPatterns,
            blockedColorsRGB: blockedColorsRGB,
            maxVisibleOnScreen: maxVisibleOnScreen,
            maxCommentsPerSecond: maxCommentsPerSecond,
            deduplicateRepeatedText: deduplicateRepeatedText,
            enableSpoilerShield: enableSpoilerShield
        )
    }

    /// Evaluates whether a comment passes the configured mode, color, keyword, and regex filters.
    /// Uses a thread-safe compiled engine cache so repeated calls incur zero regex/trie compilation.
    public func shouldDisplay(_ comment: DanmakuComment) -> Bool {
        DanmakuFilterEngine.cached(for: filterRuleSet).allows(comment)
    }

    private static func clamp(_ value: Double, min lo: Double, max hi: Double, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return Swift.max(lo, Swift.min(hi, value))
    }
}

@MainActor
public final class DanmakuSettingsStore: ObservableObject {
    public static let shared = DanmakuSettingsStore()

    @Published public var settings: DanmakuSettings {
        didSet {
            guard settings != oldValue else { return }
            let clean = settings.sanitized()
            if clean != settings {
                settings = clean
                return
            }
            schedulePersist()
        }
    }

    private let defaults: UserDefaults
    private let key = "plozz.danmaku.settings.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(DanmakuSettings.self, from: data) {
            self.settings = decoded.sanitized()
        } else {
            self.settings = DanmakuSettings()
        }
    }

    /// Applies a named style preset (opacity, speed, area, font size) to live settings.
    public func applyStylePreset(_ preset: DanmakuStylePreset) {
        var next = settings
        next.stylePresetID = preset.id
        next.opacity = preset.opacity
        next.fontSize = preset.fontSize
        next.speedMultiplier = preset.speedMultiplier
        next.displayAreaRatio = preset.displayAreaRatio
        settings = next
    }

    /// Resets display and filter preferences to defaults while optionally preserving configured API endpoints.
    public func resetToDefaults(preserveEndpoints: Bool = true) {
        let savedEndpoints = settings.apiEndpoints
        var fresh = DanmakuSettings()
        if preserveEndpoints {
            fresh.apiEndpoints = savedEndpoints
        }
        settings = fresh
        persistImmediately()
    }

    /// Forces immediate synchronous persistence to `UserDefaults`.
    public func persistImmediately() {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: key)
        }
    }

    private func schedulePersist() {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: key)
        }
    }
}
