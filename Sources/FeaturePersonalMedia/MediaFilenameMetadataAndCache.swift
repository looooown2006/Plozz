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

    /// Extracts clean display title for Home/posters; falls back to the parent folder name when `fileName`
    /// only carries an episode marker (e.g. `Season 1/S01E01.mp4` or `洛基/01.mkv`).
    public static func resolveDisplayTitle(fileName: String, relativePath: String) -> ParsedMediaFilename {
        let parsed = parse(fileName)
        let trimmedTitle = parsed.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let isEpisodeOnly = firstMatch(#"(?i)^(?:S\d{1,2}\s*E\d{1,4}|EP?\d{1,4}|\d{1,4})$"#, in: trimmedTitle) != nil
        guard trimmedTitle.isEmpty || isEpisodeOnly else {
            return parsed
        }
        let components = relativePath
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)
        guard components.count >= 2 else { return parsed }
        for ancestor in components.dropLast().reversed() {
            let lower = ancestor.lowercased()
            if lower.range(of: #"^(?:season\s*\d+|s\d{1,2}|第\s*\d+\s*季|specials?|extras?)$"#, options: .regularExpression) != nil {
                continue
            }
            let folderParsed = parse(ancestor)
            let cleanFolder = folderParsed.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanFolder.isEmpty {
                return ParsedMediaFilename(
                    title: cleanFolder,
                    year: parsed.year ?? folderParsed.year,
                    season: parsed.season ?? folderParsed.season,
                    episode: parsed.episode,
                    resolution: parsed.resolution ?? folderParsed.resolution,
                    hdrTag: parsed.hdrTag ?? folderParsed.hdrTag,
                    codec: parsed.codec ?? folderParsed.codec
                )
            }
        }
        return parsed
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

    private enum LookupOutcome: Sendable {
        case hit(HomeMediaMetadata)
        case negative
        case transientFailure
    }

    private enum CacheState: Sendable {
        case hit(HomeMediaMetadata, expiresAt: TimeInterval)
        case negative(expiresAt: TimeInterval)
        case transientFailure(expiresAt: TimeInterval)

        var expiresAt: TimeInterval {
            switch self {
            case .hit(_, let ts), .negative(let ts), .transientFailure(let ts): return ts
            }
        }
    }

    private let session: URLSession
    private let diskCache: MediaPosterMetadataDiskCache
    private let hitTTL: TimeInterval
    private let negativeTTL: TimeInterval
    private let transientTTL: TimeInterval
    private let maxEntries: Int

    private var memoryEntries: [String: CacheState] = [:]
    private var lruOrder: [String] = []
    private var inFlightTasks: [String: Task<LookupOutcome, Never>] = [:]
    private var inFlightWaiters: [String: Set<UUID>] = [:]
    private var customLoader: (@Sendable (ParsedMediaFilename, Bool, String?) async -> LookupOutcome)?

    public init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession
    ) {
        self.session = session
        self.diskCache = .shared
        self.hitTTL = 7 * 24 * 3600
        self.negativeTTL = 6 * 3600
        self.transientTTL = 30
        self.maxEntries = 512
    }

    /// Internal initializer with injectable disk cache for unit tests.
    init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        diskCache: MediaPosterMetadataDiskCache,
        hitTTL: TimeInterval = 7 * 24 * 3600,
        negativeTTL: TimeInterval = 6 * 3600,
        transientTTL: TimeInterval = 30,
        maxEntries: Int = 512
    ) {
        self.session = session
        self.diskCache = diskCache
        self.hitTTL = hitTTL
        self.negativeTTL = negativeTTL
        self.transientTTL = transientTTL
        self.maxEntries = max(1, maxEntries)
    }

    /// Test-only initializer with injectable lookup closure and isolated disk cache.
    init(
        diskCache: MediaPosterMetadataDiskCache,
        hitTTL: TimeInterval = 7 * 24 * 3600,
        negativeTTL: TimeInterval = 6 * 3600,
        transientTTL: TimeInterval = 30,
        maxEntries: Int = 512,
        loader: @escaping @Sendable (ParsedMediaFilename, Bool, String?) async -> HomeMediaMetadata?,
        transientErrorLoader: (@Sendable (ParsedMediaFilename, Bool, String?) async -> Bool)? = nil
    ) {
        self.session = CloudDriveHTTPPool.shared.apiSession
        self.diskCache = diskCache
        self.hitTTL = hitTTL
        self.negativeTTL = negativeTTL
        self.transientTTL = transientTTL
        self.maxEntries = max(1, maxEntries)
        self.customLoader = { parsed, isSeries, explicitAPIKey in
            if let meta = await loader(parsed, isSeries, explicitAPIKey) {
                return .hit(meta)
            }
            if let transientErrorLoader, await transientErrorLoader(parsed, isSeries, explicitAPIKey) {
                return .transientFailure
            }
            return .negative
        }
    }

    /// Resolves rich poster, backdrop, overview, and release date.
    /// Uses in-flight request coalescing, 512-entry LRU memory cache, versioned atomic disk cache,
    /// and separates permanent negative misses from short-TTL transient network failures.
    public func resolveRichMetadata(for parsed: ParsedMediaFilename, explicitAPIKey: String? = nil) async -> HomeMediaMetadata? {
        guard !parsed.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let isSeries = parsed.season != nil || parsed.episode != nil
        let usesEphemeralKeyScope = explicitAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        if usesEphemeralKeyScope {
            guard !Task.isCancelled else { return nil }
            let outcome = await Self.performLookupChain(
                parsed: parsed,
                isSeries: isSeries,
                explicitAPIKey: explicitAPIKey,
                session: session
            )
            guard !Task.isCancelled else { return nil }
            if case .hit(let meta) = outcome { return meta }
            return nil
        }

        let cacheKey = Self.makeCacheKey(parsed: parsed, isSeries: isSeries)
        let now = Date().timeIntervalSince1970

        if let state = memoryEntry(for: cacheKey, now: now) {
            switch state {
            case .hit(let meta, _): return meta
            case .negative, .transientFailure: return nil
            }
        }

        if let diskRecord = await diskCache.entry(for: cacheKey, now: Date(timeIntervalSince1970: now)) {
            switch diskRecord.status {
            case .hit:
                if let meta = diskRecord.toMetadata() {
                    storeMemory(.hit(meta, expiresAt: diskRecord.expiresAt), for: cacheKey)
                    return meta
                }
            case .negative:
                storeMemory(.negative(expiresAt: diskRecord.expiresAt), for: cacheKey)
                return nil
            case .transientFailure:
                storeMemory(.transientFailure(expiresAt: diskRecord.expiresAt), for: cacheKey)
                return nil
            }
        }

        // R2-02: Re-check cancellation and memory cache after the disk actor suspension point.
        guard !Task.isCancelled else { return nil }
        if let state = memoryEntry(for: cacheKey, now: Date().timeIntervalSince1970) {
            switch state {
            case .hit(let meta, _): return meta
            case .negative, .transientFailure: return nil
            }
        }

        let sharedTask: Task<LookupOutcome, Never>
        if let existing = inFlightTasks[cacheKey] {
            sharedTask = existing
        } else {
            let capturedSession = session
            let capturedCustomLoader = customLoader
            sharedTask = Task {
                if let capturedCustomLoader {
                    return await capturedCustomLoader(parsed, isSeries, explicitAPIKey)
                }
                return await Self.performLookupChain(
                    parsed: parsed,
                    isSeries: isSeries,
                    explicitAPIKey: explicitAPIKey,
                    session: capturedSession
                )
            }
            inFlightTasks[cacheKey] = sharedTask
        }

        let waiterID = UUID()
        inFlightWaiters[cacheKey, default: []].insert(waiterID)
        let outcome = await withTaskCancellationHandler {
            await sharedTask.value
        } onCancel: {
            Task { [weak self] in
                await self?.releaseWaiter(for: cacheKey, waiterID: waiterID, cancelIfUnused: true)
            }
        }
        await releaseWaiter(for: cacheKey, waiterID: waiterID, cancelIfUnused: false)
        guard !Task.isCancelled else { return nil }

        let finishNow = Date().timeIntervalSince1970
        switch outcome {
        case .hit(let meta):
            let expiresAt = finishNow + hitTTL
            storeMemory(.hit(meta, expiresAt: expiresAt), for: cacheKey)
            await diskCache.store(
                CachedMetadataRecord(
                    schemaVersion: MediaPosterMetadataDiskCache.schemaVersion,
                    posterURLString: meta.posterURL?.absoluteString,
                    backdropURLString: meta.backdropURL?.absoluteString,
                    overview: meta.overview,
                    releaseDate: meta.releaseDate,
                    isSeries: meta.isSeries,
                    status: .hit,
                    expiresAt: expiresAt
                ),
                for: cacheKey,
                now: Date(timeIntervalSince1970: finishNow)
            )
            return meta

        case .negative:
            let expiresAt = finishNow + negativeTTL
            storeMemory(.negative(expiresAt: expiresAt), for: cacheKey)
            await diskCache.store(
                CachedMetadataRecord(
                    schemaVersion: MediaPosterMetadataDiskCache.schemaVersion,
                    posterURLString: nil,
                    backdropURLString: nil,
                    overview: nil,
                    releaseDate: nil,
                    isSeries: isSeries,
                    status: .negative,
                    expiresAt: expiresAt
                ),
                for: cacheKey,
                now: Date(timeIntervalSince1970: finishNow)
            )
            return nil

        case .transientFailure:
            let expiresAt = finishNow + transientTTL
            storeMemory(.transientFailure(expiresAt: expiresAt), for: cacheKey)
            await diskCache.store(
                CachedMetadataRecord(
                    schemaVersion: MediaPosterMetadataDiskCache.schemaVersion,
                    posterURLString: nil,
                    backdropURLString: nil,
                    overview: nil,
                    releaseDate: nil,
                    isSeries: isSeries,
                    status: .transientFailure,
                    expiresAt: expiresAt
                ),
                for: cacheKey,
                now: Date(timeIntervalSince1970: finishNow)
            )
            return nil
        }
    }

    private static func makeCacheKey(parsed: ParsedMediaFilename, isSeries: Bool) -> String {
        let normalizedTitle = parsed.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let yearPart = parsed.year.map(String.init) ?? ""
        let kindPart = isSeries ? "tv" : "movie"
        let hasTMDB = resolvedTMDBConfig(explicitAPIKey: nil) != nil
        return "\(kindPart)|\(normalizedTitle)|\(yearPart)|tmdb:\(hasTMDB ? 1 : 0)"
    }

    private func releaseWaiter(for cacheKey: String, waiterID: UUID, cancelIfUnused: Bool) {
        guard var waiters = inFlightWaiters[cacheKey], waiters.remove(waiterID) != nil else { return }
        if waiters.isEmpty {
            inFlightWaiters.removeValue(forKey: cacheKey)
            if let task = inFlightTasks.removeValue(forKey: cacheKey), cancelIfUnused {
                task.cancel()
            }
        } else {
            inFlightWaiters[cacheKey] = waiters
        }
    }

    private static func performLookupChain(
        parsed: ParsedMediaFilename,
        isSeries: Bool,
        explicitAPIKey: String?,
        session: URLSession
    ) async -> LookupOutcome {
        var sawTransientFailure = false
        let tmdbConfig = resolvedTMDBConfig(explicitAPIKey: explicitAPIKey)

        if let tmdbConfig {
            guard !Task.isCancelled else { return .transientFailure }
            switch await fetchTMDBMetadata(for: parsed, isSeries: isSeries, config: tmdbConfig, session: session) {
            case .hit(let meta): return .hit(meta)
            case .transientFailure: sawTransientFailure = true
            case .negative: break
            }
        }

        guard !Task.isCancelled else { return .transientFailure }
        switch await fetchITunesMetadata(for: parsed, isSeries: isSeries, session: session) {
        case .hit(let meta): return .hit(meta)
        case .transientFailure: sawTransientFailure = true
        case .negative: break
        }

        if isSeries {
            guard !Task.isCancelled else { return .transientFailure }
            switch await fetchTVmazeMetadata(for: parsed, session: session) {
            case .hit(let meta): return .hit(meta)
            case .transientFailure: sawTransientFailure = true
            case .negative: break
            }
        }

        if tmdbConfig == nil && BangumiMetadataProvider.containsCJKOrAnimeHint(parsed.title) {
            guard !Task.isCancelled else { return .transientFailure }
            do {
                if let bgmMeta = try await BangumiMetadataProvider.search(
                    title: parsed.title,
                    year: parsed.year,
                    isSeries: isSeries,
                    session: session
                ) {
                    return .hit(bgmMeta)
                }
            } catch is CancellationError {
                return .transientFailure
            } catch {
                sawTransientFailure = true
            }
        }

        return sawTransientFailure ? .transientFailure : .negative
    }

    private static func fetchTMDBMetadata(
        for parsed: ParsedMediaFilename,
        isSeries: Bool,
        config: TMDBResolvedConfig,
        session: URLSession
    ) async -> LookupOutcome {
        let endpointPath = isSeries ? "/search/tv" : "/search/multi"
        let baseString: String
        switch config {
        case .proxy(let baseURL):
            baseString = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + endpointPath
        case .apiKey, .bearer:
            baseString = "https://api.themoviedb.org/3" + endpointPath
        }
        guard var comps = URLComponents(string: baseString) else { return .negative }
        var items = [
            URLQueryItem(name: "query", value: parsed.title),
            URLQueryItem(name: "language", value: "zh-CN")
        ]
        if case .apiKey(let apiKey) = config {
            items.append(URLQueryItem(name: "api_key", value: apiKey))
        }
        if isSeries, let year = parsed.year {
            items.append(URLQueryItem(name: "first_air_date_year", value: String(year)))
        }
        comps.queryItems = items
        guard let url = comps.url else { return .negative }

        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        request.setValue("application/json", forHTTPHeaderField: "accept")
        if case .bearer(let token) = config {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return .transientFailure
        }
        if http.statusCode == 429 || (500...599).contains(http.statusCode) {
            return .transientFailure
        }
        guard (200...299).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else {
            return .negative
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
        guard let item = matchedItem else { return .negative }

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

        guard posterURL != nil || backdropURL != nil else { return .negative }
        return .hit(HomeMediaMetadata(
            posterURL: posterURL,
            backdropURL: backdropURL,
            overview: overview,
            releaseDate: releaseDate,
            isSeries: resolvedIsSeries
        ))
    }

    private static func fetchITunesMetadata(
        for parsed: ParsedMediaFilename,
        isSeries: Bool,
        session: URLSession
    ) async -> LookupOutcome {
        // Apple's CN storefront does not serve movies/TV shows via iTunes Search; query supported storefronts directly (PERF-05).
        let storefronts = Self.iTunesStorefronts(for: parsed.title, isSeries: isSeries)
        var sawTransient = false
        for country in storefronts {
            guard var comps = URLComponents(string: "https://itunes.apple.com/search") else { continue }
            comps.queryItems = [
                URLQueryItem(name: "term", value: parsed.title),
                URLQueryItem(name: "country", value: country),
                URLQueryItem(name: "media", value: isSeries ? "tvShow" : "movie"),
                URLQueryItem(name: "entity", value: isSeries ? "tvSeason" : "movie"),
                URLQueryItem(name: "limit", value: "5")
            ]
            guard let url = comps.url else { continue }
            var request = URLRequest(url: url)
            request.timeoutInterval = 6
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse else {
                sawTransient = true
                continue
            }
            if http.statusCode == 429 || (500...599).contains(http.statusCode) {
                sawTransient = true
                continue
            }
            guard (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]],
                  !results.isEmpty else {
                continue
            }
            let preferred = results.first(where: { item in
                guard let yr = parsed.year, let release = item["releaseDate"] as? String else { return false }
                return release.hasPrefix("\(yr)-")
            }) ?? results.first
            guard let item = preferred,
                  let posterURL = Self.upgradedITunesArtworkURL(item["artworkUrl100"] as? String) else {
                continue
            }
            let rawDesc = ((item["longDescription"] as? String) ?? (item["shortDescription"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawDate = (item["releaseDate"] as? String).map { String($0.prefix(10)) }
            return .hit(HomeMediaMetadata(
                posterURL: posterURL,
                backdropURL: posterURL,
                overview: (rawDesc?.isEmpty == false) ? rawDesc : nil,
                releaseDate: rawDate,
                isSeries: isSeries
            ))
        }
        return sawTransient ? .transientFailure : .negative
    }

    static func iTunesStorefronts(for title: String, isSeries: Bool) -> [String] {
        // Use HK/TW for CJK movies/shows? Actually HK/US support movies while US supports both movies and TV shows reliably.
        if !isSeries && BangumiMetadataProvider.containsCJKOrAnimeHint(title) {
            return ["hk", "us"]
        }
        return ["us"]
    }

    private static func fetchTVmazeMetadata(for parsed: ParsedMediaFilename, session: URLSession) async -> LookupOutcome {
        guard var comps = URLComponents(string: "https://api.tvmaze.com/search/shows") else { return .negative }
        comps.queryItems = [URLQueryItem(name: "q", value: parsed.title)]
        guard let url = comps.url else { return .negative }
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return .transientFailure
        }
        if http.statusCode == 429 || (500...599).contains(http.statusCode) {
            return .transientFailure
        }
        guard (200...299).contains(http.statusCode),
              let results = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let show = results.first?["show"] as? [String: Any],
              let image = show["image"] as? [String: Any],
              let rawURL = (image["original"] as? String) ?? (image["medium"] as? String),
              let posterURL = URL(string: rawURL.replacingOccurrences(of: "http://", with: "https://")) else {
            return .negative
        }
        let summary = (show["summary"] as? String)?
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let premiered = show["premiered"] as? String
        return .hit(HomeMediaMetadata(
            posterURL: posterURL,
            backdropURL: posterURL,
            overview: (summary?.isEmpty == false) ? summary : nil,
            releaseDate: premiered,
            isSeries: true
        ))
    }

    private func memoryEntry(for key: String, now: TimeInterval) -> CacheState? {
        guard let state = memoryEntries[key] else { return nil }
        guard state.expiresAt > now else {
            memoryEntries.removeValue(forKey: key)
            lruOrder.removeAll { $0 == key }
            return nil
        }
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
        return state
    }

    private func storeMemory(_ state: CacheState, for key: String) {
        memoryEntries[key] = state
        lruOrder.removeAll { $0 == key }
        lruOrder.append(key)
        while lruOrder.count > maxEntries {
            let evicted = lruOrder.removeFirst()
            memoryEntries.removeValue(forKey: evicted)
        }
    }

    static func upgradedITunesArtworkURL(_ raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let upgraded = raw
            .replacingOccurrences(of: "100x100bb", with: "600x600bb")
            .replacingOccurrences(of: "100x100-75", with: "600x600-75")
            .replacingOccurrences(of: "http://", with: "https://")
        return URL(string: upgraded)
    }

    private enum TMDBResolvedConfig {
        case proxy(String)
        case bearer(String)
        case apiKey(String)
    }

    private static func resolvedTMDBConfig(explicitAPIKey: String?) -> TMDBResolvedConfig? {
        func sanitized(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  !trimmed.hasPrefix("$(") else { return nil }
            return trimmed
        }
        if let explicit = sanitized(explicitAPIKey) {
            return .apiKey(explicit)
        }
        if let userKey = sanitized(UserDefaults.standard.string(forKey: "plozz.tmdb.api_key")) {
            return .apiKey(userKey)
        }
        if let proxy = sanitized(Bundle.main.object(forInfoDictionaryKey: "TMDBProxyBaseURL") as? String) {
            return .proxy(proxy)
        }
        if let bearer = sanitized(Bundle.main.object(forInfoDictionaryKey: "TMDBBearerToken") as? String) {
            return .bearer(bearer)
        }
        if let plistKey = sanitized(Bundle.main.object(forInfoDictionaryKey: "TMDBAPIKey") as? String) {
            return .apiKey(plistKey)
        }
        return nil
    }

    /// Resolves a poster URL using the shared coalesced LRU + disk metadata cache.
    public func resolvePosterURL(for parsed: ParsedMediaFilename, explicitAPIKey: String? = nil) async -> URL? {
        if let rich = await resolveRichMetadata(for: parsed, explicitAPIKey: explicitAPIKey), let posterURL = rich.posterURL {
            return posterURL
        }
        return nil
    }
}
