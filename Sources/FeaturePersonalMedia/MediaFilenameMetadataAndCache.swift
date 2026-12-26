import CryptoKit
import Foundation
import MediaTransportCloudDrive
import MediaTransportCore

/// Structured movie / series metadata extracted from messy netdisk / NAS filenames
/// (patterns adapted from MoviePilot, quark-auto-save, and guangyapan-tools).
public struct ParsedMediaFilename: Equatable, Hashable, Sendable {
    public let title: String
    public let year: Int?
    public let season: Int?
    public let episode: Int?
    public let resolution: String?
    public let hdrTag: String?
    public let codec: String?

    public var episodeLabel: String? {
        if let season, let episode {
            return String(format: "S%02dE%02d", season, episode)
        }
        if let episode {
            return String(format: "E%02d", episode)
        }
        return nil
    }

    public var compactBadge: String {
        if let hdrTag { return hdrTag }
        if let resolution { return resolution }
        if let episodeLabel { return episodeLabel }
        return ""
    }
}

public enum MediaFilenameParser {
    private static let noiseTokens: Set<String> = [
        "2160p", "4k", "uhd", "1080p", "1080i", "720p", "480p",
        "web-dl", "webdl", "webrip", "bluray", "bdrip", "remux", "hdtv", "dvdrip", "cam",
        "hevc", "h265", "x265", "h264", "x264", "avc", "av1", "vp9", "10bit", "8bit",
        "hdr", "hdr10", "hdr10+", "hdr10plus", "dv", "dovi", "dolby", "vision", "hlg",
        "atmos", "truehd", "dts", "dtshd", "aac", "ddp5.1", "ddp", "ac3", "eac3", "flac",
        "nf", "netflix", "amzn", "dsnp", "hbo", "atvp", "baha", "bilibili",
        "chs", "cht", "gb", "big5", "multi", "subs", "sub", "cn", "jp", "eng"
    ]

    /// Extracts clean display title, year, season/episode, resolution, and HDR markers from `fileName`.
    public static func parse(_ fileName: String) -> ParsedMediaFilename {
        let stem = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        let normalized = stem.replacingOccurrences(of: "_", with: " ")

        var season: Int?
        var episode: Int?
        var cutIndex = normalized.endIndex

        func updateCut(_ range: Range<String.Index>) {
            if range.lowerBound < cutIndex {
                cutIndex = range.lowerBound
            }
        }

        // 1. Season & Episode patterns: S01E02 / S1E1 / E03 / EP03 / 第1季第2集 / 第03集
        if let seRange = firstMatch(#"(?i)(?:^|[\s._\-\[\(])S(\d{1,2})\s*E(\d{1,4})(?:$|[\s._\-\]\)])"#, in: normalized) {
            season = Int(seRange.groups[1])
            episode = Int(seRange.groups[2])
            updateCut(seRange.range)
        } else if let epRange = firstMatch(#"(?i)(?:^|[\s._\-\[\(])EP?(\d{1,4})(?:$|[\s._\-\]\)])"#, in: normalized) {
            episode = Int(epRange.groups[1])
            updateCut(epRange.range)
        } else if let cnRange = firstMatch(#"第\s*(\d{1,2})\s*季.*?第\s*(\d{1,4})\s*[集话]"#, in: normalized) {
            season = Int(cnRange.groups[1])
            episode = Int(cnRange.groups[2])
            updateCut(cnRange.range)
        } else if let cnEp = firstMatch(#"第\s*(\d{1,4})\s*[集话]"#, in: normalized) {
            episode = Int(cnEp.groups[1])
            updateCut(cnEp.range)
        }

        // 2. Year: (1920..2039) — zero-width boundaries so consecutive numbers like "1917.2019" both match.
        var year: Int?
        let yearMatches = allMatches(#"(?:(?<=[\s._\-\(\[])|^)((?:19|20)\d{2})(?=$|[\s._\-\)\]])"#, in: normalized)
        for yr in yearMatches.reversed() {
            if let parsedYear = Int(yr.groups[1]), (1920...2039).contains(parsedYear) {
                year = parsedYear
                if yr.range.lowerBound > normalized.startIndex {
                    updateCut(yr.range)
                    break
                }
            }
        }

        let lower = normalized.lowercased()
        let resolution: String?
        if lower.contains("2160p") || lower.contains("4k") || lower.contains("uhd") {
            resolution = "4K"
        } else if lower.contains("1080p") || lower.contains("1080i") {
            resolution = "1080P"
        } else if lower.contains("720p") {
            resolution = "720P"
        } else {
            resolution = nil
        }

        let hdrTag: String?
        if lower.contains("dolby") || lower.contains("dovi") || firstMatch(#"(?:^|[\s._\-\[])dv(?:$|[\s._\-\]])"#, in: lower) != nil {
            hdrTag = "DoVi"
        } else if lower.contains("hdr10+") || lower.contains("hdr10plus") {
            hdrTag = "HDR10+"
        } else if lower.contains("hdr") {
            hdrTag = "HDR"
        } else {
            hdrTag = nil
        }

        let codec: String?
        if lower.contains("hevc") || lower.contains("x265") || lower.contains("h265") || lower.contains("h.265") {
            codec = "HEVC"
        } else if lower.contains("av1") {
            codec = "AV1"
        } else if lower.contains("x264") || lower.contains("h264") || lower.contains("h.264") {
            codec = "H264"
        } else {
            codec = nil
        }

        // 3. Extract clean title prefix before season/year/tech tags
        var candidate = String(normalized[..<cutIndex])
        candidate = candidate.replacingOccurrences(of: #"\[[^\]]*\]|\([^\)]*\)"#, with: " ", options: .regularExpression)
        candidate = candidate.replacingOccurrences(of: #"[\(\[]\s*$"#, with: "", options: .regularExpression)
        let rawTokens = candidate
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        var kept: [String] = []
        for token in rawTokens {
            if noiseTokens.contains(token.lowercased()) { break }
            kept.append(token)
        }
        var clean = kept.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty {
            clean = season.flatMap { s in episode.map { String(format: "S%02dE%02d", s, $0) } }
                ?? episode.map { String(format: "E%02d", $0) }
                ?? stem.replacingOccurrences(of: ".", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ParsedMediaFilename(
            title: clean.isEmpty ? fileName : clean,
            year: year,
            season: season,
            episode: episode,
            resolution: resolution,
            hdrTag: hdrTag,
            codec: codec
        )
    }

    private struct RegexCapture {
        let range: Range<String.Index>
        let groups: [String]
    }

    private static func firstMatch(_ pattern: String, in text: String) -> RegexCapture? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let full = Range(match.range, in: text) else {
            return nil
        }
        var groups: [String] = []
        for idx in 0..<match.numberOfRanges {
            if let r = Range(match.range(at: idx), in: text) {
                groups.append(String(text[r]))
            } else {
                groups.append("")
            }
        }
        return RegexCapture(range: full, groups: groups)
    }

    private static func allMatches(_ pattern: String, in text: String) -> [RegexCapture] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard let full = Range(match.range, in: text) else { return nil }
            var groups: [String] = []
            for idx in 0..<match.numberOfRanges {
                if let r = Range(match.range(at: idx), in: text) {
                    groups.append(String(text[r]))
                } else {
                    groups.append("")
                }
            }
            return RegexCapture(range: full, groups: groups)
        }
    }
}

// MARK: - 30-Day External Subtitle Disk Cache (go-emby2openlist pattern)

public struct CachedExternalSubtitlePayload: Codable, Sendable {
    public let mediaID: String
    public let subtitleName: String
    public let cues: [ExternalSubtitleCue]
    public let cachedAt: Date
}

public actor PlozzSubtitleDiskCache {
    public static let shared = PlozzSubtitleDiskCache()

    private let directoryURL: URL
    private let ttlSeconds: TimeInterval

    public init(
        directoryURL: URL? = nil,
        ttlSeconds: TimeInterval = 30 * 24 * 3600
    ) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.directoryURL = caches.appendingPathComponent("PlozzSubtitleCache", isDirectory: true)
        }
        self.ttlSeconds = max(60, ttlSeconds)
    }

    public func load(for mediaID: String, now: Date = Date()) -> CachedExternalSubtitlePayload? {
        let fileURL = entryURL(for: mediaID)
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(CachedExternalSubtitlePayload.self, from: data) else {
            return nil
        }
        if now.timeIntervalSince(decoded.cachedAt) > ttlSeconds {
            try? FileManager.default.removeItem(at: fileURL)
            return nil
        }
        return decoded
    }

    public func save(mediaID: String, subtitleName: String, cues: [ExternalSubtitleCue], now: Date = Date()) {
        guard !mediaID.isEmpty, !cues.isEmpty else { return }
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let payload = CachedExternalSubtitlePayload(
            mediaID: mediaID,
            subtitleName: subtitleName,
            cues: cues,
            cachedAt: now
        )
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: entryURL(for: mediaID), options: .atomic)
    }

    public func clearAll() {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    private func entryURL(for mediaID: String) -> URL {
        let digest = SHA256.hash(data: Data(mediaID.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return directoryURL.appendingPathComponent("\(hex).json")
    }
}

// MARK: - Optional TMDB Poster & Showcase Metadata Cache (OpenList beta-media pattern)

public struct HomeMediaMetadata: Equatable, Sendable {
    public let posterURL: URL?
    public let backdropURL: URL?
    public let overview: String?
    public let releaseDate: String?
    public let isSeries: Bool

    public init(
        posterURL: URL? = nil,
        backdropURL: URL? = nil,
        overview: String? = nil,
        releaseDate: String? = nil,
        isSeries: Bool = false
    ) {
        self.posterURL = posterURL
        self.backdropURL = backdropURL
        self.overview = overview
        self.releaseDate = releaseDate
        self.isSeries = isSeries
    }
}

public actor MediaPosterMetadataResolver {
    public static let shared = MediaPosterMetadataResolver()

    private let session: URLSession
    private var memoryCache: [String: URL] = [:]
    private var richCache: [String: HomeMediaMetadata] = [:]
    private var missCache: Set<String> = []
    private var missOrder: [String] = []

    public init(session: URLSession = CloudDriveHTTPPool.shared.apiSession) {
        self.session = session
    }

    /// Resolves rich TMDB poster, backdrop, overview, and release date when a TMDB API key is configured.
    /// Safe no-op (`nil`) when unconfigured.
    public func resolveRichMetadata(for parsed: ParsedMediaFilename, explicitAPIKey: String? = nil) async -> HomeMediaMetadata? {
        let cacheKey = "\(parsed.title.lowercased())|\(parsed.year.map(String.init) ?? "")"
        if let hit = richCache[cacheKey] { return hit }
        if missCache.contains(cacheKey) { return nil }

        let apiKey = (explicitAPIKey ?? Self.configuredAPIKey())?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !apiKey.isEmpty, !parsed.title.isEmpty else { return nil }

        let isSeries = parsed.season != nil || parsed.episode != nil
        let endpointPath = isSeries ? "https://api.themoviedb.org/3/search/tv" : "https://api.themoviedb.org/3/search/multi"
        var comps = URLComponents(string: endpointPath)!
        var items = [
            URLQueryItem(name: "api_key", value: apiKey),
            URLQueryItem(name: "query", value: parsed.title),
            URLQueryItem(name: "language", value: "zh-CN")
        ]
        if isSeries, let year = parsed.year {
            items.append(URLQueryItem(name: "first_air_date_year", value: String(year)))
        }
        comps.queryItems = items
        guard let url = comps.url else { return nil }

        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else {
            recordMiss(cacheKey)
            return nil
        }

        let yearPrefix = parsed.year.map { "\($0)-" }
        let matchedItem: [String: Any]? = {
            if let yearPrefix,
               let exact = results.first(where: { item in
                   let poster = (item["poster_path"] as? String) ?? ""
                   let releaseDate = (item["release_date"] as? String) ?? ""
                   let firstAir = (item["first_air_date"] as? String) ?? ""
                   return !poster.isEmpty && (releaseDate.hasPrefix(yearPrefix) || firstAir.hasPrefix(yearPrefix))
               }) {
                return exact
            }
            return results.first(where: { item in
                let poster = (item["poster_path"] as? String) ?? ""
                return !poster.isEmpty
            }) ?? results.first
        }()

        guard let item = matchedItem else {
            recordMiss(cacheKey)
            return nil
        }

        let posterPath = (item["poster_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let backdropPath = (item["backdrop_path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let posterURL = posterPath.flatMap { URL(string: "https://image.tmdb.org/t/p/w500\($0)") }
        let backdropURL = backdropPath.flatMap { URL(string: "https://image.tmdb.org/t/p/w1280\($0)") }
        let rawOverview = (item["overview"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let overview = (rawOverview?.isEmpty == false) ? rawOverview : nil
        let rawDate = ((item["release_date"] as? String) ?? (item["first_air_date"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
        let releaseDate = (rawDate?.isEmpty == false) ? rawDate : nil
        let mediaType = (item["media_type"] as? String)?.lowercased() ?? ""
        let resolvedIsSeries = isSeries || mediaType == "tv" || (item["first_air_date"] != nil)

        guard posterURL != nil || backdropURL != nil else {
            recordMiss(cacheKey)
            return nil
        }

        let metadata = HomeMediaMetadata(
            posterURL: posterURL,
            backdropURL: backdropURL,
            overview: overview,
            releaseDate: releaseDate,
            isSeries: resolvedIsSeries
        )
        if richCache.count >= 512 { richCache.removeAll() }
        if memoryCache.count >= 512 { memoryCache.removeAll() }
        richCache[cacheKey] = metadata
        if let posterURL { memoryCache[cacheKey] = posterURL }
        return metadata
    }

    /// Resolves a TMDB `w342` poster URL when a TMDB API key is configured in UserDefaults (`plozz.tmdb.api_key`)
    /// or `Info.plist` (`TMDBAPIKey`). Safe no-op (`nil`) when unconfigured.
    public func resolvePosterURL(for parsed: ParsedMediaFilename, explicitAPIKey: String? = nil) async -> URL? {
        let cacheKey = "\(parsed.title.lowercased())|\(parsed.year.map(String.init) ?? "")"
        if let hit = memoryCache[cacheKey] { return hit }
        if let rich = await resolveRichMetadata(for: parsed, explicitAPIKey: explicitAPIKey), let posterURL = rich.posterURL {
            return posterURL
        }
        return nil
    }

    private func recordMiss(_ key: String) {
        guard missCache.insert(key).inserted else { return }
        missOrder.append(key)
        while missOrder.count > 512 {
            let evicted = missOrder.removeFirst()
            missCache.remove(evicted)
        }
    }

    private static func configuredAPIKey() -> String? {
        if let key = UserDefaults.standard.string(forKey: "plozz.tmdb.api_key"), !key.isEmpty {
            return key
        }
        return Bundle.main.object(forInfoDictionaryKey: "TMDBAPIKey") as? String
    }
}
