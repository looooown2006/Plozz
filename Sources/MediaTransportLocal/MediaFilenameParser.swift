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
    init(_ pattern: String, options: NSRegularExpression.Options = [.caseInsensitive]) {
        // Force-try is safe: every pattern is a compile-time constant validated below.
        self.regex = try! NSRegularExpression(pattern: pattern, options: options)
    }

    func firstMatch(in text: String) -> NSTextCheckingResult? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range)
    }

    func matches(in text: String) -> Bool {
        firstMatch(in: text) != nil
    }
}

/// Fast regex-cached media filename parser extracting title, year, season/episode,
/// resolution (4K/1080p), HDR/Dolby Vision, video codec (HEVC/AV1), and audio (Atmos/DTS) (N05).
public final class MediaFilenameParser: @unchecked Sendable {
    public static let shared = MediaFilenameParser()

    private let cacheLock = NSLock()
    private var cache: [String: ParsedMediaFilename] = [:]
    private var cacheOrder: [String] = []
    private let maxCacheEntries: Int

    // Pre-compiled regex suite (compiled once per process).
    private static let seasonEpisodeStandard = SendableRegex(#"(?:^|[\s._\-\[\(])S(\d{1,2})[\s._\-]?E(\d{1,3})(?:[\s._\-]?E?(\d{1,3}))?(?=$|[\s._\-\]\)])"#)
    private static let seasonEpisodeX = SendableRegex(#"(?:^|[\s._\-\[\(])(\d{1,2})x(\d{1,3})(?=$|[\s._\-\]\)])"#)
    private static let episodeOnly = SendableRegex(#"(?:^|[\s._\-\[\(])(?:EP?|Episode)[\s._\-]?(\d{1,3})(?=$|[\s._\-\]\)])"#)
    private static let chineseSeason = SendableRegex(#"第(\d{1,2})季"#)
    private static let chineseEpisode = SendableRegex(#"第(\d{1,3})[集话話]"#)
    private static let yearRegex = SendableRegex(#"(?:^|[\s._\-\(\[])((?:19|20)\d{2})(?=$|[\s._\-\)\]])"#)
    private static let channelsRegex = SendableRegex(#"(?:^|[\s._\-])([257]\.[01])(?=$|[\s._\-])"#)
    private static let bitDepthRegex = SendableRegex(#"(?:^|[\s._\-])(8|10|12)[\s._\-]?bit(?=$|[\s._\-])"#)
    private static let releaseGroupRegex = SendableRegex(#"-([A-Za-z0-9]{2,20})(?:\.[A-Za-z0-9]{2,5})?$"#, options: [])
    private static let leadingBracketTag = SendableRegex(#"^(?:\[[^\]]{1,32}\]\s*)+"#)

    private static let resolutionRules: [(MediaResolution, SendableRegex)] = [
        (.uhd8k, SendableRegex(#"(?:^|[\s._\-\[\(])(?:4320p|8K|UHD8K)(?=$|[\s._\-\]\)])"#)),
        (.uhd4k, SendableRegex(#"(?:^|[\s._\-\[\(])(?:2160p|4K|UHD)(?=$|[\s._\-\]\)])"#)),
        (.fhd1080p, SendableRegex(#"(?:^|[\s._\-\[\(])(?:1080p|1080i|FHD)(?=$|[\s._\-\]\)])"#)),
        (.hd720p, SendableRegex(#"(?:^|[\s._\-\[\(])(?:720p|HD)(?=$|[\s._\-\]\)])"#)),
        (.sd480p, SendableRegex(#"(?:^|[\s._\-\[\(])(?:480p|576p|SD)(?=$|[\s._\-\]\)])"#))
    ]

    private static let hdrRules: [(MediaDynamicRange, SendableRegex)] = [
        (.dolbyVision, SendableRegex(#"(?:^|[\s._\-\[\(])(?:DoVi|DV|Dolby[\s._\-]?Vision)(?=$|[\s._\-\]\)])"#)),
        (.hdr10Plus, SendableRegex(#"(?:^|[\s._\-\[\(])HDR10\+(?=$|[\s._\-\]\)])"#)),
        (.hdr10, SendableRegex(#"(?:^|[\s._\-\[\(])HDR(?:10)?(?=$|[\s._\-\]\)])"#)),
        (.hlg, SendableRegex(#"(?:^|[\s._\-\[\(])HLG(?=$|[\s._\-\]\)])"#)),
        (.sdr, SendableRegex(#"(?:^|[\s._\-\[\(])SDR(?=$|[\s._\-\]\)])"#))
    ]

    private static let videoCodecRules: [(MediaVideoCodec, SendableRegex)] = [
        (.av1, SendableRegex(#"(?:^|[\s._\-\[\(])AV1(?=$|[\s._\-\]\)])"#)),
        (.hevc, SendableRegex(#"(?:^|[\s._\-\[\(])(?:HEVC|[Hx]\.?265)(?=$|[\s._\-\]\)])"#)),
        (.h264, SendableRegex(#"(?:^|[\s._\-\[\(])(?:AVC|[Hx]\.?264)(?=$|[\s._\-\]\)])"#)),
        (.vp9, SendableRegex(#"(?:^|[\s._\-\[\(])VP9(?=$|[\s._\-\]\)])"#)),
        (.vc1, SendableRegex(#"(?:^|[\s._\-\[\(])VC[\-.]?1(?=$|[\s._\-\]\)])"#)),
        (.mpeg2, SendableRegex(#"(?:^|[\s._\-\[\(])MPEG[\-.]?2(?=$|[\s._\-\]\)])"#))
    ]

    private static let audioCodecRules: [(MediaAudioCodec, SendableRegex)] = [
        (.dolbyAtmos, SendableRegex(#"(?:^|[\s._\-\[\(])Atmos(?=$|[\s._\-\]\)])"#)),
        (.dolbyTrueHD, SendableRegex(#"(?:^|[\s._\-\[\(])TrueHD(?=$|[\s._\-\]\)])"#)),
        (.dtsX, SendableRegex(#"(?:^|[\s._\-\[\(])DTS[\s._\-:]?X(?=$|[\s._\-\]\)])"#)),
        (.dtsHDMA, SendableRegex(#"(?:^|[\s._\-\[\(])DTS[\s._\-]?HD(?:[\s._\-]?MA)?(?=$|[\s._\-\]\)])"#)),
        (.dts, SendableRegex(#"(?:^|[\s._\-\[\(])DTS(?=$|[\s._\-\]\)])"#)),
        (.eac3, SendableRegex(#"(?:^|[\s._\-\[\(])(?:E[\-.]?AC[\-.]?3|DDP|DD\+)(?=$|[\s._\-\]\)])"#)),
        (.ac3, SendableRegex(#"(?:^|[\s._\-\[\(])(?:AC[\-.]?3|DD5\.1|DD)(?=$|[\s._\-\]\)])"#)),
        (.flac, SendableRegex(#"(?:^|[\s._\-\[\(])FLAC(?=$|[\s._\-\]\)])"#)),
        (.pcm, SendableRegex(#"(?:^|[\s._\-\[\(])L?PCM(?=$|[\s._\-\]\)])"#)),
        (.opus, SendableRegex(#"(?:^|[\s._\-\[\(])Opus(?=$|[\s._\-\]\)])"#)),
        (.aac, SendableRegex(#"(?:^|[\s._\-\[\(])AAC(?=$|[\s._\-\]\)])"#))
    ]

    private static let sourceRules: [(String, SendableRegex)] = [
        ("REMUX", SendableRegex(#"(?:^|[\s._\-\[\(])REMUX(?=$|[\s._\-\]\)])"#)),
        ("BluRay", SendableRegex(#"(?:^|[\s._\-\[\(])(?:Blu[\-.]?Ray|BDRip|BDMV|BRRip)(?=$|[\s._\-\]\)])"#)),
        ("WEB-DL", SendableRegex(#"(?:^|[\s._\-\[\(])WEB[\-.]?DL(?=$|[\s._\-\]\)])"#)),
        ("WEBRip", SendableRegex(#"(?:^|[\s._\-\[\(])WEB[\-.]?Rip(?=$|[\s._\-\]\)])"#)),
        ("HDTV", SendableRegex(#"(?:^|[\s._\-\[\(])HDTV(?=$|[\s._\-\]\)])"#))
    ]

    private static let editionRules: [(String, SendableRegex)] = [
        ("Director's Cut", SendableRegex(#"(?:^|[\s._\-])Director'?s[\s._\-]Cut(?=$|[\s._\-])"#)),
        ("Extended", SendableRegex(#"(?:^|[\s._\-])Extended(?:[\s._\-](?:Cut|Edition))?(?=$|[\s._\-])"#)),
        ("IMAX", SendableRegex(#"(?:^|[\s._\-])IMAX(?=$|[\s._\-])"#)),
        ("Unrated", SendableRegex(#"(?:^|[\s._\-])Unrated(?=$|[\s._\-])"#)),
        ("Remastered", SendableRegex(#"(?:^|[\s._\-])Remastered(?=$|[\s._\-])"#))
    ]

    /// Cutpoint regex locating where technical release tags start so we can isolate the clean title.
    private static let titleCutRegex = SendableRegex(
        #"(?:^|[\s._\-\(\[])(?:S\d{1,2}[\s._\-]?E\d{1,3}|\d{1,2}x\d{1,3}|第\d{1,2}季|第\d{1,3}[集话話]|(?:19|20)\d{2}(?=$|[\s._\-\)\]])|4320p|2160p|1080p|1080i|720p|480p|4K|8K|UHD|REMUX|Blu[\-.]?Ray|BDRip|WEB[\-.]?DL|WEB[\-.]?Rip|HDTV|HEVC|[Hx]\.?265|[Hx]\.?264|AV1|DoVi|HDR10\+?|HDR|Atmos|TrueHD|DTS)"#
    )

    public init(maxCacheEntries: Int = 2048) {
        self.maxCacheEntries = max(64, maxCacheEntries)
    }

    public func clearCache() {
        cacheLock.withLock {
            cache.removeAll()
            cacheOrder.removeAll()
        }
    }

    public func parse(_ filename: String) -> ParsedMediaFilename {
        if let cached = cacheLock.withLock({ cache[filename] }) {
            return cached
        }
        let parsed = parseUncached(filename)
        cacheLock.withLock {
            if cache[filename] == nil {
                if cacheOrder.count >= maxCacheEntries {
                    let evicted = cacheOrder.removeFirst()
                    cache.removeValue(forKey: evicted)
                }
                cacheOrder.append(filename)
            }
            cache[filename] = parsed
        }
        return parsed
    }

    /// Batch-parses an array of filenames reusing the warm regex & result cache.
    public func parseBatch(_ filenames: [String]) -> [ParsedMediaFilename] {
        filenames.map { parse($0) }
    }

    private func parseUncached(_ rawFilename: String) -> ParsedMediaFilename {
        let baseName = URL(fileURLWithPath: rawFilename).lastPathComponent
        let stem = stripKnownMediaExtension(from: baseName)

        // 1. Season & Episode
        var season: Int?
        var episode: Int?
        var endEpisode: Int?

        if let m = Self.seasonEpisodeStandard.firstMatch(in: stem) {
            season = captureInt(m, at: 1, in: stem)
            episode = captureInt(m, at: 2, in: stem)
            endEpisode = captureInt(m, at: 3, in: stem)
        } else if let m = Self.seasonEpisodeX.firstMatch(in: stem) {
            season = captureInt(m, at: 1, in: stem)
            episode = captureInt(m, at: 2, in: stem)
        } else {
            if let sm = Self.chineseSeason.firstMatch(in: stem) {
                season = captureInt(sm, at: 1, in: stem)
            }
            if let em = Self.chineseEpisode.firstMatch(in: stem) {
                episode = captureInt(em, at: 1, in: stem)
            } else if let em = Self.episodeOnly.firstMatch(in: stem) {
                episode = captureInt(em, at: 1, in: stem)
            }
        }

        // 2. Year (prefer the last valid 1900..2099 token before resolution tags, avoiding "2049" in title when followed by another year).
        let year = extractReleaseYear(from: stem)

        // 3. Resolution, HDR/DV, Video Codec, Audio Codecs, Channels, Bit Depth, Source, Edition
        let resolution = Self.resolutionRules.first(where: { $0.1.matches(in: stem) })?.0
        var dynamicRange = Self.hdrRules.compactMap { $0.1.matches(in: stem) ? $0.0 : nil }
        if dynamicRange.contains(.hdr10Plus) {
            dynamicRange.removeAll { $0 == .hdr10 }
        }
        let videoCodec = Self.videoCodecRules.first(where: { $0.1.matches(in: stem) })?.0
        var audioCodecs = Self.audioCodecRules.compactMap { $0.1.matches(in: stem) ? $0.0 : nil }
        if audioCodecs.contains(.dtsHDMA) || audioCodecs.contains(.dtsX) {
            audioCodecs.removeAll { $0 == .dts }
        }
        let audioChannels = Self.channelsRegex.firstMatch(in: stem).flatMap { captureString($0, at: 1, in: stem) }
        let bitDepth = Self.bitDepthRegex.firstMatch(in: stem).flatMap { captureInt($0, at: 1, in: stem) }
        let source = Self.sourceRules.first(where: { $0.1.matches(in: stem) })?.0
        let edition = Self.editionRules.first(where: { $0.1.matches(in: stem) })?.0
        let releaseGroup = extractReleaseGroup(from: stem, resolution: resolution, videoCodec: videoCodec)

        // 4. Clean Title
        let cleanTitle = extractCleanTitle(from: stem)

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

    private func extractCleanTitle(from stem: String) -> String {
        var working = stem
        if let leadMatch = Self.leadingBracketTag.firstMatch(in: working),
           let range = Range(leadMatch.range, in: working),
           range.upperBound < working.endIndex {
            working = String(working[range.upperBound...])
        }
        if let cut = Self.titleCutRegex.firstMatch(in: working),
           let range = Range(cut.range, in: working),
           range.lowerBound > working.startIndex {
            working = String(working[..<range.lowerBound])
        }
        let spaced = working
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-([")))
        let collapsed = spaced.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? stem : collapsed
    }

    private func extractReleaseYear(from stem: String) -> Int? {
        let range = NSRange(stem.startIndex..<stem.endIndex, in: stem)
        let matches = Self.yearRegex.regex.matches(in: stem, options: [], range: range)
        let years = matches.compactMap { captureInt($0, at: 1, in: stem) }
            .filter { (1900...2099).contains($0) && $0 != 2160 && $0 != 1080 }
        return years.last
    }

    private func extractReleaseGroup(
        from stem: String,
        resolution: MediaResolution?,
        videoCodec: MediaVideoCodec?
    ) -> String? {
        guard resolution != nil || videoCodec != nil else { return nil }
        guard let m = Self.releaseGroupRegex.firstMatch(in: stem),
              let candidate = captureString(m, at: 1, in: stem) else {
            return nil
        }
        let blocked: Set<String> = ["DL", "HD", "MA", "AC3", "EAC3", "H264", "H265", "X264", "X265", "HDR", "HDR10", "DV", "ATMOS", "10BIT"]
        guard !blocked.contains(candidate.uppercased()) else { return nil }
        return candidate
    }

    private func stripKnownMediaExtension(from filename: String) -> String {
        let knownExts: Set<String> = [
            "mkv", "mp4", "m4v", "mov", "avi", "wmv", "ts", "m2ts", "iso", "webm", "flv", "rmvb",
            "srt", "ass", "ssa", "vtt", "sub", "sup", "nfo", "flac", "mp3", "m4a", "wav", "ape"
        ]
        let url = URL(fileURLWithPath: filename)
        let ext = url.pathExtension.lowercased()
        if knownExts.contains(ext) {
            return url.deletingPathExtension().lastPathComponent
        }
        return filename
    }

    private func captureString(_ match: NSTextCheckingResult, at group: Int, in text: String) -> String? {
        guard group < match.numberOfRanges else { return nil }
        let nsRange = match.range(at: group)
        guard nsRange.location != NSNotFound, let range = Range(nsRange, in: text) else { return nil }
        return String(text[range])
    }

    private func captureInt(_ match: NSTextCheckingResult, at group: Int, in text: String) -> Int? {
        captureString(match, at: group, in: text).flatMap(Int.init)
    }
}
