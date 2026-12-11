import Foundation
import Combine
import SwiftUI

public enum DanmakuMode: Int, Codable, Hashable, Sendable {
    case scroll = 1
    case bottom = 4
    case top = 5
}

public struct DanmakuComment: Hashable, Identifiable, Sendable {
    public let id: String
    public let timeSeconds: TimeInterval
    public let mode: DanmakuMode
    public let colorRGB: UInt32
    public let text: String

    public init(
        id: String = UUID().uuidString,
        timeSeconds: TimeInterval,
        mode: DanmakuMode = .scroll,
        colorRGB: UInt32 = 0xFFFFFF,
        text: String
    ) {
        self.id = id
        self.timeSeconds = timeSeconds
        self.mode = mode
        self.colorRGB = colorRGB
        self.text = text
    }

    public var swiftUIColor: Color {
        let r = Double((colorRGB >> 16) & 0xFF) / 255.0
        let g = Double((colorRGB >> 8) & 0xFF) / 255.0
        let b = Double(colorRGB & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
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
    public var blockedKeywords: [String]
    public var blockedRegexPatterns: [String]
    public var blockedColorsRGB: [UInt32]
    public var maxVisibleOnScreen: Int
    public var maxCommentsPerSecond: Int
    public var deduplicateRepeatedText: Bool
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
        case blockedKeywords
        case blockedRegexPatterns
        case blockedColorsRGB
        case maxVisibleOnScreen
        case maxCommentsPerSecond
        case deduplicateRepeatedText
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
        blockedKeywords: [String] = [],
        blockedRegexPatterns: [String] = [],
        blockedColorsRGB: [UInt32] = [],
        maxVisibleOnScreen: Int = 80,
        maxCommentsPerSecond: Int = 0,
        deduplicateRepeatedText: Bool = false,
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
        self.blockedKeywords = blockedKeywords
        self.blockedRegexPatterns = blockedRegexPatterns
        self.blockedColorsRGB = blockedColorsRGB
        self.maxVisibleOnScreen = max(5, min(500, maxVisibleOnScreen))
        self.maxCommentsPerSecond = max(0, maxCommentsPerSecond)
        self.deduplicateRepeatedText = deduplicateRepeatedText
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
        self.blockedKeywords = try container.decodeIfPresent([String].self, forKey: .blockedKeywords) ?? defaults.blockedKeywords
        self.blockedRegexPatterns = try container.decodeIfPresent([String].self, forKey: .blockedRegexPatterns) ?? defaults.blockedRegexPatterns
        self.blockedColorsRGB = try container.decodeIfPresent([UInt32].self, forKey: .blockedColorsRGB) ?? defaults.blockedColorsRGB
        let rawMaxVis = try container.decodeIfPresent(Int.self, forKey: .maxVisibleOnScreen) ?? defaults.maxVisibleOnScreen
        self.maxVisibleOnScreen = max(5, min(500, rawMaxVis))
        let rawPerSec = try container.decodeIfPresent(Int.self, forKey: .maxCommentsPerSecond) ?? defaults.maxCommentsPerSecond
        self.maxCommentsPerSecond = max(0, rawPerSec)
        self.deduplicateRepeatedText = try container.decodeIfPresent(Bool.self, forKey: .deduplicateRepeatedText) ?? defaults.deduplicateRepeatedText
        let rawOffset = try container.decodeIfPresent(TimeInterval.self, forKey: .timeOffsetSeconds) ?? defaults.timeOffsetSeconds
        self.timeOffsetSeconds = rawOffset.isFinite ? max(-3600.0, min(3600.0, rawOffset)) : 0.0
    }

    /// Snapshot of all filtering and density rules used to compile a `DanmakuFilterEngine`.
    public var filterRuleSet: DanmakuFilterRuleSet {
        DanmakuFilterRuleSet(
            allowScroll: allowScrollComments,
            allowTop: allowTopComments,
            allowBottom: allowBottomComments,
            blockedKeywords: blockedKeywords,
            blockedRegexPatterns: blockedRegexPatterns,
            blockedColorsRGB: blockedColorsRGB,
            maxVisibleOnScreen: maxVisibleOnScreen,
            maxCommentsPerSecond: maxCommentsPerSecond,
            deduplicateRepeatedText: deduplicateRepeatedText
        )
    }

    /// Evaluates whether a comment passes the configured mode, color, keyword, and regex filters.
    public func shouldDisplay(_ comment: DanmakuComment) -> Bool {
        DanmakuFilterEngine(ruleSet: filterRuleSet).allows(comment)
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
        didSet { persist() }
    }

    private let defaults: UserDefaults
    private let key = "plozz.danmaku.settings.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode(DanmakuSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = DanmakuSettings()
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: key)
        }
    }
}
