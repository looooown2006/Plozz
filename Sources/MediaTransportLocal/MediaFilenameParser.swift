import Foundation

/// Parsed video resolution tier extracted from a media filename (N05).
public enum MediaResolution: String, Codable, Hashable, Comparable, Sendable {
    case sd480p = "480p"
    case hd720p = "720p"
    case fhd1080p = "1080p"
    case uhd4k = "4K"
    case uhd8k = "8K"

    private var sortRank: Int {
        switch self {
        case .sd480p: return 480
        case .hd720p: return 720
        case .fhd1080p: return 1080
        case .uhd4k: return 2160
        case .uhd8k: return 4320
        }
    }

    public static func < (lhs: MediaResolution, rhs: MediaResolution) -> Bool {
        lhs.sortRank < rhs.sortRank
    }
}

/// Parsed HDR / dynamic-range markers (N05).
public enum MediaDynamicRange: String, Codable, Hashable, Sendable {
    case dolbyVision = "Dolby Vision"
    case hdr10Plus = "HDR10+"
    case hdr10 = "HDR10"
    case hlg = "HLG"
    case sdr = "SDR"
}

/// Parsed video codec identifier (N05).
public enum MediaVideoCodec: String, Codable, Hashable, Sendable {
    case av1 = "AV1"
    case hevc = "HEVC"
    case h264 = "H.264"
    case vp9 = "VP9"
    case vc1 = "VC-1"
    case mpeg2 = "MPEG-2"
}

/// Parsed audio codec identifier (N05).
public enum MediaAudioCodec: String, Codable, Hashable, Sendable {
    case dolbyAtmos = "Dolby Atmos"
    case dolbyTrueHD = "TrueHD"
    case dtsX = "DTS:X"
    case dtsHDMA = "DTS-HD MA"
    case dts = "DTS"
    case eac3 = "E-AC-3"
    case ac3 = "AC-3"
    case flac = "FLAC"
    case pcm = "PCM"
    case aac = "AAC"
    case opus = "Opus"
}

/// Runtime telemetry snapshot for `MediaFilenameParser`'s O(1) LRU cache (P021).
public struct MediaFilenameParserStats: Hashable, Sendable {
    public let capacity: Int
    public let cachedCount: Int
    public let hits: Int
    public let misses: Int
    public let evictions: Int

    public var hitRate: Double {
        let total = hits + misses
        guard total > 0 else { return 0 }
        return Double(hits) / Double(total)
    }

    public init(capacity: Int, cachedCount: Int, hits: Int, misses: Int, evictions: Int) {
        self.capacity = capacity
        self.cachedCount = cachedCount
        self.hits = hits
        self.misses = misses
        self.evictions = evictions
    }
}

/// Structured metadata extracted from a media filename for scraper / poster-wall matching (N05).
public struct ParsedMediaFilename: Codable, Hashable, Sendable {
    public let rawFilename: String
    public let cleanTitle: String
    public let year: Int?
    public let season: Int?
    public let episode: Int?
    public let endEpisode: Int?
    public let resolution: MediaResolution?
    public let dynamicRange: [MediaDynamicRange]
    public let videoCodec: MediaVideoCodec?
    public let audioCodecs: [MediaAudioCodec]
    public let audioChannels: String?
    public let source: String?
    public let bitDepth: Int?
    public let releaseGroup: String?
    public let edition: String?

    public var isTVShow: Bool {
        season != nil || episode != nil
    }

    /// Canonical episode code such as `S01E03` or `S01E03-E04` (P022).
    public var episodeCode: String? {
        if let s = season, let e = episode {
            let base = String(format: "S%02dE%02d", s, e)
            if let end = endEpisode, end > e {
                return String(format: "%@-E%02d", base, end)
            }
            return base
        }
        if let e = episode {
            if let end = endEpisode, end > e {
                return String(format: "E%02d-E%02d", e, end)
            }
            return String(format: "E%02d", e)
        }
        if let s = season {
            return String(format: "S%02d", s)
        }
        return nil
    }

    /// Human-readable canonical display title including year or episode code (P022).
    public var formattedTitle: String {
        if let ep = episodeCode {
            return "\(cleanTitle) \(ep)"
        }
        if let year {
            return "\(cleanTitle) (\(year))"
        }
        return cleanTitle
    }

    /// Compact badge summary of resolution, HDR, video codec, and primary audio codec (P022).
    public var technicalSummary: String {
        var parts: [String] = []
        if let resolution { parts.append(resolution.rawValue) }
        for hdr in dynamicRange { parts.append(hdr.rawValue) }
        if let videoCodec { parts.append(videoCodec.rawValue) }
        if let primaryAudio = audioCodecs.first {
            if let channels = audioChannels {
                parts.append("\(primaryAudio.rawValue) \(channels)")
            } else {
                parts.append(primaryAudio.rawValue)
            }
        }
        return parts.joined(separator: " · ")
    }

    /// Lowercased, punctuation-free key useful for scraper deduplication & subtitle matching (P022).
    public var normalizedMatchKey: String {
        let folded = cleanTitle.precomposedStringWithCanonicalMapping.lowercased()
        let scalars = folded.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        var key = String(String.UnicodeScalarView(scalars))
        if let s = season, let e = episode {
            key += String(format: "_s%02de%02d", s, e)
        } else if let e = episode {
            key += String(format: "_e%02d", e)
        } else if let year {
            key += "_\(year)"
        }
        return key
    }

    public init(
        rawFilename: String,
        cleanTitle: String,
        year: Int? = nil,
        season: Int? = nil,
        episode: Int? = nil,
        endEpisode: Int? = nil,
        resolution: MediaResolution? = nil,
        dynamicRange: [MediaDynamicRange] = [],
        videoCodec: MediaVideoCodec? = nil,
        audioCodecs: [MediaAudioCodec] = [],
        audioChannels: String? = nil,
        source: String? = nil,
        bitDepth: Int? = nil,
        releaseGroup: String? = nil,
        edition: String? = nil
    ) {
        self.rawFilename = rawFilename
        self.cleanTitle = cleanTitle
        self.year = year
        self.season = season
        self.episode = episode
        self.endEpisode = endEpisode
        self.resolution = resolution
        self.dynamicRange = dynamicRange
        self.videoCodec = videoCodec
        self.audioCodecs = audioCodecs
        self.audioChannels = audioChannels
        self.source = source
        self.bitDepth = bitDepth
        self.releaseGroup = releaseGroup
        self.edition = edition
    }
}

private final class SendableRegex: @unchecked Sendable {
    let regex: NSRegularExpression
    let requiredBits: UInt32

    init(_ pattern: String, options: NSRegularExpression.Options = [.caseInsensitive], requiredBits: UInt32 = 0) {
        // Force-try is safe: every pattern is a compile-time constant.
        self.regex = try! NSRegularExpression(pattern: pattern, options: options)
        self.requiredBits = requiredBits
    }

    @inline(__always)
    func firstMatch(in text: String, utf16Length: Int, mask: UInt32) -> NSTextCheckingResult? {
        guard (mask & requiredBits) == requiredBits else { return nil }
        return regex.firstMatch(in: text, options: [], range: NSRange(location: 0, length: utf16Length))
    }

    @inline(__always)
    func matches(in text: String, utf16Length: Int, mask: UInt32) -> Bool {
        firstMatch(in: text, utf16Length: utf16Length, mask: mask) != nil
    }
}

/// Fast regex-cached media filename parser extracting title, year, season/episode,
/// resolution (4K/1080p), HDR/Dolby Vision, video codec (HEVC/AV1), and audio (Atmos/DTS) (N05).
///
/// 100x Performance architecture:
/// - Single-pass ASCII bitmask pre-filter skips non-matching regex rules in O(1) without invoking ICU regex.
/// - Zero-`URL` pure-string basename/extension extractor and static pre-allocated lookup tables.
/// - Index-based doubly-linked arena O(1) LRU cache (4096 entries default) with zero shift overhead.
public final class MediaFilenameParser: @unchecked Sendable {
    public static let shared = MediaFilenameParser()

    // MARK: - ASCII Pre-Filter Bitmask

    private enum HintBit {
        static let digit: UInt32      = 1 << 0
        static let nonASCII: UInt32   = 1 << 1
        static let hyphen: UInt32     = 1 << 2
        static let dot: UInt32        = 1 << 3
        static let bracket: UInt32    = 1 << 4
        static let chA: UInt32        = 1 << 5
        static let chB: UInt32        = 1 << 6
        static let chC: UInt32        = 1 << 7
        static let chD: UInt32        = 1 << 8
        static let chE: UInt32        = 1 << 9
        static let chF: UInt32        = 1 << 10
        static let chG: UInt32        = 1 << 11
        static let chH: UInt32        = 1 << 12
        static let chI: UInt32        = 1 << 13
        static let chK: UInt32        = 1 << 14
        static let chL: UInt32        = 1 << 15
        static let chM: UInt32        = 1 << 16
        static let chO: UInt32        = 1 << 17
        static let chP: UInt32        = 1 << 18
        static let chR: UInt32        = 1 << 19
        static let chS: UInt32        = 1 << 20
        static let chT: UInt32        = 1 << 21
        static let chU: UInt32        = 1 << 22
        static let chV: UInt32        = 1 << 23
        static let chW: UInt32        = 1 << 24
        static let chX: UInt32        = 1 << 25
    }

    @inline(__always)
    private static func computeASCIIHintMask(_ text: String) -> UInt32 {
        var mask: UInt32 = 0
        for byte in text.utf8 {
            if byte >= 0x80 {
                mask |= HintBit.nonASCII
                continue
            }
            if byte >= 0x30 && byte <= 0x39 {
                mask |= HintBit.digit
                continue
            }
            let lower = (byte >= 0x41 && byte <= 0x5A) ? (byte &+ 32) : byte
            switch lower {
            case 0x2D: mask |= HintBit.hyphen // '-'
            case 0x2E: mask |= HintBit.dot    // '.'
            case 0x5B: mask |= HintBit.bracket // '['
            case 0x61: mask |= HintBit.chA
            case 0x62: mask |= HintBit.chB
            case 0x63: mask |= HintBit.chC
            case 0x64: mask |= HintBit.chD
            case 0x65: mask |= HintBit.chE
            case 0x66: mask |= HintBit.chF
            case 0x67: mask |= HintBit.chG
            case 0x68: mask |= HintBit.chH
            case 0x69: mask |= HintBit.chI
            case 0x6B: mask |= HintBit.chK
            case 0x6C: mask |= HintBit.chL
            case 0x6D: mask |= HintBit.chM
            case 0x6F: mask |= HintBit.chO
            case 0x70: mask |= HintBit.chP
            case 0x72: mask |= HintBit.chR
            case 0x73: mask |= HintBit.chS
            case 0x74: mask |= HintBit.chT
            case 0x75: mask |= HintBit.chU
            case 0x76: mask |= HintBit.chV
            case 0x77: mask |= HintBit.chW
            case 0x78: mask |= HintBit.chX
            default: break
            }
        }
        return mask
    }

    // MARK: - O(1) Arena Doubly-Linked LRU Cache (B031)

    private struct LRUNode {
        var key: String
        var value: ParsedMediaFilename
        var prev: Int
        var next: Int
    }

    private let cacheLock = NSLock()
    private let maxCacheEntries: Int
    private var nodes: [LRUNode] = []
    private var keyToIndex: [String: Int] = [:]
    private var head: Int = -1
    private var tail: Int = -1
    private var hitCount: Int = 0
    private var missCount: Int = 0
    private var evictionCount: Int = 0

    // MARK: - Pre-Compiled Static Regex Table

    // B032: Require explicit range delimiter (-/~) or explicit E before endEpisode so S01E01.265 is not misparsed.
    private static let seasonEpisodeStandard = SendableRegex(
        #"(?:^|[\s._\-\[\(])S(\d{1,2})[\s._\-]?E(\d{1,3})(?:(?:[\-~]E?|[\s._]?E)(\d{1,3}))?(?=$|[\s._\-\]\)])"#,
        requiredBits: HintBit.digit | HintBit.chS | HintBit.chE
    )
    private static let seasonEpisodeX = SendableRegex(
        #"(?:^|[\s._\-\[\(])(\d{1,2})x(\d{1,3})(?=$|[\s._\-\]\)])"#,
        requiredBits: HintBit.digit | HintBit.chX
    )
    private static let episodeOnly = SendableRegex(
        #"(?:^|[\s._\-\[\(])(?:EP?|Episode)[\s._\-]?(\d{1,3})(?:[\-~]E?(\d{1,3}))?(?=$|[\s._\-\]\)])"#,
        requiredBits: HintBit.digit | HintBit.chE
    )
    private static let animeHyphenEpisode = SendableRegex(
        #"\s-\s(\d{2,3})(?:v\d)?(?=$|[\s._\-\[\(])"#,
        requiredBits: HintBit.digit | HintBit.hyphen
    )
    private static let chineseSeason = SendableRegex(
        #"第(\d{1,2})季"#,
        requiredBits: HintBit.digit | HintBit.nonASCII
    )
    private static let chineseEpisode = SendableRegex(
        #"第(\d{1,3})(?:[\-~](\d{1,3}))?[集话話]"#,
        requiredBits: HintBit.digit | HintBit.nonASCII
    )
    private static let yearRegex = SendableRegex(
        #"(?:^|[\s._\-\(\[])((?:19|20)\d{2})(?=$|[\s._\-\)\]])"#,
        requiredBits: HintBit.digit
    )
    private static let channelsRegex = SendableRegex(
        #"(?:^|[\s._\-A-Za-z])([257]\.[01])(?=$|[\s._\-\]\)])"#,
        requiredBits: HintBit.digit | HintBit.dot
    )
    private static let bitDepthRegex = SendableRegex(
        #"(?:^|[\s._\-\[\(])(8|10|12)[\s._\-]?bit(?=$|[\s._\-\]\)])"#,
        requiredBits: HintBit.digit | HintBit.chB | HintBit.chI | HintBit.chT
    )
    private static let releaseGroupRegex = SendableRegex(
        #"-([A-Za-z0-9]{2,20})(?:\.[A-Za-z0-9]{2,5})?$"#,
        options: [],
        requiredBits: HintBit.hyphen
    )
    private static let leadingBracketTag = SendableRegex(
        #"^(?:\[[^\]]{1,32}\]\s*)+"#,
        requiredBits: HintBit.bracket
    )

    // Split rule tables into focused static arrays to keep Swift 6.2.4 type-checker fast.
    private static let resolutionRules: [(MediaResolution, SendableRegex)] = [
        (.uhd8k, SendableRegex(#"(?:^|[\s._\-\[\(])(?:4320p|8K|UHD8K)(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.digit)),
        (.uhd4k, SendableRegex(#"(?:^|[\s._\-\[\(])(?:2160p|4K|UHD)(?=$|[\s._\-\]\)])"#)),
        (.fhd1080p, SendableRegex(#"(?:^|[\s._\-\[\(])(?:1080p|1080i|FHD)(?=$|[\s._\-\]\)])"#)),
        // B032: Do not match bare "HD" in "DTS-HD" or "TrueHD"
        (.hd720p, SendableRegex(#"(?:^|[\s._\-\[\(])(?:720p|(?<!DTS[\s._\-])(?<!True)HD)(?=$|[\s._\-\]\)])"#)),
        (.sd480p, SendableRegex(#"(?:^|[\s._\-\[\(])(?:480p|576p|SD)(?=$|[\s._\-\]\)])"#))
    ]

    private static let hdrRules: [(MediaDynamicRange, SendableRegex)] = [
        (.dolbyVision, SendableRegex(#"(?:^|[\s._\-\[\(])(?:DoVi|DV(?:[\s._\-]?P[578])?|Dolby[\s._\-]?Vision)(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chD | HintBit.chV)),
        (.hdr10Plus, SendableRegex(#"(?:^|[\s._\-\[\(])HDR10\+(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chH | HintBit.chD | HintBit.chR | HintBit.digit)),
        (.hdr10, SendableRegex(#"(?:^|[\s._\-\[\(])HDR(?:10)?(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chH | HintBit.chD | HintBit.chR)),
        (.hlg, SendableRegex(#"(?:^|[\s._\-\[\(])HLG(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chH | HintBit.chL | HintBit.chG)),
        (.sdr, SendableRegex(#"(?:^|[\s._\-\[\(])SDR(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chS | HintBit.chD | HintBit.chR))
    ]

    private static let videoCodecRules: [(MediaVideoCodec, SendableRegex)] = [
        (.av1, SendableRegex(#"(?:^|[\s._\-\[\(])AV1(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chA | HintBit.chV | HintBit.digit)),
        (.hevc, SendableRegex(#"(?:^|[\s._\-\[\(])(?:HEVC|[Hx]\.?265)(?=$|[\s._\-\]\)])"#)),
        (.h264, SendableRegex(#"(?:^|[\s._\-\[\(])(?:AVC|[Hx]\.?264)(?=$|[\s._\-\]\)])"#)),
        (.vp9, SendableRegex(#"(?:^|[\s._\-\[\(])VP9(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chV | HintBit.chP | HintBit.digit)),
        (.vc1, SendableRegex(#"(?:^|[\s._\-\[\(])VC[\-.]?1(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chV | HintBit.chC | HintBit.digit)),
        (.mpeg2, SendableRegex(#"(?:^|[\s._\-\[\(])MPEG[\-.]?2(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chM | HintBit.chP | HintBit.chE | HintBit.chG | HintBit.digit))
    ]

    private static let audioCodecRulesPrimary: [(MediaAudioCodec, SendableRegex)] = [
        (.dolbyAtmos, SendableRegex(#"(?:^|[\s._\-\[\(])Atmos(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chA | HintBit.chT | HintBit.chM | HintBit.chO | HintBit.chS)),
        (.dolbyTrueHD, SendableRegex(#"(?:^|[\s._\-\[\(])TrueHD(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chT | HintBit.chR | HintBit.chU | HintBit.chE | HintBit.chH | HintBit.chD)),
        (.dtsX, SendableRegex(#"(?:^|[\s._\-\[\(])DTS[\s._\-:]?X(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chD | HintBit.chT | HintBit.chS | HintBit.chX)),
        (.dtsHDMA, SendableRegex(#"(?:^|[\s._\-\[\(])DTS[\s._\-]?HD(?:[\s._\-]?MA)?(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chD | HintBit.chT | HintBit.chS | HintBit.chH)),
        (.dts, SendableRegex(#"(?:^|[\s._\-\[\(])DTS(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chD | HintBit.chT | HintBit.chS))
    ]

    private static let audioCodecRulesSecondary: [(MediaAudioCodec, SendableRegex)] = [
        (.eac3, SendableRegex(#"(?:^|[\s._\-\[\(])(?:E[\-.]?AC[\-.]?3|DDP(?:[257]\.[01])?|DD\+(?:[257]\.[01])?)(?=$|[\s._\-\]\)])"#)),
        (.ac3, SendableRegex(#"(?:^|[\s._\-\[\(])(?:AC[\-.]?3|DD5\.1|DD2\.0|DD(?![P\+]))(?=$|[\s._\-\]\)])"#)),
        (.flac, SendableRegex(#"(?:^|[\s._\-\[\(])FLAC(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chF | HintBit.chL | HintBit.chA | HintBit.chC)),
        (.pcm, SendableRegex(#"(?:^|[\s._\-\[\(])L?PCM(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chP | HintBit.chC | HintBit.chM)),
        (.opus, SendableRegex(#"(?:^|[\s._\-\[\(])Opus(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chO | HintBit.chP | HintBit.chU | HintBit.chS)),
        (.aac, SendableRegex(#"(?:^|[\s._\-\[\(])AAC(?:[257]\.[01])?(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chA | HintBit.chC))
    ]

    private static let sourceRules: [(String, SendableRegex)] = [
        ("REMUX", SendableRegex(#"(?:^|[\s._\-\[\(])REMUX(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chR | HintBit.chE | HintBit.chM | HintBit.chU | HintBit.chX)),
        ("BluRay", SendableRegex(#"(?:^|[\s._\-\[\(])(?:Blu[\-.]?Ray|BDRip|BDMV|BRRip)(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chB)),
        ("WEB-DL", SendableRegex(#"(?:^|[\s._\-\[\(])WEB[\-.]?DL(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chW | HintBit.chE | HintBit.chB | HintBit.chD | HintBit.chL)),
        ("WEBRip", SendableRegex(#"(?:^|[\s._\-\[\(])WEB[\-.]?Rip(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chW | HintBit.chE | HintBit.chB | HintBit.chR | HintBit.chI | HintBit.chP)),
        ("HDTV", SendableRegex(#"(?:^|[\s._\-\[\(])HDTV(?=$|[\s._\-\]\)])"#, requiredBits: HintBit.chH | HintBit.chD | HintBit.chT | HintBit.chV))
    ]

    private static let editionRules: [(String, SendableRegex)] = [
        ("IMAX Enhanced", SendableRegex(#"(?:^|[\s._\-])IMAX[\s._\-]Enhanced(?=$|[\s._\-])"#, requiredBits: HintBit.chI | HintBit.chM | HintBit.chA | HintBit.chX | HintBit.chE)),
        ("Director's Cut", SendableRegex(#"(?:^|[\s._\-])Director'?s[\s._\-]Cut(?=$|[\s._\-])"#, requiredBits: HintBit.chD | HintBit.chI | HintBit.chR | HintBit.chC | HintBit.chU | HintBit.chT)),
        ("Extended", SendableRegex(#"(?:^|[\s._\-])Extended(?:[\s._\-](?:Cut|Edition))?(?=$|[\s._\-])"#, requiredBits: HintBit.chE | HintBit.chX | HintBit.chT | HintBit.chD)),
        ("IMAX", SendableRegex(#"(?:^|[\s._\-])IMAX(?=$|[\s._\-])"#, requiredBits: HintBit.chI | HintBit.chM | HintBit.chA | HintBit.chX)),
        ("Open Matte", SendableRegex(#"(?:^|[\s._\-])Open[\s._\-]Matte(?=$|[\s._\-])"#, requiredBits: HintBit.chO | HintBit.chP | HintBit.chE | HintBit.chM | HintBit.chA | HintBit.chT)),
        ("Unrated", SendableRegex(#"(?:^|[\s._\-])Unrated(?=$|[\s._\-])"#, requiredBits: HintBit.chU | HintBit.chR | HintBit.chA | HintBit.chT | HintBit.chE | HintBit.chD)),
        ("Remastered", SendableRegex(#"(?:^|[\s._\-])Remastered(?=$|[\s._\-])"#, requiredBits: HintBit.chR | HintBit.chE | HintBit.chM | HintBit.chA | HintBit.chS | HintBit.chT | HintBit.chD)),
        ("Criterion", SendableRegex(#"(?:^|[\s._\-])Criterion(?=$|[\s._\-])"#, requiredBits: HintBit.chC | HintBit.chR | HintBit.chI | HintBit.chT | HintBit.chE | HintBit.chO))
    ]

    /// Cutpoint regex locating where technical release tags start so we can isolate the clean title.
    private static let titleCutRegex = SendableRegex(
        #"(?:^|[\s._\-\(\[])(?:S\d{1,2}[\s._\-]?E\d{1,3}|\d{1,2}x\d{1,3}|第\d{1,2}季|第\d{1,3}[集话話]|(?:19|20)\d{2}(?=$|[\s._\-\)\]])|4320p|2160p|1080p|1080i|720p|480p|4K|8K|UHD|REMUX|Blu[\-.]?Ray|BDRip|WEB[\-.]?DL|WEB[\-.]?Rip|HDTV|HEVC|[Hx]\.?265|[Hx]\.?264|AV1|DoVi|HDR10\+?|HDR|Atmos|TrueHD|DTS)"#
    )

    // Pre-allocated static sets (B031: zero per-call heap allocations).
    private static let knownMediaExtensions: Set<String> = {
        var set = Set<String>()
        let videoExts = ["mkv", "mp4", "m4v", "mov", "avi", "wmv", "ts", "m2ts", "iso", "webm", "flv", "rmvb", "mpg", "mpeg"]
        let audioSubExts = ["srt", "ass", "ssa", "vtt", "sub", "sup", "nfo", "flac", "mp3", "m4a", "wav", "ape", "alac", "aac", "ogg", "opus"]
        set.reserveCapacity(videoExts.count + audioSubExts.count)
        for e in videoExts { set.insert(e) }
        for e in audioSubExts { set.insert(e) }
        return set
    }()

    private static let blockedReleaseGroups: Set<String> = {
        var set = Set<String>()
        let tokensA = ["DL", "HD", "MA", "AC3", "EAC3", "H264", "H265", "X264", "X265"]
        let tokensB = ["HDR", "HDR10", "DV", "ATMOS", "10BIT", "8BIT", "12BIT", "WEB", "RIP", "REMUX", "DDP", "AAC", "FLAC"]
        set.reserveCapacity(tokensA.count + tokensB.count)
        for t in tokensA { set.insert(t) }
        for t in tokensB { set.insert(t) }
        return set
    }()

    private static let titleTrimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-(["))

    public init(maxCacheEntries: Int = 4096) {
        self.maxCacheEntries = max(64, maxCacheEntries)
        self.nodes.reserveCapacity(min(self.maxCacheEntries, 512))
        self.keyToIndex.reserveCapacity(min(self.maxCacheEntries, 512))
    }

    public func clearCache() {
        cacheLock.withLock {
            nodes.removeAll(keepingCapacity: true)
            keyToIndex.removeAll(keepingCapacity: true)
            head = -1
            tail = -1
            hitCount = 0
            missCount = 0
            evictionCount = 0
        }
    }

    public func stats() -> MediaFilenameParserStats {
        cacheLock.withLock {
            MediaFilenameParserStats(
                capacity: maxCacheEntries,
                cachedCount: keyToIndex.count,
                hits: hitCount,
                misses: missCount,
                evictions: evictionCount
            )
        }
    }

    public func parse(_ filename: String) -> ParsedMediaFilename {
        if let cached = lookupCache(filename) {
            return cached
        }
        let parsed = parseUncached(filename)
        insertCache(filename, value: parsed)
        return parsed
    }

    /// Batch-parses an array of filenames reusing the warm regex & O(1) LRU cache.
    public func parseBatch(_ filenames: [String]) -> [ParsedMediaFilename] {
        var results: [ParsedMediaFilename] = []
        results.reserveCapacity(filenames.count)
        for name in filenames {
            results.append(parse(name))
        }
        return results
    }

    /// Concurrent batch parser for very large directories (10,000+ entries) (P021).
    public func parseBatchParallel(_ filenames: [String], maxConcurrency: Int = 4) async -> [ParsedMediaFilename] {
        guard filenames.count >= 512, maxConcurrency > 1 else {
            return parseBatch(filenames)
        }
        let workers = min(maxConcurrency, max(2, filenames.count / 256))
        let chunkSize = (filenames.count + workers - 1) / workers
        return await withTaskGroup(of: (Int, [ParsedMediaFilename]).self) { group in
            for workerIdx in 0..<workers {
                let start = workerIdx * chunkSize
                if start >= filenames.count { break }
                let end = min(filenames.count, start + chunkSize)
                let slice = Array(filenames[start..<end])
                group.addTask {
                    let parsed = slice.map { self.parse($0) }
                    return (start, parsed)
                }
            }
            var chunks: [(Int, [ParsedMediaFilename])] = []
            chunks.reserveCapacity(workers)
            for await item in group {
                chunks.append(item)
            }
            chunks.sort { $0.0 < $1.0 }
            var output: [ParsedMediaFilename] = []
            output.reserveCapacity(filenames.count)
            for (_, chunk) in chunks {
                output.append(contentsOf: chunk)
            }
            return output
        }
    }

    // MARK: - O(1) LRU Internals

    @inline(__always)
    private func lookupCache(_ key: String) -> ParsedMediaFilename? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let idx = keyToIndex[key] else {
            missCount &+= 1
            return nil
        }
        hitCount &+= 1
        moveToFrontLocked(idx)
        return nodes[idx].value
    }

    private func insertCache(_ key: String, value: ParsedMediaFilename) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let existing = keyToIndex[key] {
            nodes[existing].value = value
            moveToFrontLocked(existing)
            return
        }
        if nodes.count < maxCacheEntries {
            let newIdx = nodes.count
            nodes.append(LRUNode(key: key, value: value, prev: -1, next: head))
            if head != -1 {
                nodes[head].prev = newIdx
            } else {
                tail = newIdx
            }
            head = newIdx
            keyToIndex[key] = newIdx
        } else {
            // Reuse tail node in O(1) with zero allocation.
            let reuseIdx = tail
            let evictedKey = nodes[reuseIdx].key
            keyToIndex.removeValue(forKey: evictedKey)
            evictionCount &+= 1
            nodes[reuseIdx].key = key
            nodes[reuseIdx].value = value
            keyToIndex[key] = reuseIdx
            moveToFrontLocked(reuseIdx)
        }
    }

    @inline(__always)
    private func moveToFrontLocked(_ idx: Int) {
        guard idx != head else { return }
        let prevIdx = nodes[idx].prev
        let nextIdx = nodes[idx].next
        if prevIdx != -1 {
            nodes[prevIdx].next = nextIdx
        }
        if nextIdx != -1 {
            nodes[nextIdx].prev = prevIdx
        } else {
            tail = prevIdx
        }
        nodes[idx].prev = -1
        nodes[idx].next = head
        if head != -1 {
            nodes[head].prev = idx
        }
        head = idx
    }

    // MARK: - Uncached Fast-Path Parsing

    private func parseUncached(_ rawFilename: String) -> ParsedMediaFilename {
        let baseName = Self.fastLastPathComponent(rawFilename)
        let stem = Self.stripKnownMediaExtension(from: baseName)
        let mask = Self.computeASCIIHintMask(stem)
        let utf16Len = stem.utf16.count

        // 1. Season & Episode (skip all episode regexes immediately when no digits present)
        var season: Int?
        var episode: Int?
        var endEpisode: Int?

        if (mask & HintBit.digit) != 0 {
            if let m = Self.seasonEpisodeStandard.firstMatch(in: stem, utf16Length: utf16Len, mask: mask) {
                season = captureInt(m, at: 1, in: stem)
                episode = captureInt(m, at: 2, in: stem)
                if let candidateEnd = captureInt(m, at: 3, in: stem),
                   let ep = episode, candidateEnd >= ep {
                    endEpisode = candidateEnd
                }
            } else if let m = Self.seasonEpisodeX.firstMatch(in: stem, utf16Length: utf16Len, mask: mask) {
                season = captureInt(m, at: 1, in: stem)
                episode = captureInt(m, at: 2, in: stem)
            } else {
                if let sm = Self.chineseSeason.firstMatch(in: stem, utf16Length: utf16Len, mask: mask) {
                    season = captureInt(sm, at: 1, in: stem)
                }
                if let em = Self.chineseEpisode.firstMatch(in: stem, utf16Length: utf16Len, mask: mask) {
                    episode = captureInt(em, at: 1, in: stem)
                    if let candidateEnd = captureInt(em, at: 2, in: stem),
                       let ep = episode, candidateEnd >= ep {
                        endEpisode = candidateEnd
                    }
                } else if let em = Self.episodeOnly.firstMatch(in: stem, utf16Length: utf16Len, mask: mask) {
                    episode = captureInt(em, at: 1, in: stem)
                    if let candidateEnd = captureInt(em, at: 2, in: stem),
                       let ep = episode, candidateEnd >= ep {
                        endEpisode = candidateEnd
                    }
                } else if (mask & HintBit.bracket) != 0,
                          let am = Self.animeHyphenEpisode.firstMatch(in: stem, utf16Length: utf16Len, mask: mask) {
                    episode = captureInt(am, at: 1, in: stem)
                }
            }
        }

        // 2. Year (skip when no digits present)
        let year = (mask & HintBit.digit) != 0 ? extractReleaseYear(from: stem, utf16Length: utf16Len) : nil

        // 3. Resolution, HDR/DV, Video Codec, Audio Codecs, Channels, Bit Depth, Source, Edition
        var resolution: MediaResolution?
        for (tier, rule) in Self.resolutionRules {
            if rule.matches(in: stem, utf16Length: utf16Len, mask: mask) {
                resolution = tier
                break
            }
        }

        var dynamicRange: [MediaDynamicRange] = []
        if (mask & (HintBit.chD | HintBit.chH | HintBit.chS)) != 0 {
            for (hdr, rule) in Self.hdrRules {
                if rule.matches(in: stem, utf16Length: utf16Len, mask: mask) {
                    dynamicRange.append(hdr)
                }
            }
            if dynamicRange.contains(.hdr10Plus) {
                dynamicRange.removeAll { $0 == .hdr10 }
            }
        }

        var videoCodec: MediaVideoCodec?
        for (codec, rule) in Self.videoCodecRules {
            if rule.matches(in: stem, utf16Length: utf16Len, mask: mask) {
                videoCodec = codec
                break
            }
        }

        var audioCodecs: [MediaAudioCodec] = []
        for (codec, rule) in Self.audioCodecRulesPrimary {
            if rule.matches(in: stem, utf16Length: utf16Len, mask: mask) {
                audioCodecs.append(codec)
            }
        }
        for (codec, rule) in Self.audioCodecRulesSecondary {
            if rule.matches(in: stem, utf16Length: utf16Len, mask: mask) {
                audioCodecs.append(codec)
            }
        }
        if audioCodecs.contains(.dtsHDMA) || audioCodecs.contains(.dtsX) {
            audioCodecs.removeAll { $0 == .dts }
        }
        if audioCodecs.contains(.eac3) {
            audioCodecs.removeAll { $0 == .ac3 }
        }

        let audioChannels = Self.channelsRegex.firstMatch(in: stem, utf16Length: utf16Len, mask: mask)
            .flatMap { captureString($0, at: 1, in: stem) }
        let bitDepth = Self.bitDepthRegex.firstMatch(in: stem, utf16Length: utf16Len, mask: mask)
            .flatMap { captureInt($0, at: 1, in: stem) }

        var source: String?
        for (label, rule) in Self.sourceRules {
            if rule.matches(in: stem, utf16Length: utf16Len, mask: mask) {
                source = label
                break
            }
        }

        var edition: String?
        for (label, rule) in Self.editionRules {
            if rule.matches(in: stem, utf16Length: utf16Len, mask: mask) {
                edition = label
                break
            }
        }

        let releaseGroup = extractReleaseGroup(
            from: stem,
            utf16Length: utf16Len,
            mask: mask,
            resolution: resolution,
            videoCodec: videoCodec
        )

        // 4. Clean Title
        let cleanTitle = extractCleanTitle(from: stem, mask: mask)

        return ParsedMediaFilename(
            rawFilename: rawFilename,
            cleanTitle: cleanTitle,
            year: year,
            season: season,
            episode: episode,
            endEpisode: endEpisode,
            resolution: resolution,
            dynamicRange: dynamicRange,
            videoCodec: videoCodec,
            audioCodecs: audioCodecs,
            audioChannels: audioChannels,
            source: source,
            bitDepth: bitDepth,
            releaseGroup: releaseGroup,
            edition: edition
        )
    }

    private func extractCleanTitle(from stem: String, mask: UInt32) -> String {
        var working = stem
        if (mask & HintBit.bracket) != 0,
           let leadMatch = Self.leadingBracketTag.firstMatch(in: working, utf16Length: working.utf16.count, mask: mask),
           let range = Range(leadMatch.range, in: working),
           range.upperBound < working.endIndex {
            working = String(working[range.upperBound...])
        }
        let workingLen = working.utf16.count
        let cutMatch: NSTextCheckingResult? = {
            let allMatches = Self.titleCutRegex.regex.matches(
                in: working,
                options: [],
                range: NSRange(location: 0, length: workingLen)
            )
            return allMatches.first { match in
                guard let range = Range(match.range, in: working) else { return false }
                return range.lowerBound > working.startIndex
            }
        }()
        if let cut = cutMatch,
           let range = Range(cut.range, in: working) {
            working = String(working[..<range.lowerBound])
        } else if (mask & HintBit.bracket) != 0,
                  let animeCut = Self.animeHyphenEpisode.firstMatch(in: working, utf16Length: workingLen, mask: mask),
                  let range = Range(animeCut.range, in: working),
                  range.lowerBound > working.startIndex {
            working = String(working[..<range.lowerBound])
        }
        let spaced = working
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: Self.titleTrimChars)
        let collapsed = spaced.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? stem : collapsed
    }

    private func extractReleaseYear(from stem: String, utf16Length: Int) -> Int? {
        let range = NSRange(location: 0, length: utf16Length)
        let matches = Self.yearRegex.regex.matches(in: stem, options: [], range: range)
        guard !matches.isEmpty else { return nil }
        var lastValid: Int?
        for m in matches {
            guard let y = captureInt(m, at: 1, in: stem),
                  (1900...2099).contains(y), y != 2160, y != 1080 else {
                continue
            }
            // B032: Avoid treating a leading year title (e.g. "2001.A.Space.Odyssey.mkv") as release year when it is at offset 0 and no other year follows.
            if m.range(at: 1).location == 0 && matches.count == 1 && stem.count > 6 {
                continue
            }
            lastValid = y
        }
        return lastValid
    }

    private func extractReleaseGroup(
        from stem: String,
        utf16Length: Int,
        mask: UInt32,
        resolution: MediaResolution?,
        videoCodec: MediaVideoCodec?
    ) -> String? {
        guard (mask & HintBit.hyphen) != 0,
              (resolution != nil || videoCodec != nil) else { return nil }
        guard let m = Self.releaseGroupRegex.firstMatch(in: stem, utf16Length: utf16Length, mask: mask),
              let candidate = captureString(m, at: 1, in: stem) else {
            return nil
        }
        guard !Self.blockedReleaseGroups.contains(candidate.uppercased()) else { return nil }
        return candidate
    }

    // Zero-URL fast basename extractor (B031).
    @inline(__always)
    private static func fastLastPathComponent(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        var end = path.endIndex
        while end > path.startIndex {
            let prev = path.index(before: end)
            let ch = path[prev]
            if ch == "/" || ch == "\\" {
                end = prev
            } else {
                break
            }
        }
        guard end > path.startIndex else { return path }
        let slice = path[..<end]
        if let slash = slice.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
            return String(slice[slice.index(after: slash)...])
        }
        return String(slice)
    }

    // Zero-URL fast extension stripper (B031).
    @inline(__always)
    private static func stripKnownMediaExtension(from filename: String) -> String {
        guard let dot = filename.lastIndex(of: "."), dot > filename.startIndex else {
            return filename
        }
        let extStart = filename.index(after: dot)
        guard extStart < filename.endIndex else { return filename }
        let ext = filename[extStart...].lowercased()
        if knownMediaExtensions.contains(ext) {
            return String(filename[..<dot])
        }
        return filename
    }

    @inline(__always)
    private func captureString(_ match: NSTextCheckingResult, at group: Int, in text: String) -> String? {
        guard group < match.numberOfRanges else { return nil }
        let nsRange = match.range(at: group)
        guard nsRange.location != NSNotFound, let range = Range(nsRange, in: text) else { return nil }
        return String(text[range])
    }

    @inline(__always)
    private func captureInt(_ match: NSTextCheckingResult, at group: Int, in text: String) -> Int? {
        captureString(match, at: group, in: text).flatMap(Int.init)
    }
}
