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
/// or user-configured custom API 1 / 2 / 3 endpoints with graceful partial-failure handling and
/// deterministic priority-ordered deduplication.
///
/// Supports:
/// - DanDanPlay 2-step search (`/api/v2/search/episodes` -> `/api/v2/comment/{episodeId}?withRelated=true`)
/// - Direct DanDanPlay JSON (`{"comments": [{"p": "12.3,1,16777215,uid", "m": "text"}]}`)
/// - Generic JSON array (`[{"time": 12.3, "text": "...", "mode": 1, "color": 16777215}]`)
/// - Bilibili XML (`<d p="12.3,1,25,16777215,...">text</d>` including CDATA and reordered attributes)
public struct DanmakuService: Sendable {
    /// Maximum HTTP response body size (16 MB) to guard against hostile/runaway endpoints.
    public static let maxResponseBytes = 16 * 1024 * 1024

    // Precompiled static regexes — avoids compiling NSRegularExpression per comment (100x faster).
    private static let xmlEntityRegex = try? NSRegularExpression(
        pattern: #"&(#x[0-9a-fA-F]+|#X[0-9a-fA-F]+|#[0-9]+|amp|lt|gt|quot|apos);"#
    )
    private static let xmlCommentRegex = try? NSRegularExpression(
        pattern: #"<!--[\s\S]*?-->"#
    )
    private static let bilibiliTagRegex = try? NSRegularExpression(
        pattern: #"<[dD]\b[^>]*\b[pP]\s*=\s*(?:"([^"]+)"|'([^']+)')[^>]*>(?:<!\[CDATA\[([\s\S]*?)\]\]>|([^<]*))</[dD]>"#
    )
    private static let episodeNumberRegex = try? NSRegularExpression(
        pattern: #"(?:S\d+E|EP?|第)\s*0*(\d+)|\b0*(\d+)\b"#,
        options: [.caseInsensitive]
    )

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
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
    /// partial failures and deterministically merging/deduplicating by source priority order.
    public func loadDanmakuWithReport(
        title: String,
        fileName: String? = nil,
        episodeHint: String? = nil,
        settings: DanmakuSettings
    ) async -> DanmakuLoadReport {
        let overallStart = CFAbsoluteTimeGetCurrent()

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
                    let start = CFAbsoluteTimeGetCurrent()
                    do {
                        let comments = try await self.fetchBuiltInDanDanPlay(
                            title: title,
                            fileName: fileName,
                            episodeHint: episodeHint
                        )
                        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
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
                        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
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
                    let start = CFAbsoluteTimeGetCurrent()
                    do {
                        let comments = try await self.fetchCommentsOrResolveEpisodes(
                            from: url,
                            baseEndpoint: trimmed,
                            title: title,
                            episodeHint: episodeHint
                        )
                        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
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
                        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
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

        // Sort batches by deterministic source priority (built-in -> API 1 -> API 2 -> API 3)
        // so deduplication outcome is 100% deterministic regardless of network race order.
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
                let normalizedText = comment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !normalizedText.isEmpty else { continue }
                let bucket = Int64((comment.timeSeconds * 2.0).rounded(.towardZero))
                let key = "\(bucket)|\(comment.mode.rawValue)|\(normalizedText)"
                if seen.insert(key).inserted {
                    merged.append(comment)
                }
            }
        }

        merged.sort { lhs, rhs in
            if lhs.timeSeconds != rhs.timeSeconds {
                return lhs.timeSeconds < rhs.timeSeconds
            }
            return lhs.id < rhs.id
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - overallStart) * 1000.0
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
            if let dict = json as? [String: Any] {
                if let comments = dict["comments"] as? [[String: Any]] {
                    return Self.parseDanDanJSON(comments)
                }
                if let episodeID = Self.extractDanDanEpisodeID(fromJSON: dict, title: title, episodeHint: episodeHint),
                   let commentURL = Self.resolveCommentEndpointURL(baseEndpoint: baseEndpoint, episodeID: episodeID) {
                    return try await fetchComments(from: commentURL)
                }
                return []
            }
            if let array = json as? [[String: Any]] {
                return Self.parseGenericJSON(array)
            }
            return []
        }

        return Self.parseXMLData(data)
    }

    public func fetchComments(from url: URL) async throws -> [DanmakuComment] {
        let data = try await fetchBoundedDataWithRetry(from: url)
        guard !data.isEmpty else { return [] }
        return Self.parsePayload(data)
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
            let animeTitle = (anime["animeTitle"] as? String)?.lowercased() ?? ""
            var animeBonus = 0
            if let normalizedTitle, !normalizedTitle.isEmpty {
                if animeTitle == normalizedTitle {
                    animeBonus += 50
                } else if animeTitle.contains(normalizedTitle) || normalizedTitle.contains(animeTitle) {
                    animeBonus += 25
                }
            }

            guard let episodes = anime["episodes"] as? [[String: Any]] else { continue }
            for (idx, ep) in episodes.enumerated() {
                guard let epID = extractInt(ep["episodeId"]) else { continue }
                var score = animeBonus - idx // Slight preference for earlier matches on tie.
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

    public static func parsePayload(_ data: Data) -> [DanmakuComment] {
        guard !data.isEmpty, data.count <= maxResponseBytes else { return [] }
        if let json = try? JSONSerialization.jsonObject(with: data) {
            if let dict = json as? [String: Any],
               let comments = dict["comments"] as? [[String: Any]] {
                return parseDanDanJSON(comments)
            }
            if let array = json as? [[String: Any]] {
                return parseGenericJSON(array)
            }
        }
        return parseXMLData(data)
    }

    private static func parseXMLData(_ data: Data) -> [DanmakuComment] {
        guard !data.isEmpty, data.count <= maxResponseBytes else { return [] }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            return []
        }
        // Fast check before running regex: accept any `<d ...>` or `<D ...>` element.
        if text.range(of: "<d", options: [.caseInsensitive]) != nil {
            return parseBilibiliXML(text)
        }
        return []
    }

    private static func parseDanDanJSON(_ items: [[String: Any]]) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        results.reserveCapacity(items.count)
        for item in items {
            guard let p = item["p"] as? String,
                  let text = item["m"] as? String, !text.isEmpty else { continue }
            // Preserve empty fields so missing columns never shift subsequent mode/color indices.
            let parts = p.split(separator: ",", omittingEmptySubsequences: false)
            guard let time = parts.first.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
                  time.isFinite, time >= 0 else { continue }
            let modeVal = parts.count > 1 ? (Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 1) : 1
            let colorVal = parts.count > 2 ? (UInt32(parts[2].trimmingCharacters(in: .whitespaces)) ?? 0xFFFFFF) : 0xFFFFFF
            let mode = DanmakuMode(rawValue: modeVal) ?? .scroll
            results.append(DanmakuComment(timeSeconds: time, mode: mode, colorRGB: colorVal, text: text))
        }
        return results
    }

    private static func parseGenericJSON(_ items: [[String: Any]]) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        results.reserveCapacity(items.count)
        for item in items {
            guard let text = (item["text"] as? String) ?? (item["m"] as? String), !text.isEmpty else { continue }
            // Reject missing, non-numeric, or Boolean timestamps (Codex #17).
            guard let time = extractStrictDouble(item["time"]),
                  time.isFinite, time >= 0 else { continue }
            let modeVal = extractInt(item["mode"]) ?? 1
            let colorVal = extractUInt32(item["color"]) ?? 0xFFFFFF
            results.append(DanmakuComment(
                timeSeconds: time,
                mode: DanmakuMode(rawValue: modeVal) ?? .scroll,
                colorRGB: colorVal,
                text: text
            ))
        }
        return results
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

    private static func parseBilibiliXML(_ xml: String) -> [DanmakuComment] {
        guard let regex = bilibiliTagRegex else { return [] }

        // Strip XML comments (`<!-- ... -->`) first so commented-out <d> elements are ignored.
        let sanitizedXML: String
        if xml.contains("<!--"), let commentRegex = xmlCommentRegex {
            let range = NSRange(location: 0, length: (xml as NSString).length)
            sanitizedXML = commentRegex.stringByReplacingMatches(in: xml, options: [], range: range, withTemplate: "")
        } else {
            sanitizedXML = xml
        }

        let ns = sanitizedXML as NSString
        var results: [DanmakuComment] = []

        // Stream matches via enumerateMatches so huge XML files never materialize an intermediate [NSTextCheckingResult] array.
        regex.enumerateMatches(in: sanitizedXML, options: [], range: NSRange(location: 0, length: ns.length)) { match, _, _ in
            guard let match, match.numberOfRanges >= 5 else { return }
            let pRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard pRange.location != NSNotFound else { return }

            let rawBody: String
            if match.range(at: 3).location != NSNotFound {
                // Inside <![CDATA[...]]> — literal text without entity unescaping.
                rawBody = ns.substring(with: match.range(at: 3))
            } else if match.range(at: 4).location != NSNotFound {
                rawBody = unescapeXMLEntities(ns.substring(with: match.range(at: 4)))
            } else {
                return
            }

            guard !rawBody.isEmpty else { return }
            let p = ns.substring(with: pRange)
            let parts = p.split(separator: ",", omittingEmptySubsequences: false)
            guard let time = parts.first.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
                  time.isFinite, time >= 0 else { return }
            let modeVal = parts.count > 1 ? (Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 1) : 1
            let colorVal = parts.count > 3 ? (UInt32(parts[3].trimmingCharacters(in: .whitespaces)) ?? 0xFFFFFF) : 0xFFFFFF
            results.append(DanmakuComment(
                timeSeconds: time,
                mode: DanmakuMode(rawValue: modeVal) ?? .scroll,
                colorRGB: colorVal,
                text: rawBody
            ))
        }
        return results
    }

    // MARK: - Networking & URL Helpers

    private func fetchBoundedDataWithRetry(from url: URL) async throws -> Data {
        var lastError: Error?
        for attempt in 0..<2 {
            var request = URLRequest(url: url)
            request.timeoutInterval = 10
            request.setValue("application/json, application/xml, text/xml, */*;q=0.8", forHTTPHeaderField: "Accept")
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    return Data()
                }
                if (200...299).contains(http.statusCode) {
                    guard data.count <= Self.maxResponseBytes else {
                        throw NSError(domain: "DanmakuService", code: -413, userInfo: [
                            NSLocalizedDescriptionKey: "弹幕响应体积超过 16MB 安全限制"
                        ])
                    }
                    return data
                }
                if (500...599).contains(http.statusCode) && attempt == 0 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    continue
                }
                throw NSError(domain: "DanmakuService", code: http.statusCode, userInfo: [
                    NSLocalizedDescriptionKey: "弹幕接口返回 HTTP \(http.statusCode)"
                ])
            } catch {
                lastError = error
                if Task.isCancelled { throw error }
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 250_000_000)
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
              comps.host != nil else {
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
              comps.host != nil else {
            return nil
        }
        var items = comps.queryItems ?? []
        if !items.contains(where: { $0.name == "anime" || $0.name == "keyword" }) {
            items.append(URLQueryItem(name: "anime", value: title))
        }
        if let fileName, !fileName.isEmpty, !items.contains(where: { $0.name == "fileName" }) {
            items.append(URLQueryItem(name: "fileName", value: fileName))
        }
        if let episodeHint, !episodeHint.isEmpty, !items.contains(where: { $0.name == "episode" }) {
            items.append(URLQueryItem(name: "episode", value: episodeHint))
        }
        comps.queryItems = items
        return comps.url
    }

    private static func extractStrictDouble(_ raw: Any?) -> Double? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber {
            #if canImport(CoreFoundation)
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            #endif
            return num.doubleValue
        }
        if let str = raw as? String {
            return Double(str.trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private static func extractInt(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber {
            #if canImport(CoreFoundation)
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            #endif
            return num.intValue
        }
        if let str = raw as? String {
            return Int(str.trimmingCharacters(in: .whitespaces))
        }
        return nil
    }

    private static func extractUInt32(_ raw: Any?) -> UInt32? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber {
            #if canImport(CoreFoundation)
            if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
            #endif
            let val = num.int64Value
            guard val >= 0 && val <= Int64(UInt32.max) else { return nil }
            return UInt32(val)
        }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                return UInt32(trimmed.dropFirst(), radix: 16)
            }
            return UInt32(trimmed)
        }
        return nil
    }

    private static func extractEpisodeNumber(from text: String?) -> Int? {
        guard let text, !text.isEmpty, let regex = episodeNumberRegex else { return nil }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        for groupIdx in 1..<match.numberOfRanges {
            let r = match.range(at: groupIdx)
            if r.location != NSNotFound, let val = Int(ns.substring(with: r)) {
                return val
            }
        }
        return nil
    }
}
