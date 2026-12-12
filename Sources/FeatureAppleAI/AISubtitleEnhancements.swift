import Foundation
import AVFoundation
import SwiftUI
#if canImport(Speech) && os(iOS)
import Speech
#endif

// MARK: - N041: Speaker-Change Heuristic Labeler

/// Lightweight heuristic speaker-turn detector labeling dialogue turns (`Speaker 1`, `Speaker 2`, ...)
/// from pause gaps, dialogue dash markers (`- ` / `— `), and question-answer turn transitions.
public struct AISubtitleSpeakerLabeler: Sendable {
    public var maxSpeakers: Int
    public var turnGapSeconds: TimeInterval
    public var labelPrefix: String

    public private(set) var currentSpeakerIndex: Int = 1
    private var lastCueEndTime: TimeInterval?
    private var lastCueEndedWithQuestion: Bool = false

    public init(
        maxSpeakers: Int = 4,
        turnGapSeconds: TimeInterval = 1.6,
        labelPrefix: String = "说话人"
    ) {
        self.maxSpeakers = max(2, min(8, maxSpeakers))
        self.turnGapSeconds = max(0.5, min(10.0, turnGapSeconds.isFinite ? turnGapSeconds : 1.6))
        self.labelPrefix = labelPrefix.isEmpty ? "Speaker" : labelPrefix
    }

    public mutating func reset() {
        currentSpeakerIndex = 1
        lastCueEndTime = nil
        lastCueEndedWithQuestion = false
    }

    /// Evaluates an incoming cue and returns the heuristic speaker label (`"说话人 1"`, etc.).
    public mutating func assignSpeaker(
        text: String,
        timestamp: TimeInterval,
        endTimestamp: TimeInterval? = nil
    ) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var switched = false

        // Explicit dialogue turn marker at start ("- ", "— ", "– ").
        if trimmed.hasPrefix("- ") || trimmed.hasPrefix("—") || trimmed.hasPrefix("– ") {
            switched = true
        } else if let prevEnd = lastCueEndTime, timestamp.isFinite {
            let gap = timestamp - prevEnd
            if gap >= turnGapSeconds {
                switched = true
            } else if lastCueEndedWithQuestion && gap >= 0.45 {
                switched = true
            }
        }

        if switched && lastCueEndTime != nil {
            currentSpeakerIndex = (currentSpeakerIndex % maxSpeakers) + 1
        }

        lastCueEndTime = (endTimestamp?.isFinite == true ? endTimestamp : nil) ?? (timestamp.isFinite ? timestamp + 1.5 : nil)
        lastCueEndedWithQuestion = trimmed.hasSuffix("?") || trimmed.hasSuffix("？")
        return "\(labelPrefix) \(currentSpeakerIndex)"
    }
}

// MARK: - N042: Punctuation & Capitalization Normalizer

/// Rule-based punctuation, spacing, and sentence-case normalizer for live on-device Speech output
/// supporting both Latin/English and CJK scripts.
public struct AISubtitleTextNormalizer: Sendable {
    public var normalizeWhitespace: Bool
    public var autoCapitalizeSentences: Bool
    public var normalizeCJKPunctuation: Bool
    public var ensureTerminalPunctuation: Bool

    public init(
        normalizeWhitespace: Bool = true,
        autoCapitalizeSentences: Bool = true,
        normalizeCJKPunctuation: Bool = true,
        ensureTerminalPunctuation: Bool = false
    ) {
        self.normalizeWhitespace = normalizeWhitespace
        self.autoCapitalizeSentences = autoCapitalizeSentences
        self.normalizeCJKPunctuation = normalizeCJKPunctuation
        self.ensureTerminalPunctuation = ensureTerminalPunctuation
    }

    public func normalize(_ text: String, languageCode: String? = nil) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty else { return out }

        if normalizeWhitespace {
            out = collapseSpaces(out)
        }

        let isCJK = Self.isCJKDominant(out, languageCode: languageCode)
        if normalizeCJKPunctuation && isCJK {
            out = normalizeCJKMarks(out)
        } else {
            out = cleanLatinPunctuationSpacing(out)
            if autoCapitalizeSentences {
                out = capitalizeSentences(out)
            }
        }

        if ensureTerminalPunctuation, let last = out.last {
            let terminators: Set<Character> = [".", "!", "?", "。", "！", "？", "…", "\"", "”", "」"]
            if !terminators.contains(last) {
                out.append(isCJK ? "。" : ".")
            }
        }
        return out
    }

    private func collapseSpaces(_ s: String) -> String {
        var result = ""
        result.reserveCapacity(s.count)
        var prevSpace = false
        for ch in s {
            if ch.isWhitespace {
                if !prevSpace {
                    result.append(" ")
                    prevSpace = true
                }
            } else {
                result.append(ch)
                prevSpace = false
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    private func cleanLatinPunctuationSpacing(_ s: String) -> String {
        var out = s
        for mark in [",", ".", "!", "?", ";", ":"] {
            out = out.replacingOccurrences(of: " \(mark)", with: mark)
        }
        return out
    }

    private func normalizeCJKMarks(_ s: String) -> String {
        let chars = Array(s)
        var result = ""
        result.reserveCapacity(chars.count)
        for i in 0..<chars.count {
            let ch = chars[i]
            let prevCJK = i > 0 && Self.isCJKScalar(chars[i - 1])
            let nextCJK = (i + 1 < chars.count) && Self.isCJKScalar(chars[i + 1])
            if ch == " " && prevCJK && nextCJK {
                continue
            }
            if prevCJK || nextCJK {
                switch ch {
                case ",": result.append("，")
                case "?": result.append("？")
                case "!": result.append("！")
                case ";": result.append("；")
                case ":": result.append("：")
                default: result.append(ch)
                }
            } else {
                result.append(ch)
            }
        }
        return result
    }

    private func capitalizeSentences(_ s: String) -> String {
        var result = ""
        result.reserveCapacity(s.count)
        var capitalizeNext = true
        for ch in s {
            if capitalizeNext && ch.isLetter {
                result.append(contentsOf: String(ch).uppercased())
                capitalizeNext = false
            } else {
                result.append(ch)
                if ch == "." || ch == "!" || ch == "?" {
                    capitalizeNext = true
                }
            }
        }
        return result
            .replacingOccurrences(of: " i ", with: " I ")
            .replacingOccurrences(of: " i'", with: " I'")
    }

    private static func isCJKDominant(_ text: String, languageCode: String?) -> Bool {
        if let code = languageCode?.lowercased(),
           code.hasPrefix("zh") || code.hasPrefix("ja") || code.hasPrefix("yue") {
            return true
        }
        var cjkCount = 0
        var total = 0
        for ch in text where !ch.isWhitespace {
            total += 1
            if isCJKScalar(ch) { cjkCount += 1 }
        }
        return total > 0 && (cjkCount * 3 >= total)
    }

    private static func isCJKScalar(_ ch: Character) -> Bool {
        guard let v = ch.unicodeScalars.first?.value else { return false }
        return (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3040 && v <= 0x30FF)
            || (v >= 0x3400 && v <= 0x4DBF)
    }
}

// MARK: - N043: Configurable Profanity & Spoiler Mask Filter

/// Replacement masking style for blocked profanity or spoiler keywords.
public enum AISubtitleMaskStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case asterisks
    case spoilerTag
    case beepTag

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .asterisks: return "星号屏蔽 (***)"
        case .spoilerTag: return "剧透折叠 ([剧透已隐藏])"
        case .beepTag: return "消音标记 ([已过滤])"
        }
    }
}

/// O(text_len) Aho-Corasick backed profanity & spoiler mask filter for live and exported subtitles.
public struct AISubtitleContentMaskFilter: Sendable {
    public let maskStyle: AISubtitleMaskStyle
    public let blockedTerms: [String]
    private let replacer: AhoCorasickReplacer

    public static let defaultProfanityTerms: [String] = [
        "fuck", "fucking", "shit", "bitch", "asshole", "bastard", "motherfucker", "cunt", "dickhead"
    ]

    public init(
        blockedTerms: [String] = [],
        includeDefaultProfanity: Bool = false,
        maskStyle: AISubtitleMaskStyle = .asterisks
    ) {
        self.maskStyle = maskStyle
        var combined = blockedTerms
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if includeDefaultProfanity {
            combined.append(contentsOf: Self.defaultProfanityTerms)
        }
        var seen = Set<String>()
        var unique: [String] = []
        for term in combined {
            let key = term.lowercased()
            if seen.insert(key).inserted {
                unique.append(term)
            }
        }
        self.blockedTerms = unique
        let entries = unique.map { term -> AISubtitleGlossaryEntry in
            let masked: String
            switch maskStyle {
            case .asterisks:
                masked = String(repeating: "*", count: max(3, min(8, term.count)))
            case .spoilerTag:
                masked = "[剧透已隐藏]"
            case .beepTag:
                masked = "[已过滤]"
            }
            return AISubtitleGlossaryEntry(
                sourceTerm: term,
                replacement: masked,
                scope: .both,
                isCaseSensitive: false,
                isWholeWord: term.allSatisfy { $0.isASCII }
            )
        }
        self.replacer = AhoCorasickReplacer(entries: entries)
    }

    public var isEmpty: Bool { replacer.isEmpty }

    public func mask(_ text: String) -> String {
        guard !replacer.isEmpty, !text.isEmpty else { return text }
        return replacer.apply(to: text)
    }
}

// MARK: - N044: Bilingual Subtitle Layout Styles

/// Display layout mode for dual-language AI subtitles in the player overlay and exports.
public enum AISubtitleBilingualLayout: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Translated line on top, original line below.
    case topBottom
    /// Original line on top, translated line below.
    case bottomTop
    /// Original and translated displayed side-by-side in two columns.
    case sideBySide
    /// Display only the translated target language (falls back to original if untranslated).
    case targetOnly
    /// Display only the recognized source language.
    case sourceOnly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .topBottom: return "上译下原"
        case .bottomTop: return "上原下译"
        case .sideBySide: return "左右对照"
        case .targetOnly: return "仅译文"
        case .sourceOnly: return "仅原文"
        }
    }
}

// MARK: - N045: Global Subtitle Timing Offset & Drift Sync

/// Linear timing alignment model `displayTime = rawTime * driftRate + offsetSeconds` supporting
/// ±30s offset and frame-rate drift correction (e.g. 23.976fps vs 25fps PAL speedup).
public struct AISubtitleTimingSyncConfig: Codable, Equatable, Sendable {
    /// Global additive timing offset in seconds (clamped to `-30.0...30.0`).
    public var offsetSeconds: TimeInterval
    /// Linear clock drift multiplier (clamped to `0.90...1.10`, `1.0` = no drift).
    public var driftRate: Double

    public init(offsetSeconds: TimeInterval = 0.0, driftRate: Double = 1.0) {
        self.offsetSeconds = offsetSeconds.isFinite ? max(-30.0, min(30.0, offsetSeconds)) : 0.0
        self.driftRate = driftRate.isFinite ? max(0.90, min(1.10, driftRate)) : 1.0
    }

    public var isIdentity: Bool {
        abs(offsetSeconds) < 0.001 && abs(driftRate - 1.0) < 0.0001
    }

    /// Maps a cue's raw timestamp into synchronized playback timeline time.
    public func adjustedTime(from rawTime: TimeInterval) -> TimeInterval {
        guard rawTime.isFinite else { return 0.0 }
        return max(0.0, rawTime * driftRate + offsetSeconds)
    }

    /// Inverse maps a playback position into raw cue timestamp space for O(log N) lookup.
    public func rawTime(forPlaybackTime playbackTime: TimeInterval) -> TimeInterval {
        guard playbackTime.isFinite else { return 0.0 }
        return (playbackTime - offsetSeconds) / max(0.90, driftRate)
    }

    /// Calibrates linear `(offsetSeconds, driftRate)` from two reference anchor pairs `(cueTime, actualVideoTime)`.
    public static func calibrate(
        anchor1Raw: TimeInterval,
        anchor1Actual: TimeInterval,
        anchor2Raw: TimeInterval,
        anchor2Actual: TimeInterval
    ) -> AISubtitleTimingSyncConfig {
        let deltaRaw = anchor2Raw - anchor1Raw
        guard deltaRaw.isFinite, abs(deltaRaw) >= 1.0,
              anchor1Actual.isFinite, anchor2Actual.isFinite else {
            return AISubtitleTimingSyncConfig(offsetSeconds: anchor1Actual - anchor1Raw, driftRate: 1.0)
        }
        let rate = (anchor2Actual - anchor1Actual) / deltaRaw
        let clampedRate = max(0.90, min(1.10, rate))
        let offset = anchor1Actual - anchor1Raw * clampedRate
        return AISubtitleTimingSyncConfig(offsetSeconds: offset, driftRate: clampedRate)
    }
}

// MARK: - N046: Batch Offline Audio/Video Transcription Queue Manager

public enum AIBatchTranscriptionJobStatus: String, Codable, Equatable, Sendable {
    case queued
    case running
    case completed
    case failed
    case cancelled
}

public struct AIBatchTranscriptionJob: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let mediaTitle: String
    public let fileURL: URL
    public let sourceLanguage: AISubtitleSourceLanguage
    public var priority: Int
    public var status: AIBatchTranscriptionJobStatus
    public var progress: Double
    public var generatedCueCount: Int
    public var exportedSRT: String?
    public var errorMessage: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        mediaTitle: String,
        fileURL: URL,
        sourceLanguage: AISubtitleSourceLanguage = .enUS,
        priority: Int = 0,
        status: AIBatchTranscriptionJobStatus = .queued,
        progress: Double = 0.0,
        generatedCueCount: Int = 0,
        exportedSRT: String? = nil,
        errorMessage: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.mediaTitle = mediaTitle
        self.fileURL = fileURL
        self.sourceLanguage = sourceLanguage
        self.priority = priority
        self.status = status
        self.progress = max(0.0, min(1.0, progress.isFinite ? progress : 0.0))
        self.generatedCueCount = generatedCueCount
        self.exportedSRT = exportedSRT
        self.errorMessage = errorMessage
        self.createdAt = createdAt
    }
}

/// Actor-isolated offline batch transcription queue manager for local audio/video files
/// using Apple on-device `SFSpeechURLRecognitionRequest` on iOS (with clean tvOS fallback).
public actor AISubtitleBatchTranscriptionManager {
    public static let shared = AISubtitleBatchTranscriptionManager()

    private var jobs: [AIBatchTranscriptionJob] = []
    private var isPaused: Bool = false
    private var isProcessingQueue: Bool = false

    public init() {}

    @discardableResult
    public func enqueue(
        mediaTitle: String,
        fileURL: URL,
        sourceLanguage: AISubtitleSourceLanguage = .enUS,
        priority: Int = 0
    ) -> AIBatchTranscriptionJob {
        let job = AIBatchTranscriptionJob(
            mediaTitle: mediaTitle,
            fileURL: fileURL,
            sourceLanguage: sourceLanguage,
            priority: priority
        )
        jobs.append(job)
        sortPendingJobs()
        return job
    }

    public func allJobs() -> [AIBatchTranscriptionJob] {
        jobs
    }

    public func job(id: UUID) -> AIBatchTranscriptionJob? {
        jobs.first { $0.id == id }
    }

    public func cancel(id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        if jobs[idx].status == .queued || jobs[idx].status == .running {
            jobs[idx].status = .cancelled
        }
    }

    public func pauseQueue() {
        isPaused = true
    }

    public func resumeQueue() {
        isPaused = false
    }

    public func clearFinishedJobs() {
        jobs.removeAll { $0.status == .completed || $0.status == .failed || $0.status == .cancelled }
    }

    /// Processes queued jobs sequentially respecting priority and cancellation.
    /// Allows injecting a custom transcription closure for deterministic testing or alternative engines.
    public func processQueue(
        transcriber: (@Sendable (URL, AISubtitleSourceLanguage) async throws -> [AISubtitleCue])? = nil
    ) async {
        guard !isProcessingQueue else { return }
        isProcessingQueue = true
        defer { isProcessingQueue = false }

        while !isPaused && !Task.isCancelled {
            guard let nextIdx = jobs.firstIndex(where: { $0.status == .queued }) else {
                break
            }
            let jobID = jobs[nextIdx].id
            let fileURL = jobs[nextIdx].fileURL
            let lang = jobs[nextIdx].sourceLanguage
            jobs[nextIdx].status = .running
            jobs[nextIdx].progress = 0.1

            do {
                let cues: [AISubtitleCue]
                if let transcriber {
                    cues = try await transcriber(fileURL, lang)
                } else {
                    cues = try await Self.runOnDeviceFileTranscription(fileURL: fileURL, language: lang)
                }
                guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { continue }
                if jobs[idx].status == .cancelled { continue }
                jobs[idx].generatedCueCount = cues.count
                jobs[idx].exportedSRT = Self.formatCuesAsSRT(cues)
                jobs[idx].progress = 1.0
                jobs[idx].status = .completed
            } catch {
                if let idx = jobs.firstIndex(where: { $0.id == jobID }), jobs[idx].status != .cancelled {
                    jobs[idx].status = .failed
                    jobs[idx].errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func sortPendingJobs() {
        let activeOrDone = jobs.filter { $0.status != .queued }
        let queued = jobs.filter { $0.status == .queued }.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
            return lhs.createdAt < rhs.createdAt
        }
        jobs = activeOrDone + queued
    }

    private static func formatCuesAsSRT(_ cues: [AISubtitleCue]) -> String {
        guard !cues.isEmpty else { return "" }
        return cues.enumerated().map { idx, cue in
            let start = max(0.0, cue.timestamp.isFinite ? cue.timestamp : 0.0)
            let end = max(start + 0.5, (cue.endTimestamp?.isFinite == true ? cue.endTimestamp! : start + 3.0))
            let body = cue.translatedText.map { "\($0)\n\(cue.originalText)" } ?? cue.originalText
            return "\(idx + 1)\n\(srtTimestamp(start)) --> \(srtTimestamp(end))\n\(body)\n"
        }.joined(separator: "\n")
    }

    private static func srtTimestamp(_ seconds: TimeInterval) -> String {
        let totalMs = Int((max(0.0, seconds) * 1000.0).rounded())
        let ms = totalMs % 1000
        let totalSec = totalMs / 1000
        return String(format: "%02d:%02d:%02d,%03d", totalSec / 3600, (totalSec % 3600) / 60, totalSec % 60, ms)
    }

    private final class ResumeOnceGate: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false

        func tryClaim() -> Bool {
            lock.withLock {
                guard !resumed else { return false }
                resumed = true
                return true
            }
        }
    }

    private static func runOnDeviceFileTranscription(
        fileURL: URL,
        language: AISubtitleSourceLanguage
    ) async throws -> [AISubtitleCue] {
        #if canImport(Speech) && os(iOS)
        guard let recognizer = SFSpeechRecognizer(locale: language.locale),
              recognizer.supportsOnDeviceRecognition else {
            throw NSError(domain: "AISubtitleBatchTranscription", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "\(language.displayName) 离线识别模型不可用"
            ])
        }
        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false

        return try await withCheckedThrowingContinuation { continuation in
            let gate = ResumeOnceGate()
            recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    if gate.tryClaim() { continuation.resume(throwing: error) }
                    return
                }
                guard let result, result.isFinal else { return }
                var cues: [AISubtitleCue] = []
                let segments = result.bestTranscription.segments
                if segments.isEmpty {
                    let text = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        cues.append(AISubtitleCue(originalText: text, timestamp: 0, endTimestamp: 3.0))
                    }
                } else {
                    var bucketText: [String] = []
                    var bucketStart = segments[0].timestamp
                    var bucketEnd = bucketStart + segments[0].duration
                    for seg in segments {
                        if !bucketText.isEmpty && (seg.timestamp - bucketStart >= 4.0 || seg.timestamp - bucketEnd >= 1.2) {
                            cues.append(AISubtitleCue(
                                originalText: bucketText.joined(separator: " "),
                                timestamp: bucketStart,
                                endTimestamp: max(bucketStart + 0.5, bucketEnd)
                            ))
                            bucketText.removeAll(keepingCapacity: true)
                            bucketStart = seg.timestamp
                        }
                        bucketText.append(seg.substring)
                        bucketEnd = seg.timestamp + seg.duration
                    }
                    if !bucketText.isEmpty {
                        cues.append(AISubtitleCue(
                            originalText: bucketText.joined(separator: " "),
                            timestamp: bucketStart,
                            endTimestamp: max(bucketStart + 0.5, bucketEnd)
                        ))
                    }
                }
                if gate.tryClaim() { continuation.resume(returning: cues) }
            }
        }
        #else
        throw NSError(domain: "AISubtitleBatchTranscription", code: -2, userInfo: [
            NSLocalizedDescriptionKey: "当前平台不支持离线文件语音识别"
        ])
        #endif
    }
}

// MARK: - N047: Subtitle Visual Style Presets (Cinema / Minimal / HighContrast / Anime)

/// Curated visual style presets for live AI subtitle overlay rendering.
public enum AISubtitleStylePreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case cinema
    case minimal
    case highContrast
    case anime

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cinema: return "影院质感"
        case .minimal: return "极简无底"
        case .highContrast: return "高对比无障碍"
        case .anime: return "番剧双语"
        }
    }

    public var spec: AISubtitleStyleSpec {
        switch self {
        case .cinema:
            return AISubtitleStyleSpec(
                primaryFontSize: 19,
                secondaryFontSize: 14,
                backgroundOpacity: 0.58,
                cornerRadius: 10,
                shadowRadius: 3,
                useYellowPrimary: false,
                useBoldPrimary: true
            )
        case .minimal:
            return AISubtitleStyleSpec(
                primaryFontSize: 18,
                secondaryFontSize: 13.5,
                backgroundOpacity: 0.0,
                cornerRadius: 0,
                shadowRadius: 5,
                useYellowPrimary: false,
                useBoldPrimary: true
            )
        case .highContrast:
            return AISubtitleStyleSpec(
                primaryFontSize: 21,
                secondaryFontSize: 16,
                backgroundOpacity: 0.88,
                cornerRadius: 12,
                shadowRadius: 1,
                useYellowPrimary: true,
                useBoldPrimary: true
            )
        case .anime:
            return AISubtitleStyleSpec(
                primaryFontSize: 20,
                secondaryFontSize: 14.5,
                backgroundOpacity: 0.42,
                cornerRadius: 8,
                shadowRadius: 4,
                useYellowPrimary: false,
                useBoldPrimary: true
            )
        }
    }
}

public struct AISubtitleStyleSpec: Equatable, Sendable {
    public let primaryFontSize: CGFloat
    public let secondaryFontSize: CGFloat
    public let backgroundOpacity: Double
    public let cornerRadius: CGFloat
    public let shadowRadius: CGFloat
    public let useYellowPrimary: Bool
    public let useBoldPrimary: Bool

    public init(
        primaryFontSize: CGFloat,
        secondaryFontSize: CGFloat,
        backgroundOpacity: Double,
        cornerRadius: CGFloat,
        shadowRadius: CGFloat,
        useYellowPrimary: Bool,
        useBoldPrimary: Bool
    ) {
        self.primaryFontSize = primaryFontSize
        self.secondaryFontSize = secondaryFontSize
        self.backgroundOpacity = backgroundOpacity
        self.cornerRadius = cornerRadius
        self.shadowRadius = shadowRadius
        self.useYellowPrimary = useYellowPrimary
        self.useBoldPrimary = useBoldPrimary
    }
}

// MARK: - N048: Timestamped Quote Bookmarking & Transcript Find-and-Replace

/// A saved timestamped quote bookmark captured from the live AI subtitle transcript.
public struct AISubtitleQuoteBookmark: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let cueID: UUID
    public let mediaID: String
    public let timestamp: TimeInterval
    public var originalText: String
    public var translatedText: String?
    public var speakerLabel: String?
    public var note: String
    public var tags: [String]
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        cueID: UUID = UUID(),
        mediaID: String = "default",
        timestamp: TimeInterval,
        originalText: String,
        translatedText: String? = nil,
        speakerLabel: String? = nil,
        note: String = "",
        tags: [String] = [],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.cueID = cueID
        self.mediaID = mediaID
        self.timestamp = timestamp.isFinite ? max(0.0, timestamp) : 0.0
        self.originalText = originalText
        self.translatedText = translatedText
        self.speakerLabel = speakerLabel
        self.note = note
        self.tags = tags
        self.createdAt = createdAt
    }
}

/// Persisted store for timestamped AI subtitle quote bookmarks with Markdown export.
@MainActor
public final class AISubtitleQuoteBookmarkStore: ObservableObject {
    public static let shared = AISubtitleQuoteBookmarkStore()

    @Published public private(set) var bookmarks: [AISubtitleQuoteBookmark] = []

    private let defaults: UserDefaults
    private let storageKey = "plozz.appleai.subtitle.quote_bookmarks.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([AISubtitleQuoteBookmark].self, from: data) {
            self.bookmarks = decoded
        }
    }

    @discardableResult
    public func addBookmark(
        from cue: AISubtitleCue,
        mediaID: String = "default",
        speakerLabel: String? = nil,
        note: String = "",
        tags: [String] = []
    ) -> AISubtitleQuoteBookmark {
        let entry = AISubtitleQuoteBookmark(
            cueID: cue.id,
            mediaID: mediaID,
            timestamp: cue.timestamp,
            originalText: cue.originalText,
            translatedText: cue.translatedText,
            speakerLabel: speakerLabel,
            note: note,
            tags: tags
        )
        bookmarks.insert(entry, at: 0)
        persist()
        return entry
    }

    public func isBookmarked(cueID: UUID) -> Bool {
        bookmarks.contains { $0.cueID == cueID }
    }

    public func toggleBookmark(
        for cue: AISubtitleCue,
        mediaID: String = "default",
        speakerLabel: String? = nil
    ) {
        if let idx = bookmarks.firstIndex(where: { $0.cueID == cue.id }) {
            bookmarks.remove(at: idx)
            persist()
        } else {
            _ = addBookmark(from: cue, mediaID: mediaID, speakerLabel: speakerLabel)
        }
    }

    public func remove(id: UUID) {
        bookmarks.removeAll { $0.id == id }
        persist()
    }

    public func clear() {
        bookmarks = []
        persist()
    }

    public func exportMarkdown(mediaID: String? = nil) -> String {
        let items = mediaID.map { id in bookmarks.filter { $0.mediaID == id } } ?? bookmarks
        guard !items.isEmpty else { return "" }
        var lines: [String] = ["# AI 字幕金句摘录", ""]
        for item in items.sorted(by: { $0.timestamp < $1.timestamp }) {
            let ts = AISubtitleTranscriptView.formatTimestamp(item.timestamp)
            let speaker = item.speakerLabel.map { " [\($0)]" } ?? ""
            lines.append("- **\(ts)**\(speaker): \(item.originalText)")
            if let trans = item.translatedText, !trans.isEmpty {
                lines.append("  > \(trans)")
            }
            if !item.note.isEmpty {
                lines.append("  - 笔记: \(item.note)")
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(bookmarks) {
            defaults.set(data, forKey: storageKey)
        }
    }
}
