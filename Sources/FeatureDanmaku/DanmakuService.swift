import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// Outcome of fetching a single danmaku source during multi-source concurrent loading.
public enum DanmakuSourceFetchStatus: Equatable, Sendable {
    case succeeded(count: Int, elapsedMs: Double)
    case failed(reason: String, elapsedMs: Double)
    case skipped(reason: String)
}

/// Per-source telemetry item returned by `DanmakuService.loadDanmakuWithReport(...)`.
public struct DanmakuSourceReport: Equatable, Identifiable, Sendable {
    public let id: String
    public let sourceName: String
    public let status: DanmakuSourceFetchStatus

    public init(id: String, sourceName: String, status: DanmakuSourceFetchStatus) {
        self.id = id
        self.sourceName = sourceName
        self.status = status
    }
}

/// Aggregate result of multi-source concurrent danmaku loading with deterministic deduplication.
public struct DanmakuLoadReport: Equatable, Sendable {
    public let comments: [DanmakuComment]
    public let sources: [DanmakuSourceReport]
    public let rawCount: Int
    public let deduplicatedCount: Int
    public let elapsedMs: Double

    public init(
        comments: [DanmakuComment],
        sources: [DanmakuSourceReport],
        rawCount: Int,
        deduplicatedCount: Int,
        elapsedMs: Double
    ) {
        self.comments = comments
        self.sources = sources
        self.rawCount = rawCount
        self.deduplicatedCount = deduplicatedCount
        self.elapsedMs = elapsedMs
    }
}

/// Fetches and parses danmaku comments from built-in DanDanPlay (2-step search -> episode comments)
/// or user-configured custom API 1 / 2 / 3 endpoints with graceful partial-failure handling,
/// optional compressed local disk caching with ETag/TTL, and deterministic priority-ordered deduplication.
///
/// Supports:
/// - DanDanPlay 2-step search (`/api/v2/search/episodes` -> `/api/v2/comment/{episodeId}?withRelated=true`)
/// - Direct DanDanPlay JSON (`{"comments": [{"p": "12.3,1,16777215,uid", "m": "text"}]}`)
/// - Bilibili XML (`<d p="12.3,1,25,16777215,...">text</d>` CDATA-safe) & Bilibili JSON (`elems`)
/// - AcFun JSON (`danmakus` / compact `c`+`m` array)
/// - Niconico XML (`<chat vpos="...">`) & Niconico JSON (`threads[].comments[]`)
/// - Generic JSON array (`[{"time": 12.3, "text": "...", "mode": 1, "color": 16777215}]`)
public struct DanmakuService: Sendable {
    /// Shared default instance (fixes B052 cross-module calls from `PersonalMediaAppIntegration`).
    public static let shared = DanmakuService()

    /// Maximum HTTP response body size (16 MB) to guard against hostile/runaway endpoints.
    public static let maxResponseBytes = 16 * 1024 * 1024

    // Precompiled static regexes.
    private static let xmlEntityRegex = try? NSRegularExpression(
        pattern: #"&(#x[0-9a-fA-F]+|#X[0-9a-fA-F]+|#[0-9]+|amp|lt|gt|quot|apos);"#
    )
    // Prioritized explicit episode markers (S01E05 / EP05 / 第05集) checked before bare numbers (fixes B058).
    private static let explicitEpisodeNumberRegex = try? NSRegularExpression(
        pattern: #"(?:S\d+\s*E|EP|E|第)\s*0*(\d+)(?:\s*[集话話回])?"#,
        options: [.caseInsensitive]
    )
    private static let fallbackNumberRegex = try? NSRegularExpression(
        pattern: #"(?<!\d)0*(\d{1,3})(?!\d)"#
    )

    private let session: URLSession
    private let diskCache: DanmakuLocalDiskCache?

    public init(
        session: URLSession = .shared,
        diskCache: DanmakuLocalDiskCache? = .shared
    ) {
        self.session = session
        self.diskCache = diskCache
    }

    public func loadDanmaku(
        title: String,
        fileName: String? = nil,
        episodeHint: String? = nil,
        settings: DanmakuSettings
    ) async -> [DanmakuComment] {
        let report = await loadDanmakuWithReport(
            title: title,
            fileName: fileName,
            episodeHint: episodeHint,
            settings: settings
        )
        return report.comments
    }

    /// Concurrently fetches built-in DanDanPlay + enabled custom API 1/2/3 endpoints, isolating
    /// partial failures, caching compressed results on disk, and deterministically deduplicating by source priority.
    public func loadDanmakuWithReport(
        title: String,
        fileName: String? = nil,
        episodeHint: String? = nil,
        settings: DanmakuSettings
    ) async -> DanmakuLoadReport {
        let overallStart = ProcessInfo.processInfo.systemUptime
        let cacheKey = DanmakuLocalDiskCache.makeKey(
            title: title,
            episodeHint: episodeHint,
            fileHash: fileName
        )

        struct IndexedSourceResult: Sendable {
            let priority: Int
            let report: DanmakuSourceReport
            let comments: [DanmakuComment]
        }

        var indexedResults: [IndexedSourceResult] = []
        var skippedReports: [DanmakuSourceReport] = []

        await withTaskGroup(of: IndexedSourceResult.self) { group in
            if settings.useBuiltInDanmaku {
                group.addTask {
                    let start = ProcessInfo.processInfo.systemUptime
                    do {
                        let comments = try await self.fetchBuiltInDanDanPlay(
                            title: title,
                            fileName: fileName,
                            episodeHint: episodeHint
                        )
                        let ms = max(0.0, (ProcessInfo.processInfo.systemUptime - start) * 1000.0)
                        return IndexedSourceResult(
                            priority: 0,
                            report: DanmakuSourceReport(
                                id: "builtin",
                                sourceName: "内置 DanDanPlay",
                                status: .succeeded(count: comments.count, elapsedMs: ms)
                            ),
                            comments: comments
                        )
                    } catch {
                        let ms = max(0.0, (ProcessInfo.processInfo.systemUptime - start) * 1000.0)
                        return IndexedSourceResult(
                            priority: 0,
                            report: DanmakuSourceReport(
                                id: "builtin",
                                sourceName: "内置 DanDanPlay",
                                status: .failed(reason: error.localizedDescription, elapsedMs: ms)
                            ),
                            comments: []
                        )
                    }
                }
            }

            for (offset, endpoint) in settings.apiEndpoints.enumerated() where endpoint.isEnabled {
                let priority = offset + 1
                let trimmed = endpoint.urlString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      let url = self.buildSearchURL(base: trimmed, title: title, fileName: fileName, episodeHint: episodeHint) else {
                    skippedReports.append(DanmakuSourceReport(
                        id: "api-\(endpoint.id)",
                        sourceName: endpoint.title,
                        status: .skipped(reason: "API 地址为空或格式无效")
                    ))
                    continue
                }
                group.addTask {
                    let start = ProcessInfo.processInfo.systemUptime
                    do {
                        let comments = try await self.fetchCommentsOrResolveEpisodes(
                            from: url,
                            baseEndpoint: trimmed,
                            title: title,
                            episodeHint: episodeHint
                        )
                        let ms = max(0.0, (ProcessInfo.processInfo.systemUptime - start) * 1000.0)
                        return IndexedSourceResult(
                            priority: priority,
                            report: DanmakuSourceReport(
                                id: "api-\(endpoint.id)",
                                sourceName: endpoint.title,
                                status: .succeeded(count: comments.count, elapsedMs: ms)
                            ),
                            comments: comments
                        )
                    } catch {
                        let ms = max(0.0, (ProcessInfo.processInfo.systemUptime - start) * 1000.0)
                        return IndexedSourceResult(
                            priority: priority,
                            report: DanmakuSourceReport(
                                id: "api-\(endpoint.id)",
                                sourceName: endpoint.title,
                                status: .failed(reason: error.localizedDescription, elapsedMs: ms)
                            ),
                            comments: []
                        )
                    }
                }
            }

            for await item in group {
                indexedResults.append(item)
            }
        }

        // Deterministic priority merge (built-in -> API 1 -> API 2 -> API 3).
        indexedResults.sort { $0.priority < $1.priority }

        var allReports = indexedResults.map(\.report)
        allReports.append(contentsOf: skippedReports)

        let totalRaw = indexedResults.reduce(0) { $0 + $1.comments.count }
        var seen = Set<String>()
        seen.reserveCapacity(totalRaw)
        var merged: [DanmakuComment] = []
        merged.reserveCapacity(totalRaw)

        for batch in indexedResults {
            for comment in batch.comments {
                guard comment.timeSeconds.isFinite, comment.timeSeconds >= 0, comment.timeSeconds < 1e9 else {
                    continue
                }
                let trimmedText = comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedText.isEmpty else { continue }
                let bucket = Int64((comment.timeSeconds * 2.0).rounded(.towardZero))
                let key = "\(bucket)|\(comment.mode.rawValue)|\(trimmedText.lowercased())"
                if seen.insert(key).inserted {
                    let cleanComment = trimmedText == comment.text ? comment : comment.with(text: trimmedText)
                    merged.append(cleanComment)
                }
            }
        }

        merged.sort { lhs, rhs in
            if lhs.timeSeconds != rhs.timeSeconds {
                return lhs.timeSeconds < rhs.timeSeconds
            }
            return lhs.id < rhs.id
        }

        // Persist non-empty results to compressed disk cache; fallback to offline cache when all live fetches fail.
        if !merged.isEmpty, let cache = diskCache {
            await cache.save(DanmakuDiskCacheEntry(key: cacheKey, comments: merged))
        } else if merged.isEmpty, let cache = diskCache,
                  let offline = await cache.load(forKey: cacheKey, allowExpired: true),
                  !offline.comments.isEmpty {
            merged = offline.comments
            allReports.append(DanmakuSourceReport(
                id: "disk-cache",
                sourceName: "本地离线缓存",
                status: .succeeded(count: merged.count, elapsedMs: 0.5)
            ))
        }

        let elapsedMs = max(0.0, (ProcessInfo.processInfo.systemUptime - overallStart) * 1000.0)
        return DanmakuLoadReport(
            comments: merged,
            sources: allReports,
            rawCount: totalRaw,
            deduplicatedCount: merged.count,
            elapsedMs: elapsedMs
        )
    }

    private func fetchBuiltInDanDanPlay(
        title: String,
        fileName: String?,
        episodeHint: String?
    ) async throws -> [DanmakuComment] {
        let searchBase = "https://api.dandanplay.net/api/v2/search/episodes"
        guard let searchURL = buildSearchURL(base: searchBase, title: title, fileName: fileName, episodeHint: episodeHint) else {
            return []
        }
        return try await fetchCommentsOrResolveEpisodes(
            from: searchURL,
            baseEndpoint: "https://api.dandanplay.net",
            title: title,
            episodeHint: episodeHint
        )
    }

    /// Fetches a URL; if it returns DanDanPlay episode search results (`animes[].episodes[].episodeId`),
    /// automatically performs step 2 to fetch `/api/v2/comment/{episodeId}?withRelated=true`.
    public func fetchCommentsOrResolveEpisodes(
        from url: URL,
        baseEndpoint: String,
        title: String? = nil,
        episodeHint: String? = nil
    ) async throws -> [DanmakuComment] {
        let data = try await fetchBoundedDataWithRetry(from: url)
        guard !data.isEmpty else { return [] }

        // Parse JSON ONCE so episode-search responses are never deserialized twice.
        if let json = try? JSONSerialization.jsonObject(with: data) {
            if let dict = json as? [String: Any],
               dict["comments"] == nil,
               dict["elems"] == nil,
               dict["danmakus"] == nil,
               dict["threads"] == nil,
               let episodeID = Self.extractDanDanEpisodeID(fromJSON: dict, title: title, episodeHint: episodeHint),
               let commentURL = Self.resolveCommentEndpointURL(baseEndpoint: baseEndpoint, episodeID: episodeID) {
                return try await fetchComments(from: commentURL)
            }
            let (parsed, _) = DanmakuPlatformParsers.parseJSONObject(json)
            return parsed
        }

        return Self.parseXMLData(data)
    }

    public func fetchComments(from url: URL) async throws -> [DanmakuComment] {
        let cacheKey = DanmakuLocalDiskCache.makeKey(title: url.absoluteString)
        let storedETag: String?
        if let cache = diskCache {
            if let fresh = await cache.load(forKey: cacheKey, allowExpired: false) {
                return fresh.comments
            }
            storedETag = await cache.storedETag(forKey: cacheKey)
        } else {
            storedETag = nil
        }

        let (data, etag, notModified) = try await fetchBoundedDataWithETag(from: url, ifNoneMatch: storedETag)
        let responseData: Data
        let responseETag: String?
        if notModified {
            if let cache = diskCache,
               let cached = await cache.load(forKey: cacheKey, allowExpired: true) {
                await cache.touch(forKey: cacheKey, etag: etag)
                return cached.comments
            }
            // Cache entry was evicted or unreadable despite 304: re-fetch unconditioned.
            let (freshData, freshETag, _) = try await fetchBoundedDataWithETag(from: url, ifNoneMatch: nil)
            responseData = freshData
            responseETag = freshETag
        } else {
            responseData = data
            responseETag = etag
        }
        guard !responseData.isEmpty else { return [] }
        let parsed = Self.parsePayload(responseData)
        if !parsed.isEmpty, let cache = diskCache {
            await cache.save(DanmakuDiskCacheEntry(key: cacheKey, etag: responseETag, comments: parsed))
        }
        return parsed
    }

    /// Extracts the best-matching DanDanPlay `episodeId` using optional title and episode hints.
    public static func extractDanDanEpisodeID(
        from data: Data,
        title: String? = nil,
        episodeHint: String? = nil
    ) -> Int? {
        guard let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return extractDanDanEpisodeID(fromJSON: dict, title: title, episodeHint: episodeHint)
    }

    public static func extractFirstDanDanEpisodeID(from data: Data) -> Int? {
        extractDanDanEpisodeID(from: data, title: nil, episodeHint: nil)
    }

    private static func extractDanDanEpisodeID(
        fromJSON dict: [String: Any],
        title: String?,
        episodeHint: String?
    ) -> Int? {
        guard let animes = dict["animes"] as? [[String: Any]], !animes.isEmpty else {
            return nil
        }

        let normalizedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let desiredEpisodeNumber = extractEpisodeNumber(from: episodeHint) ?? extractEpisodeNumber(from: title)

        var bestEpisodeID: Int?
        var bestScore = Int.min

        for anime in animes {
            let animeTitle = (anime["animeTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            var animeBonus = 0
            if let normalizedTitle, !normalizedTitle.isEmpty, !animeTitle.isEmpty {
                if animeTitle == normalizedTitle {
                    animeBonus += 50
                } else if animeTitle.count >= 2 && (animeTitle.contains(normalizedTitle) || normalizedTitle.contains(animeTitle)) {
                    animeBonus += 25
                }
            }

            guard let episodes = anime["episodes"] as? [[String: Any]] else { continue }
            for (idx, ep) in episodes.enumerated() {
                guard let epID = DanmakuPlatformParsers.extractInt(ep["episodeId"]) else { continue }
                var score = animeBonus - idx
                let epTitle = (ep["episodeTitle"] as? String)?.lowercased() ?? ""

                if let hint = episodeHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                   !hint.isEmpty,
                   epTitle.contains(hint) {
                    score += 80
                }
                if let desiredNum = desiredEpisodeNumber,
                   let candidateNum = extractEpisodeNumber(from: epTitle),
                   candidateNum == desiredNum {
                    score += 100
                }
                if score > bestScore {
                    bestScore = score
                    bestEpisodeID = epID
                }
            }
        }
        return bestEpisodeID
    }

    /// Parses any supported JSON (DanDanPlay / Bilibili / AcFun / Niconico / Generic) or XML (Bilibili / Niconico) payload.
    public static func parsePayload(_ data: Data) -> [DanmakuComment] {
        guard !data.isEmpty, data.count <= maxResponseBytes else { return [] }
        if let json = try? JSONSerialization.jsonObject(with: data) {
            let (parsed, _) = DanmakuPlatformParsers.parseJSONObject(json)
            if !parsed.isEmpty {
                return parsed
            }
        }
        return parseXMLData(data)
    }

    private static func parseXMLData(_ data: Data) -> [DanmakuComment] {
        guard !data.isEmpty, data.count <= maxResponseBytes else { return [] }
        // Uses UTF-8 -> UTF-16 -> GB18030 -> ISO-Latin-1 fallback (fixes B053).
        guard let text = DanmakuPlatformParsers.decodeTextWithFallback(data) else {
            return []
        }
        if text.range(of: "<d", options: [.caseInsensitive]) != nil {
            let bilibili = DanmakuPlatformParsers.parseBilibiliXML(text)
            if !bilibili.isEmpty { return bilibili }
        }
        if text.range(of: "<chat", options: [.caseInsensitive]) != nil {
            return DanmakuPlatformParsers.parseNiconicoXML(text)
        }
        return []
    }

    /// Single-pass XML entity decoder supporting `&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`,
    /// decimal (`&#123;`), and hexadecimal (`&#x1F600;`) character references without double-unescaping.
    public static func unescapeXMLEntities(_ raw: String) -> String {
        guard raw.contains("&"), let regex = xmlEntityRegex else { return raw }
        let ns = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return raw }

        var result = ""
        result.reserveCapacity(raw.count)
        var cursor = 0

        for match in matches {
            let fullRange = match.range
            if fullRange.location > cursor {
                result.append(ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor)))
            }
            let token = ns.substring(with: match.range(at: 1))
            let replacement: String
            switch token {
            case "amp": replacement = "&"
            case "lt": replacement = "<"
            case "gt": replacement = ">"
            case "quot": replacement = "\""
            case "apos": replacement = "'"
            default:
                if token.hasPrefix("#x") || token.hasPrefix("#X"),
                   let value = UInt32(token.dropFirst(2), radix: 16),
                   let scalar = UnicodeScalar(value) {
                    replacement = String(scalar)
                } else if token.hasPrefix("#"),
                          let value = UInt32(token.dropFirst(1), radix: 10),
                          let scalar = UnicodeScalar(value) {
                    replacement = String(scalar)
                } else {
                    replacement = ns.substring(with: fullRange)
                }
            }
            result.append(replacement)
            cursor = fullRange.location + fullRange.length
        }

        if cursor < ns.length {
            result.append(ns.substring(with: NSRange(location: cursor, length: ns.length - cursor)))
        }
        return result
    }

    // MARK: - Networking & URL Helpers

    private func fetchBoundedDataWithRetry(from url: URL) async throws -> Data {
        let (data, _, _) = try await fetchBoundedDataWithETag(from: url, ifNoneMatch: nil)
        return data
    }

    private func fetchBoundedDataWithETag(
        from url: URL,
        ifNoneMatch: String?
    ) async throws -> (data: Data, etag: String?, notModified: Bool) {
        var lastError: Error?
        for attempt in 0..<2 {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.timeoutInterval = 12
            request.setValue("application/json, application/xml, text/xml, */*;q=0.8", forHTTPHeaderField: "Accept")
            if let ifNoneMatch, !ifNoneMatch.isEmpty {
                request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
            }
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw NSError(domain: "DanmakuService", code: -2, userInfo: [
                        NSLocalizedDescriptionKey: "弹幕接口返回非 HTTP 响应"
                    ])
                }
                let etag = http.value(forHTTPHeaderField: "ETag")
                if http.statusCode == 304 {
                    return (Data(), etag ?? ifNoneMatch, true)
                }
                if (200...299).contains(http.statusCode) {
                    if http.expectedContentLength > Int64(Self.maxResponseBytes) || data.count > Self.maxResponseBytes {
                        throw NSError(domain: "DanmakuService", code: -413, userInfo: [
                            NSLocalizedDescriptionKey: "弹幕响应体积超过 16MB 安全限制"
                        ])
                    }
                    return (data, etag, false)
                }
                let isRetryableStatus = (500...599).contains(http.statusCode) || http.statusCode == 429
                if isRetryableStatus && attempt == 0 {
                    // Propagate Task cancellation cleanly instead of swallowing it (fixes B055).
                    try await Task.sleep(nanoseconds: http.statusCode == 429 ? 500_000_000 : 250_000_000)
                    continue
                }
                throw NSError(domain: "DanmakuService", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "弹幕接口返回 HTTP \(http.statusCode)"
                ])
            } catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                    throw error
                }
                lastError = error
                if attempt == 0 {
                    try await Task.sleep(nanoseconds: 250_000_000)
                    continue
                }
            }
        }
        throw lastError ?? NSError(domain: "DanmakuService", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "弹幕加载失败"
        ])
    }

    /// Resolves `/api/v2/comment/{episodeId}?withRelated=true` while preserving reverse-proxy subpaths.
    internal static func resolveCommentEndpointURL(baseEndpoint: String, episodeID: Int) -> URL? {
        guard var comps = URLComponents(string: baseEndpoint),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        let existingPath = comps.path
        let prefixPath: String
        if let range = existingPath.range(of: "/api/v2/") {
            prefixPath = String(existingPath[..<range.lowerBound])
        } else {
            prefixPath = existingPath.hasSuffix("/") ? String(existingPath.dropLast()) : existingPath
        }
        comps.path = "\(prefixPath)/api/v2/comment/\(episodeID)"
        comps.queryItems = [URLQueryItem(name: "withRelated", value: "true")]
        return comps.url
    }

    private func buildSearchURL(
        base: String,
        title: String,
        fileName: String?,
        episodeHint: String?
    ) -> URL? {
        guard var comps = URLComponents(string: base),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            return nil
        }

        // Preserve direct static XML/JSON/ASS URLs untouched (fixes B056).
        let lowerPath = comps.path.lowercased()
        if lowerPath.hasSuffix(".xml") || lowerPath.hasSuffix(".json") || lowerPath.hasSuffix(".ass") {
            return comps.url
        }

        var items = comps.queryItems ?? []
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty, !items.contains(where: { $0.name == "anime" || $0.name == "keyword" }) {
            items.append(URLQueryItem(name: "anime", value: trimmedTitle))
        }
        if let fileName = fileName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !fileName.isEmpty,
           !items.contains(where: { $0.name == "fileName" }) {
            items.append(URLQueryItem(name: "fileName", value: fileName))
        }
        if let episodeHint = episodeHint?.trimmingCharacters(in: .whitespacesAndNewlines),
           !episodeHint.isEmpty,
           !items.contains(where: { $0.name == "episode" }) {
            items.append(URLQueryItem(name: "episode", value: episodeHint))
        }
        comps.queryItems = items.isEmpty ? nil : items
        return comps.url
    }

    private static func extractEpisodeNumber(from text: String?) -> Int? {
        guard let text, !text.isEmpty else { return nil }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)

        // Check explicit markers first so years like "2024 Anime S02E05" match 5, not 2024 (fixes B058).
        if let explicitRegex = explicitEpisodeNumberRegex,
           let match = explicitRegex.firstMatch(in: text, options: [], range: range),
           match.numberOfRanges >= 2 {
            let r = match.range(at: 1)
            if r.location != NSNotFound, let val = Int(ns.substring(with: r)) {
                return val
            }
        }
        if let fallbackRegex = fallbackNumberRegex,
           let match = fallbackRegex.firstMatch(in: text, options: [], range: range),
           match.numberOfRanges >= 2 {
            let r = match.range(at: 1)
            if r.location != NSNotFound, let val = Int(ns.substring(with: r)) {
                return val
            }
        }
        return nil
    }
}
