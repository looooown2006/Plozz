import Foundation
import Combine
import AVFoundation
#if canImport(Speech) && os(iOS)
import Speech
#endif
#if canImport(Translation) && os(iOS)
import Translation
#endif

/// Target language options for on-device AI subtitle translation.
public enum AISubtitleTargetLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case followSystem = "system"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case zhHK = "zh-HK"
    case en = "en"
    case enGB = "en-GB"
    case enAU = "en-AU"
    case enCA = "en-CA"
    case ja = "ja"
    case ko = "ko"
    case de = "de"
    case fr = "fr"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .followSystem: return "跟随系统"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .zhHK: return "繁體中文（香港）"
        case .en: return "English"
        case .enGB: return "English (UK)"
        case .enAU: return "English (Australia)"
        case .enCA: return "English (Canada)"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .de: return "Deutsch"
        case .fr: return "Français"
        }
    }

    public var resolvedLocaleIdentifier: String {
        if self == .followSystem {
            return Locale.preferredLanguages.first ?? "zh-Hans"
        }
        return rawValue
    }
}

/// Supported source audio speech recognition languages managed by Apple's on-device Speech framework.
public enum AISubtitleSourceLanguage: String, Codable, CaseIterable, Identifiable, Sendable {
    case enUS = "en-US"
    case jaJP = "ja-JP"
    case koKR = "ko-KR"
    case zhCN = "zh-CN"
    case yueHK = "yue-HK"
    case frFR = "fr-FR"
    case deDE = "de-DE"
    case esES = "es-ES"
    case ruRU = "ru-RU"
    case itIT = "it-IT"
    case ptBR = "pt-BR"
    case hiIN = "hi-IN"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .enUS: return "英语"
        case .jaJP: return "日语"
        case .koKR: return "韩语"
        case .zhCN: return "中文"
        case .yueHK: return "粤语"
        case .frFR: return "法语"
        case .deDE: return "德语"
        case .esES: return "西班牙语"
        case .ruRU: return "俄语"
        case .itIT: return "意大利语"
        case .ptBR: return "葡萄牙语"
        case .hiIN: return "印地语"
        }
    }

    public var locale: Locale { Locale(identifier: rawValue) }
}

public enum AIModelDownloadState: String, Codable, Equatable, Sendable {
    case notDownloaded
    case downloading
    case downloaded
}

/// Supported subtitle export formats for live AI transcripts.
public enum AISubtitleExportFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case srt
    case webVTT
    case ass

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .srt: return "SRT (.srt)"
        case .webVTT: return "WebVTT (.vtt)"
        case .ass: return "ASS (.ass)"
        }
    }

    public var fileExtension: String {
        switch self {
        case .srt: return "srt"
        case .webVTT: return "vtt"
        case .ass: return "ass"
        }
    }
}

/// Persisted AI Subtitle preferences.
public struct AISubtitleSettings: Codable, Equatable, Sendable {
    public var targetLanguage: AISubtitleTargetLanguage
    public var autoEnableOnPlayback: Bool
    public var preferredSourceLanguage: AISubtitleSourceLanguage
    public var showBilingualSubtitles: Bool
    public var downloadedModelRawValues: Set<String>
    public var silenceGapSeconds: TimeInterval
    public var enableGlossaryOverrides: Bool
    public var bilingualLayout: AISubtitleBilingualLayout
    public var stylePreset: AISubtitleStylePreset
    public var timingSync: AISubtitleTimingSyncConfig
    public var enablePunctuationNormalization: Bool
    public var enableSpeakerLabeling: Bool
    public var enableProfanityFilter: Bool
    public var blockedSpoilerTerms: [String]
    public var maskStyle: AISubtitleMaskStyle

    private enum CodingKeys: String, CodingKey {
        case targetLanguage
        case autoEnableOnPlayback
        case preferredSourceLanguage
        case showBilingualSubtitles
        case downloadedModelRawValues
        case silenceGapSeconds
        case enableGlossaryOverrides
        case bilingualLayout
        case stylePreset
        case timingSync
        case enablePunctuationNormalization
        case enableSpeakerLabeling
        case enableProfanityFilter
        case blockedSpoilerTerms
        case maskStyle
    }

    public init(
        targetLanguage: AISubtitleTargetLanguage = .followSystem,
        autoEnableOnPlayback: Bool = false,
        preferredSourceLanguage: AISubtitleSourceLanguage = .enUS,
        showBilingualSubtitles: Bool = true,
        downloadedModelRawValues: Set<String> = [],
        silenceGapSeconds: TimeInterval = 1.5,
        enableGlossaryOverrides: Bool = true,
        bilingualLayout: AISubtitleBilingualLayout = .topBottom,
        stylePreset: AISubtitleStylePreset = .cinema,
        timingSync: AISubtitleTimingSyncConfig = AISubtitleTimingSyncConfig(),
        enablePunctuationNormalization: Bool = true,
        enableSpeakerLabeling: Bool = false,
        enableProfanityFilter: Bool = false,
        blockedSpoilerTerms: [String] = [],
        maskStyle: AISubtitleMaskStyle = .asterisks
    ) {
        self.targetLanguage = targetLanguage
        self.autoEnableOnPlayback = autoEnableOnPlayback
        self.preferredSourceLanguage = preferredSourceLanguage
        self.showBilingualSubtitles = showBilingualSubtitles
        self.downloadedModelRawValues = downloadedModelRawValues
        self.silenceGapSeconds = silenceGapSeconds.isFinite ? max(0.4, min(10.0, silenceGapSeconds)) : 1.5
        self.enableGlossaryOverrides = enableGlossaryOverrides
        self.bilingualLayout = bilingualLayout
        self.stylePreset = stylePreset
        self.timingSync = timingSync
        self.enablePunctuationNormalization = enablePunctuationNormalization
        self.enableSpeakerLabeling = enableSpeakerLabeling
        self.enableProfanityFilter = enableProfanityFilter
        self.blockedSpoilerTerms = blockedSpoilerTerms
        self.maskStyle = maskStyle
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AISubtitleSettings()
        self.targetLanguage = try container.decodeIfPresent(AISubtitleTargetLanguage.self, forKey: .targetLanguage) ?? defaults.targetLanguage
        self.autoEnableOnPlayback = try container.decodeIfPresent(Bool.self, forKey: .autoEnableOnPlayback) ?? defaults.autoEnableOnPlayback
        self.preferredSourceLanguage = try container.decodeIfPresent(AISubtitleSourceLanguage.self, forKey: .preferredSourceLanguage) ?? defaults.preferredSourceLanguage
        self.showBilingualSubtitles = try container.decodeIfPresent(Bool.self, forKey: .showBilingualSubtitles) ?? defaults.showBilingualSubtitles
        self.downloadedModelRawValues = try container.decodeIfPresent(Set<String>.self, forKey: .downloadedModelRawValues) ?? defaults.downloadedModelRawValues
        let gap = try container.decodeIfPresent(TimeInterval.self, forKey: .silenceGapSeconds) ?? defaults.silenceGapSeconds
        self.silenceGapSeconds = gap.isFinite ? max(0.4, min(10.0, gap)) : defaults.silenceGapSeconds
        self.enableGlossaryOverrides = try container.decodeIfPresent(Bool.self, forKey: .enableGlossaryOverrides) ?? defaults.enableGlossaryOverrides
        self.bilingualLayout = try container.decodeIfPresent(AISubtitleBilingualLayout.self, forKey: .bilingualLayout) ?? defaults.bilingualLayout
        self.stylePreset = try container.decodeIfPresent(AISubtitleStylePreset.self, forKey: .stylePreset) ?? defaults.stylePreset
        self.timingSync = try container.decodeIfPresent(AISubtitleTimingSyncConfig.self, forKey: .timingSync) ?? defaults.timingSync
        self.enablePunctuationNormalization = try container.decodeIfPresent(Bool.self, forKey: .enablePunctuationNormalization) ?? defaults.enablePunctuationNormalization
        self.enableSpeakerLabeling = try container.decodeIfPresent(Bool.self, forKey: .enableSpeakerLabeling) ?? defaults.enableSpeakerLabeling
        self.enableProfanityFilter = try container.decodeIfPresent(Bool.self, forKey: .enableProfanityFilter) ?? defaults.enableProfanityFilter
        self.blockedSpoilerTerms = try container.decodeIfPresent([String].self, forKey: .blockedSpoilerTerms) ?? defaults.blockedSpoilerTerms
        self.maskStyle = try container.decodeIfPresent(AISubtitleMaskStyle.self, forKey: .maskStyle) ?? defaults.maskStyle
    }
}

/// Real-time AI subtitle cue rendered over the video player.
public struct AISubtitleCue: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let originalText: String
    public let translatedText: String?
    public let timestamp: TimeInterval
    public let endTimestamp: TimeInterval?
    public let speakerLabel: String?

    public init(
        id: UUID = UUID(),
        originalText: String,
        translatedText: String? = nil,
        timestamp: TimeInterval,
        endTimestamp: TimeInterval? = nil,
        speakerLabel: String? = nil
    ) {
        self.id = id
        self.originalText = originalText
        self.translatedText = translatedText
        self.timestamp = timestamp
        self.endTimestamp = endTimestamp
        self.speakerLabel = speakerLabel
    }
}

/// Incremental inverted token/bigram index enabling O(k) live transcript search instead of O(N) full scans.
public struct AISubtitleTranscriptIndex: Sendable {
    private var lowercasedByID: [UUID: String] = [:]
    private var tokenPostings: [String: Set<UUID>] = [:]
    private var bigramPostings: [String: Set<UUID>] = [:]

    public init() {}

    public mutating func upsert(_ cue: AISubtitleCue) {
        remove(id: cue.id)
        let combined: String
        if let translated = cue.translatedText, !translated.isEmpty {
            combined = "\(cue.originalText)\n\(translated)".lowercased()
        } else {
            combined = cue.originalText.lowercased()
        }
        lowercasedByID[cue.id] = combined
        for token in Self.extractTokens(combined) {
            tokenPostings[token, default: []].insert(cue.id)
        }
        for bigram in Self.extractBigrams(combined) {
            bigramPostings[bigram, default: []].insert(cue.id)
        }
    }

    public mutating func remove(id: UUID) {
        guard let old = lowercasedByID.removeValue(forKey: id) else { return }
        for token in Self.extractTokens(old) {
            tokenPostings[token]?.remove(id)
            if tokenPostings[token]?.isEmpty == true {
                tokenPostings.removeValue(forKey: token)
            }
        }
        for bigram in Self.extractBigrams(old) {
            bigramPostings[bigram]?.remove(id)
            if bigramPostings[bigram]?.isEmpty == true {
                bigramPostings.removeValue(forKey: bigram)
            }
        }
    }

    public mutating func removeAll() {
        lowercasedByID.removeAll(keepingCapacity: true)
        tokenPostings.removeAll(keepingCapacity: true)
        bigramPostings.removeAll(keepingCapacity: true)
    }

    /// Returns candidate matching cue IDs using inverted bigram/token intersections plus exact substring check.
    public func matchingIDs(for query: String) -> Set<UUID> {
        let lowered = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lowered.isEmpty else { return Set(lowercasedByID.keys) }

        let bigrams = Self.extractBigrams(lowered)
        var candidates: Set<UUID>?
        if !bigrams.isEmpty {
            for bg in bigrams {
                guard let posting = bigramPostings[bg] else { return [] }
                if let current = candidates {
                    candidates = current.intersection(posting)
                } else {
                    candidates = posting
                }
                if candidates?.isEmpty == true { return [] }
            }
        } else {
            // Single-character query fallback against cached lowercased text.
            var matches = Set<UUID>()
            for (id, text) in lowercasedByID where text.contains(lowered) {
                matches.insert(id)
            }
            return matches
        }

        guard let narrowed = candidates else { return [] }
        var verified = Set<UUID>()
        for id in narrowed {
            if let text = lowercasedByID[id], text.contains(lowered) {
                verified.insert(id)
            }
        }
        return verified
    }

    private static func extractTokens(_ text: String) -> Set<String> {
        var result = Set<String>()
        for part in text.split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }) {
            if !part.isEmpty {
                result.insert(String(part))
            }
        }
        return result
    }

    private static func extractBigrams(_ text: String) -> Set<String> {
        let chars = Array(text)
        guard chars.count >= 2 else { return [] }
        var result = Set<String>()
        result.reserveCapacity(min(64, chars.count))
        for i in 0..<(chars.count - 1) {
            if chars[i].isWhitespace || chars[i + 1].isWhitespace { continue }
            result.insert(String([chars[i], chars[i + 1]]))
        }
        return result
    }
}

/// Bounded O(1) append/evict circular buffer for subtitle cues with timestamp-ordered invariant
/// (even across backward seeks) and O(log N) binary-search timestamp lookup.
public struct AISubtitleCueRingBuffer: Sendable {
    public let capacity: Int
    private var storage: [AISubtitleCue?]
    private var head: Int = 0
    public private(set) var count: Int = 0

    public init(capacity: Int = 2000) {
        let safeCap = max(16, capacity)
        self.capacity = safeCap
        self.storage = Array(repeating: nil, count: safeCap)
    }

    public var isEmpty: Bool { count == 0 }

    public var first: AISubtitleCue? {
        count > 0 ? self[0] : nil
    }

    public var last: AISubtitleCue? {
        count > 0 ? self[count - 1] : nil
    }

    public subscript(logicalIndex: Int) -> AISubtitleCue {
        precondition(logicalIndex >= 0 && logicalIndex < count, "Ring buffer index out of range")
        let physical = (head + logicalIndex) % capacity
        return storage[physical]!
    }

    /// O(1) append for monotonic timestamps with automatic oldest-element eviction when full.
    /// Maintains chronological sort order on backward seeks so O(log N) lookup never misses.
    @discardableResult
    public mutating func append(_ cue: AISubtitleCue) -> AISubtitleCue? {
        let safeCue: AISubtitleCue
        if !cue.timestamp.isFinite {
            safeCue = AISubtitleCue(
                id: cue.id,
                originalText: cue.originalText,
                translatedText: cue.translatedText,
                timestamp: last?.timestamp ?? 0.0,
                endTimestamp: cue.endTimestamp,
                speakerLabel: cue.speakerLabel
            )
        } else {
            safeCue = cue
        }

        var evicted: AISubtitleCue?
        if count < capacity {
            let tail = (head + count) % capacity
            storage[tail] = safeCue
            count += 1
        } else {
            evicted = storage[head]
            storage[head] = safeCue
            head = (head + 1) % capacity
        }

        // Fast path: already sorted (99.9% of live playback). Bubble backward only on backward seek.
        if count >= 2 && self[count - 1].timestamp < self[count - 2].timestamp {
            var idx = count - 1
            while idx > 0 {
                let curPhys = (head + idx) % capacity
                let prevPhys = (head + idx - 1) % capacity
                guard let cur = storage[curPhys], let prev = storage[prevPhys], cur.timestamp < prev.timestamp else {
                    break
                }
                storage[curPhys] = prev
                storage[prevPhys] = cur
                idx -= 1
            }
        }
        return evicted
    }

    /// Replaces the cue matching `id` searching from most recent backwards; returns `true` if updated.
    @discardableResult
    public mutating func update(id: UUID, with updated: AISubtitleCue) -> Bool {
        guard count > 0 else { return false }
        var idx = count - 1
        while idx >= 0 {
            let physical = (head + idx) % capacity
            if storage[physical]?.id == id {
                storage[physical] = updated
                return true
            }
            idx -= 1
        }
        return false
    }

    public mutating func removeAll() {
        storage = Array(repeating: nil, count: capacity)
        head = 0
        count = 0
    }

    /// Returns all buffered cues in chronological order.
    public func orderedArray() -> [AISubtitleCue] {
        guard count > 0 else { return [] }
        var out: [AISubtitleCue] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            out.append(self[i])
        }
        return out
    }

    /// O(log N) binary-search lookup returning the active cue at `playbackTime`
    /// (whose `[timestamp, endTimestamp ?? timestamp + defaultDuration]` covers `playbackTime`).
    public func cue(at playbackTime: TimeInterval, defaultDuration: TimeInterval = 3.0) -> AISubtitleCue? {
        guard count > 0, playbackTime.isFinite else { return nil }
        // Find rightmost index with timestamp <= playbackTime.
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if self[mid].timestamp <= playbackTime {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let candidateIdx = lo - 1
        guard candidateIdx >= 0 else { return nil }
        let candidate = self[candidateIdx]
        let nextStart = (candidateIdx + 1 < count) ? self[candidateIdx + 1].timestamp : nil
        let effectiveEnd: TimeInterval
        if let explicitEnd = candidate.endTimestamp, explicitEnd.isFinite, explicitEnd > candidate.timestamp {
            effectiveEnd = explicitEnd
        } else if let nextStart, nextStart > candidate.timestamp {
            effectiveEnd = min(candidate.timestamp + defaultDuration, nextStart)
        } else {
            effectiveEnd = candidate.timestamp + defaultDuration
        }
        return playbackTime <= effectiveEnd ? candidate : nil
    }
}

/// O(1) LRU cache for translated subtitle sentences, eliminating redundant Apple Translation calls
/// on repeated dialogue, loops, or seeks.
public struct AISubtitleTranslationLRUCache: Sendable {
    private struct Node: Sendable {
        var key: String
        var value: String
        var prev: Int
        var next: Int
    }

    public let capacity: Int
    private var nodes: [Node] = []
    private var freeIndices: [Int] = []
    private var map: [String: Int] = [:]
    private var head: Int = -1
    private var tail: Int = -1

    public private(set) var hits: Int = 0
    public private(set) var misses: Int = 0

    public init(capacity: Int = 512) {
        self.capacity = max(16, capacity)
        self.map.reserveCapacity(self.capacity)
    }

    public var count: Int { map.count }

    public mutating func get(_ key: String) -> String? {
        guard let idx = map[key] else {
            misses += 1
            return nil
        }
        hits += 1
        moveToFront(idx)
        return nodes[idx].value
    }

    public mutating func put(_ value: String, forKey key: String) {
        if let idx = map[key] {
            nodes[idx].value = value
            moveToFront(idx)
            return
        }

        let newIdx: Int
        if map.count >= capacity, tail != -1 {
            // Evict LRU tail and reuse its node slot.
            let evictedIdx = tail
            map.removeValue(forKey: nodes[evictedIdx].key)
            detach(evictedIdx)
            nodes[evictedIdx] = Node(key: key, value: value, prev: -1, next: -1)
            newIdx = evictedIdx
        } else if let recycled = freeIndices.popLast() {
            nodes[recycled] = Node(key: key, value: value, prev: -1, next: -1)
            newIdx = recycled
        } else {
            newIdx = nodes.count
            nodes.append(Node(key: key, value: value, prev: -1, next: -1))
        }

        map[key] = newIdx
        attachAtFront(newIdx)
    }

    public mutating func removeAll() {
        nodes.removeAll(keepingCapacity: true)
        freeIndices.removeAll(keepingCapacity: true)
        map.removeAll(keepingCapacity: true)
        head = -1
        tail = -1
    }

    private mutating func moveToFront(_ idx: Int) {
        guard idx != head else { return }
        detach(idx)
        attachAtFront(idx)
    }

    private mutating func detach(_ idx: Int) {
        let p = nodes[idx].prev
        let n = nodes[idx].next
        if p != -1 {
            nodes[p].next = n
        } else {
            head = n
        }
        if n != -1 {
            nodes[n].prev = p
        } else {
            tail = p
        }
        nodes[idx].prev = -1
        nodes[idx].next = -1
    }

    private mutating func attachAtFront(_ idx: Int) {
        nodes[idx].prev = -1
        nodes[idx].next = head
        if head != -1 {
            nodes[head].prev = idx
        } else {
            tail = idx
        }
        head = idx
    }
}

/// Thread-safe lock-protected holder for `SFSpeechAudioBufferRecognitionRequest` so real-time
/// audio tap callbacks can feed PCM buffers without hopping to `@MainActor`.
private final class SpeechAudioRequestBox: @unchecked Sendable {
    private let lock = NSLock()
    #if canImport(Speech) && os(iOS)
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func set(_ newRequest: SFSpeechAudioBufferRecognitionRequest?) {
        lock.withLock {
            request?.endAudio()
            request = newRequest
        }
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            request?.append(buffer)
        }
    }
    #endif
}

/// Lock-protected monotonic sequence counter preventing out-of-order partial Speech task delivery.
private final class SpeechCallbackSequenceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var seq: UInt64 = 0

    func next() -> UInt64 {
        lock.withLock {
            seq &+= 1
            return seq
        }
    }
}

/// Manages Apple on-device Speech recognition models, Translation availability, rolling-session
/// continuity, glossary overrides, LRU translation cache, incremental search index, and live captions.
@MainActor
public final class AppleAISubtitleManager: ObservableObject {
    public static let shared = AppleAISubtitleManager()

    /// Whether Apple's on-device Speech recognition framework is supported on the current OS.
    public static var isOnDeviceSpeechSupported: Bool {
        #if canImport(Speech) && os(iOS)
        return true
        #else
        return false
        #endif
    }

    @Published public var settings: AISubtitleSettings {
        didSet {
            if oldValue.targetLanguage != settings.targetLanguage
                || oldValue.preferredSourceLanguage != settings.preferredSourceLanguage {
                handleTranslationLanguageChanged()
            }
            if oldValue.enableProfanityFilter != settings.enableProfanityFilter
                || oldValue.blockedSpoilerTerms != settings.blockedSpoilerTerms
                || oldValue.maskStyle != settings.maskStyle {
                rebuildMaskFilter()
            }
            persist()
        }
    }
    @Published public private(set) var modelStates: [AISubtitleSourceLanguage: AIModelDownloadState] = [:]
    @Published public private(set) var activeCue: AISubtitleCue?
    @Published public private(set) var cueHistory: [AISubtitleCue] = []
    @Published public private(set) var isRecognizing = false
    @Published public private(set) var statusMessage: String?

    private let defaults: UserDefaults
    private let glossaryStore: AISubtitleGlossaryStore?
    private let storageKey = "plozz.appleai.subtitle.settings.v1"
    private var activeSourceLanguage: AISubtitleSourceLanguage = .enUS
    private var segmentRolloverTask: Task<Void, Never>?
    private var errorRecoveryTask: Task<Void, Never>?
    private var lastTranslatedSourceText: String = ""
    private var recognitionGeneration: UInt64 = 0
    private var lastProcessedCallbackSeq: UInt64 = 0
    private var translationEpoch: UInt64 = 0
    private var downloadGenerations: [AISubtitleSourceLanguage: UInt64] = [:]
    private var userDeletedModels: Set<AISubtitleSourceLanguage> = []
    private var consecutiveErrorCount: Int = 0
    private let maxConsecutiveRecognitionErrors = 5

    // Rolling-session continuity state (P07)
    private var previousSegmentCommittedText: String = ""
    private var lastSpeechActivityDate: Date?
    private var currentSegmentStartTimestamp: TimeInterval?
    private var playbackTimeProvider: (() -> TimeInterval)?

    // Fast structures: O(1) ring buffer + O(log N) lookup + O(1) LRU translation cache + O(k) inverted index
    private var cueRingBuffer = AISubtitleCueRingBuffer(capacity: 2000)
    private var cueIndexByID: [UUID: Int] = [:]
    private var transcriptIndex = AISubtitleTranscriptIndex()
    private var translationCache = AISubtitleTranslationLRUCache(capacity: 512)

    // Subtitle post-processing pipelines (N041..N043)
    private var speakerLabeler = AISubtitleSpeakerLabeler()
    private let textNormalizer = AISubtitleTextNormalizer()
    private var maskFilter = AISubtitleContentMaskFilter()

    // Thread-safe audio ingestion box (nonisolated access for real-time audio taps)
    private let speechRequestBox = SpeechAudioRequestBox()

    #if canImport(Speech) && os(iOS)
    private var recognitionTask: SFSpeechRecognitionTask?
    #endif

    public init(
        defaults: UserDefaults = .standard,
        glossaryStore: AISubtitleGlossaryStore? = nil
    ) {
        self.defaults = defaults
        self.glossaryStore = glossaryStore ?? (defaults === UserDefaults.standard ? AISubtitleGlossaryStore.shared : nil)
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(AISubtitleSettings.self, from: data) {
            self.settings = decoded
        } else {
            self.settings = AISubtitleSettings()
        }
        rebuildMaskFilter()
        refreshModelAvailability()
    }

    /// Effective source language for translation (honors explicit `startLiveRecognition` override).
    public var effectiveSourceLanguage: AISubtitleSourceLanguage {
        isRecognizing ? activeSourceLanguage : settings.preferredSourceLanguage
    }

    /// Monotonic epoch incremented whenever translation language settings change.
    public var currentTranslationEpoch: UInt64 {
        translationEpoch
    }

    /// Translation cache telemetry (hits, misses, stored count).
    public var translationCacheStats: (hits: Int, misses: Int, count: Int) {
        (translationCache.hits, translationCache.misses, translationCache.count)
    }

    /// Script-aware same-language comparison: treats `zh-CN`/`zh-Hans` vs `zh-Hant`/`zh-HK` as distinct targets!
    public static func areSameLanguage(sourceLocaleID: String, targetLocaleID: String) -> Bool {
        let src = sourceLocaleID.replacingOccurrences(of: "_", with: "-").lowercased()
        let dst = targetLocaleID.replacingOccurrences(of: "_", with: "-").lowercased()
        if src == dst { return true }
        let srcLang = src.split(separator: "-").first.map(String.init) ?? src
        let dstLang = dst.split(separator: "-").first.map(String.init) ?? dst
        guard srcLang == dstLang else { return false }
        // Chinese script distinction: Simplified (zh-cn / zh-hans) != Traditional (zh-hant / zh-hk / zh-tw)
        if srcLang == "zh" {
            let srcTraditional = src.contains("hant") || src.contains("hk") || src.contains("tw") || src.contains("mo")
            let dstTraditional = dst.contains("hant") || dst.contains("hk") || dst.contains("tw") || dst.contains("mo")
            return srcTraditional == dstTraditional
        }
        return true
    }

    public func refreshModelAvailability() {
        var states: [AISubtitleSourceLanguage: AIModelDownloadState] = [:]
        #if canImport(Speech) && os(iOS)
        for lang in AISubtitleSourceLanguage.allCases {
            if userDeletedModels.contains(lang) {
                states[lang] = .notDownloaded
                continue
            }
            var isAvailableLocally = settings.downloadedModelRawValues.contains(lang.rawValue)
            if let recognizer = SFSpeechRecognizer(locale: lang.locale),
               recognizer.supportsOnDeviceRecognition {
                isAvailableLocally = true
            }
            states[lang] = isAvailableLocally ? .downloaded : .notDownloaded
        }
        #else
        for lang in AISubtitleSourceLanguage.allCases {
            states[lang] = .notDownloaded
        }
        #endif
        modelStates = states
    }

    /// Requests system-managed on-device speech asset availability for a language.
    public func downloadModel(for language: AISubtitleSourceLanguage) async {
        let nextGen = (downloadGenerations[language] ?? 0) &+ 1
        downloadGenerations[language] = nextGen
        userDeletedModels.remove(language)
        modelStates[language] = .downloading
        statusMessage = "正在请求系统下载 \(language.displayName) 离线识别模型…"

        #if canImport(Speech) && os(iOS)
        let authStatus = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        // Abort if cancelled or superseded by a newer delete/download call.
        guard !Task.isCancelled, downloadGenerations[language] == nextGen else { return }
        guard authStatus == .authorized else {
            modelStates[language] = .notDownloaded
            statusMessage = "请在系统设置中授予语音识别权限以启用离线 AI 字幕"
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: language.locale) else {
            modelStates[language] = .notDownloaded
            statusMessage = "当前系统不支持 \(language.displayName) 语音识别"
            return
        }
        if !recognizer.supportsOnDeviceRecognition {
            modelStates[language] = .notDownloaded
            statusMessage = "请在系统设置 -> 键盘/听写中下载 \(language.displayName) 离线语言包"
            return
        }
        settings.downloadedModelRawValues.insert(language.rawValue)
        modelStates[language] = .downloaded
        statusMessage = nil
        #else
        guard !Task.isCancelled, downloadGenerations[language] == nextGen else { return }
        modelStates[language] = .notDownloaded
        statusMessage = "当前平台不支持系统离线语音识别模型下载"
        #endif
    }

    public func deleteModel(for language: AISubtitleSourceLanguage) {
        downloadGenerations[language] = (downloadGenerations[language] ?? 0) &+ 1
        userDeletedModels.insert(language)
        settings.downloadedModelRawValues.remove(language.rawValue)
        modelStates[language] = .notDownloaded
    }

    /// Starts offline on-device recognition with automatic 50-second rolling session renewal,
    /// overlap deduplication, silence-gap segmentation, and bounded exponential error backoff.
    public func startLiveRecognition(
        sourceLanguage: AISubtitleSourceLanguage? = nil,
        playbackTimeProvider: (() -> TimeInterval)? = nil
    ) {
        stopLiveRecognition()
        let lang = sourceLanguage ?? settings.preferredSourceLanguage
        activeSourceLanguage = lang
        self.playbackTimeProvider = playbackTimeProvider
        consecutiveErrorCount = 0
        previousSegmentCommittedText = ""
        lastSpeechActivityDate = nil
        currentSegmentStartTimestamp = nil
        speakerLabeler.reset()
        beginRecognitionSegment(language: lang)
        scheduleSegmentRollover()
    }

    private func beginRecognitionSegment(language: AISubtitleSourceLanguage) {
        #if canImport(Speech) && os(iOS)
        recognitionGeneration &+= 1
        lastProcessedCallbackSeq = 0
        let generation = recognitionGeneration
        errorRecoveryTask?.cancel()
        errorRecoveryTask = nil
        speechRequestBox.set(nil)
        recognitionTask?.cancel()
        recognitionTask = nil

        let authStatus = SFSpeechRecognizer.authorizationStatus()
        guard authStatus == .authorized || authStatus == .notDetermined else {
            isRecognizing = false
            statusMessage = "语音识别权限未授予，请在系统设置中允许访问语音识别"
            return
        }
        guard let recognizer = SFSpeechRecognizer(locale: language.locale) else {
            isRecognizing = false
            statusMessage = "当前系统不支持 \(language.displayName) 离线识别"
            return
        }
        guard recognizer.isAvailable else {
            isRecognizing = false
            statusMessage = "\(language.displayName) 语音识别服务暂不可用"
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            isRecognizing = false
            statusMessage = "\(language.displayName) 离线识别模型尚未就绪，为保护隐私已暂停网络识别"
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        speechRequestBox.set(request)
        self.isRecognizing = true
        self.statusMessage = nil

        let seqBox = SpeechCallbackSequenceBox()
        self.recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            let seq = seqBox.next()
            let transcript = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let errorMessage = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.recognitionGeneration == generation else { return }
                guard seq > self.lastProcessedCallbackSeq else { return }
                self.lastProcessedCallbackSeq = seq
                if let transcript {
                    self.consecutiveErrorCount = 0
                    self.handleRecognizedTranscript(transcript, isFinal: isFinal)
                }
                if let errorMessage, self.isRecognizing {
                    self.handleRecognitionError(errorMessage, generation: generation)
                }
            }
        }
        #else
        isRecognizing = false
        statusMessage = "当前平台不支持系统离线语音识别"
        #endif
    }

    private func handleRecognizedTranscript(_ rawTranscript: String, isFinal: Bool) {
        let now = Date()
        let playbackNow = currentPlaybackTimestamp(fallback: now)

        // Silence-gap segmentation (P07): if speaker paused beyond configured threshold,
        // commit the previous active cue with an exact endTimestamp before starting the next cue.
        if let lastActivity = lastSpeechActivityDate,
           now.timeIntervalSince(lastActivity) >= settings.silenceGapSeconds,
           let pending = activeCue,
           pending.endTimestamp == nil {
            let finalized = AISubtitleCue(
                id: pending.id,
                originalText: pending.originalText,
                translatedText: pending.translatedText,
                timestamp: pending.timestamp,
                endTimestamp: max(pending.timestamp + 0.5, playbackNow),
                speakerLabel: pending.speakerLabel
            )
            appendCueToHistory(finalized)
            previousSegmentCommittedText = finalized.originalText
            currentSegmentStartTimestamp = playbackNow
        }
        lastSpeechActivityDate = now

        // Deduplicate full cumulative prefix + boundary overlap across silence gaps & 50s rolling restarts.
        let deduped = Self.deduplicateSegmentOverlap(
            previousText: previousSegmentCommittedText,
            nextText: rawTranscript
        )
        let trimmed = deduped.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let postProcessed = postProcessText(trimmed, scope: .original, languageCode: activeSourceLanguage.rawValue)
        let cachedTrans = cachedTranslation(for: postProcessed)
        let cueStart = currentSegmentStartTimestamp ?? playbackNow
        if currentSegmentStartTimestamp == nil {
            currentSegmentStartTimestamp = cueStart
        }

        // Preserve stable UUID & speaker label while the same utterance refines, avoiding TranslationSession thrash.
        let cueID: UUID
        let speaker: String?
        if let existing = activeCue, !isFinal,
           (postProcessed.hasPrefix(existing.originalText) || existing.originalText.hasPrefix(postProcessed)) {
            cueID = existing.id
            speaker = existing.speakerLabel
        } else {
            cueID = UUID()
            speaker = settings.enableSpeakerLabeling
                ? speakerLabeler.assignSpeaker(text: postProcessed, timestamp: cueStart)
                : nil
        }

        let cue = AISubtitleCue(
            id: cueID,
            originalText: postProcessed,
            translatedText: cachedTrans,
            timestamp: cueStart,
            endTimestamp: isFinal ? max(cueStart + 0.6, playbackNow) : nil,
            speakerLabel: speaker
        )
        self.activeCue = cue

        if isFinal {
            appendCueToHistory(cue)
            previousSegmentCommittedText = postProcessed
            currentSegmentStartTimestamp = nil
        }
    }

    private func handleRecognitionError(_ message: String, generation: UInt64) {
        consecutiveErrorCount += 1
        if consecutiveErrorCount > maxConsecutiveRecognitionErrors {
            statusMessage = "离线语音识别连续失败，已自动暂停：\(message)"
            stopLiveRecognition()
            return
        }
        // Exponential backoff (0.5s, 1s, 2s, 4s, 8s) prevents infinite tight restart loops (B16).
        let delaySeconds = min(8.0, 0.5 * pow(2.0, Double(consecutiveErrorCount - 1)))
        statusMessage = "语音识别重连中（第 \(consecutiveErrorCount) 次）…"
        errorRecoveryTask?.cancel()
        errorRecoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, self.isRecognizing, self.recognitionGeneration == generation, !Task.isCancelled else { return }
            self.beginRecognitionSegment(language: self.activeSourceLanguage)
        }
    }

    private func scheduleSegmentRollover() {
        segmentRolloverTask?.cancel()
        segmentRolloverTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 50_000_000_000)
                guard let self, self.isRecognizing, !Task.isCancelled else { break }
                if let current = self.activeCue {
                    self.appendCueToHistory(current)
                    self.previousSegmentCommittedText = current.originalText
                }
                self.currentSegmentStartTimestamp = nil
                self.beginRecognitionSegment(language: self.activeSourceLanguage)
            }
        }
    }

    private func currentPlaybackTimestamp(fallback: Date) -> TimeInterval {
        if let provided = playbackTimeProvider?(), provided.isFinite, provided >= 0 {
            return provided
        }
        return fallback.timeIntervalSince1970
    }

    /// Removes duplicated cumulative prefixes and boundary words/characters when a silence gap or
    /// 50s rolling Speech segment overlaps the prior committed text.
    public static func deduplicateSegmentOverlap(previousText: String, nextText: String) -> String {
        let prev = previousText.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = nextText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prev.isEmpty, !next.isEmpty else { return next }
        if prev.caseInsensitiveCompare(next) == .orderedSame {
            return ""
        }

        // 0. Full cumulative prefix match (handles Apple Speech returning entire prior utterance after a silence pause).
        if next.count > prev.count {
            let prefixRange = next.startIndex..<next.index(next.startIndex, offsetBy: prev.count)
            if next[prefixRange].caseInsensitiveCompare(prev) == .orderedSame {
                let remainder = String(next[prefixRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return remainder
            }
        }

        // 1. Word-level suffix-prefix overlap (English / European languages).
        let prevWords = prev.split(whereSeparator: \.isWhitespace)
        let nextWords = next.split(whereSeparator: \.isWhitespace)
        if prevWords.count >= 1 && nextWords.count >= 2 {
            let maxOverlap = min(24, min(prevWords.count, nextWords.count))
            for k in stride(from: maxOverlap, through: 1, by: -1) {
                var matches = true
                for i in 0..<k {
                    if prevWords[prevWords.count - k + i].lowercased() != nextWords[i].lowercased() {
                        matches = false
                        break
                    }
                }
                if matches {
                    return nextWords.dropFirst(k).joined(separator: " ")
                }
            }
        }

        // 2. Character-level suffix-prefix overlap (CJK / non-space scripts, minimum 2 chars to avoid false trims).
        let prevChars = Array(prev)
        let nextChars = Array(next)
        let maxCharOverlap = min(32, min(prevChars.count, nextChars.count))
        if maxCharOverlap >= 2 {
            for k in stride(from: maxCharOverlap, through: 2, by: -1) {
                var matches = true
                for i in 0..<k {
                    if prevChars[prevChars.count - k + i] != nextChars[i] {
                        matches = false
                        break
                    }
                }
                if matches {
                    return String(nextChars.dropFirst(k)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        return next
    }

    /// Returns whether the current cue needs a fresh translation pass (checks script-aware same-language guard + LRU cache).
    public func shouldTranslateCurrentCue() -> Bool {
        guard let cue = activeCue, !cue.originalText.isEmpty, cue.translatedText == nil else { return false }
        if Self.areSameLanguage(
            sourceLocaleID: effectiveSourceLanguage.rawValue,
            targetLocaleID: settings.targetLanguage.resolvedLocaleIdentifier
        ) {
            return false
        }
        // Check O(1) LRU translation cache before triggering Apple Translation.
        if let cached = cachedTranslation(for: cue.originalText) {
            applyTranslatedText(
                cached,
                for: cue.id,
                expectedEpoch: translationEpoch,
                expectedOriginalText: cue.originalText
            )
            return false
        }
        return cue.originalText != lastTranslatedSourceText
    }

    /// Looks up a previously translated sentence in the O(1) LRU cache for the active language pair.
    public func cachedTranslation(for sourceText: String) -> String? {
        let key = translationCacheKey(for: sourceText)
        return translationCache.get(key)
    }

    /// Records a recognized cue as the active cue (applying normalization, glossary, mask & speaker label)
    /// and appends it to the ring buffer & incremental search index.
    public func recordCue(_ cue: AISubtitleCue) {
        let processedOriginal = postProcessText(cue.originalText, scope: .original, languageCode: effectiveSourceLanguage.rawValue)
        let processedTranslated = cue.translatedText.map {
            postProcessText($0, scope: .translated, languageCode: settings.targetLanguage.resolvedLocaleIdentifier)
        }
        let speaker: String?
        if let explicit = cue.speakerLabel {
            speaker = explicit
        } else if settings.enableSpeakerLabeling {
            speaker = speakerLabeler.assignSpeaker(
                text: processedOriginal,
                timestamp: cue.timestamp,
                endTimestamp: cue.endTimestamp
            )
        } else {
            speaker = nil
        }
        let processed = AISubtitleCue(
            id: cue.id,
            originalText: processedOriginal,
            translatedText: processedTranslated,
            timestamp: cue.timestamp,
            endTimestamp: cue.endTimestamp,
            speakerLabel: speaker
        )
        activeCue = processed
        appendCueToHistory(processed)
    }

    /// O(log N) binary-search lookup for the active subtitle cue at a given playback timestamp,
    /// honoring global timing offset & drift sync (`settings.timingSync`).
    public func lookupCue(at playbackTime: TimeInterval, defaultDuration: TimeInterval = 3.0) -> AISubtitleCue? {
        let rawQueryTime = settings.timingSync.isIdentity
            ? playbackTime
            : settings.timingSync.rawTime(forPlaybackTime: playbackTime)
        return cueRingBuffer.cue(at: rawQueryTime, defaultDuration: defaultDuration)
    }

    /// Searches recorded cues via the O(k) incremental inverted transcript index across original & translated text.
    public func searchCues(query: String) -> [AISubtitleCue] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return cueHistory }
        let matchedIDs = transcriptIndex.matchingIDs(for: trimmed)
        guard !matchedIDs.isEmpty else { return [] }
        return cueHistory.filter { matchedIDs.contains($0.id) }
    }

    /// N048: Performs find-and-replace across live transcript cues, updating ring buffer, active cue, and index.
    /// Returns the number of modified cues.
    @discardableResult
    public func replaceInTranscript(
        find: String,
        replaceWith replacement: String,
        scope: AISubtitleGlossaryScope = .both,
        caseSensitive: Bool = false
    ) -> Int {
        let target = find.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return 0 }
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var modifiedCount = 0

        for idx in cueHistory.indices {
            let cue = cueHistory[idx]
            let newOrig: String
            if scope == .both || scope == .original {
                newOrig = cue.originalText.replacingOccurrences(of: target, with: replacement, options: options)
            } else {
                newOrig = cue.originalText
            }
            let newTrans: String?
            if scope == .both || scope == .translated {
                newTrans = cue.translatedText?.replacingOccurrences(of: target, with: replacement, options: options)
            } else {
                newTrans = cue.translatedText
            }
            if newOrig != cue.originalText || newTrans != cue.translatedText {
                let updated = AISubtitleCue(
                    id: cue.id,
                    originalText: newOrig,
                    translatedText: newTrans,
                    timestamp: cue.timestamp,
                    endTimestamp: cue.endTimestamp,
                    speakerLabel: cue.speakerLabel
                )
                cueHistory[idx] = updated
                cueRingBuffer.update(id: cue.id, with: updated)
                transcriptIndex.upsert(updated)
                if activeCue?.id == cue.id {
                    activeCue = updated
                }
                modifiedCount += 1
            }
        }
        return modifiedCount
    }

    /// Clears captured subtitle history, search index, and active cue.
    public func clearHistory() {
        cueRingBuffer.removeAll()
        cueHistory = []
        cueIndexByID.removeAll(keepingCapacity: true)
        transcriptIndex.removeAll()
        activeCue = nil
        previousSegmentCommittedText = ""
        speakerLabeler.reset()
    }

    /// Exports captured AI subtitle history in the specified format (SRT, WebVTT, or ASS).
    public func export(format: AISubtitleExportFormat) -> String {
        switch format {
        case .srt: return exportSRT()
        case .webVTT: return exportWebVTT()
        case .ass: return exportASS()
        }
    }

    /// Exports captured AI subtitle history as standard `.srt` text with non-overlapping monotonic timings.
    public func exportSRT() -> String {
        let timed = resolvedExportTimings()
        guard !timed.isEmpty else { return "" }
        return timed.enumerated().map { index, item in
            let body = formattedCueBody(item.cue, lineBreak: "\n")
            return "\(index + 1)\n\(Self.formatSRTTime(item.start)) --> \(Self.formatSRTTime(item.end))\n\(body)\n"
        }.joined(separator: "\n")
    }

    /// Exports captured AI subtitle history as standard `.vtt` (WebVTT) text.
    public func exportWebVTT() -> String {
        let timed = resolvedExportTimings()
        guard !timed.isEmpty else { return "WEBVTT\n" }
        let blocks = timed.enumerated().map { index, item in
            let body = formattedCueBody(item.cue, lineBreak: "\n")
            return "\(index + 1)\n\(Self.formatVTTTime(item.start)) --> \(Self.formatVTTTime(item.end))\n\(body)"
        }.joined(separator: "\n\n")
        return "WEBVTT\n\n\(blocks)\n"
    }

    /// Exports captured AI subtitle history as styled `.ass` (Advanced SubStation Alpha) text.
    public func exportASS(title: String = "Plozz AI Subtitles") -> String {
        let timed = resolvedExportTimings()
        var lines: [String] = [
            "[Script Info]",
            "Title: \(title)",
            "ScriptType: v4.00+",
            "PlayResX: 1920",
            "PlayResY: 1080",
            "WrapStyle: 0",
            "",
            "[V4+ Styles]",
            "Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding",
            "Style: Default,PingFang SC,54,&H00FFFFFF,&H000000FF,&H00000000,&H80000000,0,0,0,0,100,100,0,0,1,2.5,1,2,40,40,48,1",
            "",
            "[Events]",
            "Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text"
        ]
        for item in timed {
            let actor = item.cue.speakerLabel?.replacingOccurrences(of: ",", with: " ") ?? ""
            let body = formattedCueBody(item.cue, lineBreak: "\\N")
                .replacingOccurrences(of: "\r\n", with: "\\N")
                .replacingOccurrences(of: "\n", with: "\\N")
            lines.append("Dialogue: 0,\(Self.formatASSTime(item.start)),\(Self.formatASSTime(item.end)),Default,\(actor),0,0,0,,\(body)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func resolvedExportTimings() -> [(cue: AISubtitleCue, start: TimeInterval, end: TimeInterval)] {
        guard !cueHistory.isEmpty else { return [] }
        let firstTime = cueHistory.first?.timestamp ?? 0
        // Only rebase epoch wall-clock timestamps (>= 1e9); preserve media playback timestamps directly.
        let baseOffset: TimeInterval = (firstTime.isFinite && firstTime >= 1_000_000_000) ? firstTime : 0.0
        let sync = settings.timingSync

        var result: [(cue: AISubtitleCue, start: TimeInterval, end: TimeInterval)] = []
        result.reserveCapacity(cueHistory.count)

        for idx in cueHistory.indices {
            let cue = cueHistory[idx]
            let rebasedStart = cue.timestamp.isFinite ? max(0, cue.timestamp - baseOffset) : 0
            let syncedStart = sync.isIdentity ? rebasedStart : sync.adjustedTime(from: rebasedStart)
            let start = idx > 0 ? max(syncedStart, result[idx - 1].end) : syncedStart

            let defaultEnd: TimeInterval
            if let explicitEnd = cue.endTimestamp, explicitEnd.isFinite {
                let rebasedEnd = max(0, explicitEnd - baseOffset)
                let syncedEnd = sync.isIdentity ? rebasedEnd : sync.adjustedTime(from: rebasedEnd)
                defaultEnd = max(start + 0.5, syncedEnd)
            } else {
                defaultEnd = start + 3.0
            }

            let cappedEnd: TimeInterval
            if idx + 1 < cueHistory.count {
                let nextRaw = cueHistory[idx + 1].timestamp
                let nextRebased = nextRaw.isFinite ? max(0, nextRaw - baseOffset) : (rebasedStart + 3.0)
                let nextStart = sync.isIdentity ? nextRebased : sync.adjustedTime(from: nextRebased)
                if nextStart > start + 0.1 {
                    cappedEnd = min(defaultEnd, max(start + 0.1, nextStart - 0.05))
                } else {
                    cappedEnd = defaultEnd
                }
            } else {
                cappedEnd = defaultEnd
            }

            result.append((cue: cue, start: start, end: max(start + 0.1, cappedEnd)))
        }
        return result
    }

    private func formattedCueBody(_ cue: AISubtitleCue, lineBreak: String) -> String {
        let prefix = cue.speakerLabel.map { "[\($0)] " } ?? ""
        if let translated = cue.translatedText, !translated.isEmpty {
            let effectiveLayout: AISubtitleBilingualLayout
            if !settings.showBilingualSubtitles && settings.bilingualLayout == .topBottom {
                effectiveLayout = .targetOnly
            } else {
                effectiveLayout = settings.bilingualLayout
            }
            switch effectiveLayout {
            case .topBottom:
                return "\(prefix)\(translated)\(lineBreak)\(cue.originalText)"
            case .bottomTop:
                return "\(prefix)\(cue.originalText)\(lineBreak)\(translated)"
            case .sideBySide:
                return "\(prefix)\(cue.originalText) | \(translated)"
            case .targetOnly:
                return "\(prefix)\(translated)"
            case .sourceOnly:
                return "\(prefix)\(cue.originalText)"
            }
        }
        return "\(prefix)\(cue.originalText)"
    }

    private func appendCueToHistory(_ cue: AISubtitleCue) {
        guard !cue.originalText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        // O(1) in-place update when refining an already-recorded cue.
        if let existingIdx = cueIndexByID[cue.id], existingIdx < cueHistory.count, cueHistory[existingIdx].id == cue.id {
            cueRingBuffer.update(id: cue.id, with: cue)
            cueHistory[existingIdx] = cue
            transcriptIndex.upsert(cue)
            return
        }

        if let last = cueRingBuffer.last,
           last.originalText == cue.originalText,
           abs(cue.timestamp - last.timestamp) < 2.5 {
            return
        }

        let wasOutOfOrder = cueRingBuffer.last.map { cue.timestamp.isFinite && cue.timestamp < $0.timestamp } ?? false
        let evicted = cueRingBuffer.append(cue)
        if let evicted {
            transcriptIndex.remove(id: evicted.id)
        }
        transcriptIndex.upsert(cue)

        if wasOutOfOrder {
            // Rare backward seek: rebuild ordered snapshot & index map once.
            cueHistory = cueRingBuffer.orderedArray()
            rebuildCueIndexMap()
        } else {
            // Fast O(1) amortized append without copying up to 2,000 cues on every tick!
            if evicted != nil && !cueHistory.isEmpty {
                let removed = cueHistory.removeFirst()
                cueIndexByID.removeValue(forKey: removed.id)
                // Re-index indices after eviction only when ring buffer is saturated.
                cueHistory.append(cue)
                rebuildCueIndexMap()
            } else {
                cueIndexByID[cue.id] = cueHistory.count
                cueHistory.append(cue)
            }
        }
    }

    private func rebuildCueIndexMap() {
        cueIndexByID.removeAll(keepingCapacity: true)
        cueIndexByID.reserveCapacity(cueHistory.count)
        for (i, item) in cueHistory.enumerated() {
            cueIndexByID[item.id] = i
        }
    }

    private static func formatSRTTime(_ seconds: TimeInterval) -> String {
        let clamped = seconds.isFinite ? max(0, seconds) : 0
        let totalMs = Int((clamped * 1000.0).rounded())
        let ms = totalMs % 1000
        let totalSec = totalMs / 1000
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        return String(format: "%02d:%02d:%02d,%03d", h, m, s, ms)
    }

    private static func formatVTTTime(_ seconds: TimeInterval) -> String {
        formatSRTTime(seconds).replacingOccurrences(of: ",", with: ".")
    }

    private static func formatASSTime(_ seconds: TimeInterval) -> String {
        let clamped = seconds.isFinite ? max(0, seconds) : 0
        let totalCs = Int((clamped * 100.0).rounded())
        let cs = totalCs % 100
        let totalSec = totalCs / 100
        let h = totalSec / 3600
        let m = (totalSec % 3600) / 60
        let s = totalSec % 60
        return String(format: "%d:%02d:%02d.%02d", h, m, s, cs)
    }

    /// Feeds decoded PCM audio from the player's audio tap into the on-device speech recognizer.
    /// Safe to call directly from real-time audio threads without hopping to `@MainActor`.
    nonisolated public func appendAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        #if canImport(Speech) && os(iOS)
        speechRequestBox.append(buffer)
        #endif
    }

    /// Updates the translated line produced by Apple's `TranslationSession` (invoked from SwiftUI `.translationTask`).
    /// Guards against stale language epochs AND stale partial utterances (`expectedOriginalText`) so an older
    /// partial translation can never overwrite a refined utterance or poison its LRU cache key!
    public func applyTranslatedText(
        _ translated: String,
        for cueID: UUID,
        expectedEpoch: UInt64? = nil,
        expectedOriginalText: String? = nil
    ) {
        if let expectedEpoch, expectedEpoch != translationEpoch {
            return
        }
        let finalTranslated = postProcessText(
            translated,
            scope: .translated,
            languageCode: settings.targetLanguage.resolvedLocaleIdentifier
        )

        // Always cache valid translations under the exact source text that was translated.
        if let expectedOriginalText, !expectedOriginalText.isEmpty, !finalTranslated.isEmpty {
            translationCache.put(finalTranslated, forKey: translationCacheKey(for: expectedOriginalText))
        }

        var fallbackCacheSource: String?
        if let current = activeCue, current.id == cueID {
            if let expectedOriginalText, current.originalText != expectedOriginalText {
                // Active utterance already grew beyond the translated snapshot; do not overwrite.
                return
            }
            fallbackCacheSource = current.originalText
            lastTranslatedSourceText = current.originalText
            let updated = AISubtitleCue(
                id: current.id,
                originalText: current.originalText,
                translatedText: finalTranslated,
                timestamp: current.timestamp,
                endTimestamp: current.endTimestamp,
                speakerLabel: current.speakerLabel
            )
            activeCue = updated
            if let idx = cueIndexByID[cueID], idx < cueHistory.count, cueHistory[idx].id == cueID {
                cueRingBuffer.update(id: cueID, with: updated)
                cueHistory[idx] = updated
                transcriptIndex.upsert(updated)
            }
        } else if let idx = cueIndexByID[cueID], idx < cueHistory.count, cueHistory[idx].id == cueID {
            let existing = cueHistory[idx]
            if let expectedOriginalText, existing.originalText != expectedOriginalText {
                return
            }
            fallbackCacheSource = existing.originalText
            let updated = AISubtitleCue(
                id: existing.id,
                originalText: existing.originalText,
                translatedText: finalTranslated,
                timestamp: existing.timestamp,
                endTimestamp: existing.endTimestamp,
                speakerLabel: existing.speakerLabel
            )
            cueRingBuffer.update(id: cueID, with: updated)
            cueHistory[idx] = updated
            transcriptIndex.upsert(updated)
        }

        if expectedOriginalText == nil,
           let src = fallbackCacheSource,
           !src.isEmpty,
           !finalTranslated.isEmpty {
            translationCache.put(finalTranslated, forKey: translationCacheKey(for: src))
        }
    }

    public func stopLiveRecognition() {
        recognitionGeneration &+= 1
        lastProcessedCallbackSeq = 0
        segmentRolloverTask?.cancel()
        segmentRolloverTask = nil
        errorRecoveryTask?.cancel()
        errorRecoveryTask = nil
        #if canImport(Speech) && os(iOS)
        speechRequestBox.set(nil)
        recognitionTask?.cancel()
        recognitionTask = nil
        #endif
        isRecognizing = false
        activeCue = nil
        lastTranslatedSourceText = ""
        consecutiveErrorCount = 0
        currentSegmentStartTimestamp = nil
        lastSpeechActivityDate = nil
    }

    private func handleTranslationLanguageChanged() {
        translationEpoch &+= 1
        lastTranslatedSourceText = ""
        if let current = activeCue, current.translatedText != nil {
            activeCue = AISubtitleCue(
                id: current.id,
                originalText: current.originalText,
                translatedText: nil,
                timestamp: current.timestamp,
                endTimestamp: current.endTimestamp,
                speakerLabel: current.speakerLabel
            )
        }
    }

    private func rebuildMaskFilter() {
        maskFilter = AISubtitleContentMaskFilter(
            blockedTerms: settings.blockedSpoilerTerms,
            includeDefaultProfanity: settings.enableProfanityFilter,
            maskStyle: settings.maskStyle
        )
    }

    private func postProcessText(_ text: String, scope: AISubtitleGlossaryScope, languageCode: String?) -> String {
        var result = text
        if settings.enablePunctuationNormalization {
            result = textNormalizer.normalize(result, languageCode: languageCode)
        }
        result = applyGlossaryIfEnabled(result, scope: scope)
        if !maskFilter.isEmpty {
            result = maskFilter.mask(result)
        }
        return result
    }

    private func translationCacheKey(for sourceText: String) -> String {
        let normalized = sourceText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(effectiveSourceLanguage.rawValue)|\(settings.targetLanguage.resolvedLocaleIdentifier)|\(normalized)"
    }

    private func applyGlossaryIfEnabled(_ text: String, scope: AISubtitleGlossaryScope) -> String {
        guard settings.enableGlossaryOverrides, let glossaryStore, !glossaryStore.engine.isEmpty else {
            return text
        }
        return glossaryStore.apply(to: text, scope: scope)
    }

    private func applyGlossaryIfEnabled(_ cue: AISubtitleCue) -> AISubtitleCue {
        guard settings.enableGlossaryOverrides, let glossaryStore, !glossaryStore.engine.isEmpty else {
            return cue
        }
        return glossaryStore.apply(to: cue)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(settings) {
            defaults.set(data, forKey: storageKey)
        }
    }
}
