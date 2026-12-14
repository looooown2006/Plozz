import Foundation
import CoreModels
import MediaTransportCore
#if canImport(Darwin)
import Darwin
#endif

/// Thread-safe box wrapping `UserDefaults` for Swift 6 strict concurrency.
private final class LocalSendableUserDefaults: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }
}

/// Thread-safe box wrapping `FileHandle` for Swift 6.2.4 strict concurrency (B030).
private final class SendableFileHandleBox: @unchecked Sendable {
    let handle: FileHandle
    let fileDescriptor: Int32

    init(_ handle: FileHandle) {
        self.handle = handle
        self.fileDescriptor = handle.fileDescriptor
    }
}

/// Result of resolving a security-scoped bookmark, including auto-healed bookmark data when stale (P04/P023).
public struct LocalBookmarkResolution: Hashable, Sendable {
    public let url: URL
    public let refreshedBookmarkData: Data?
    public let wasStale: Bool
    public let healed: Bool

    public init(url: URL, refreshedBookmarkData: Data?, wasStale: Bool, healed: Bool) {
        self.url = url
        self.refreshedBookmarkData = refreshedBookmarkData
        self.wasStale = wasStale
        self.healed = healed
    }
}

/// Represents an imported local folder or sandbox media directory.
public struct LocalMediaSource: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var displayName: String
    public var bookmarkData: Data?
    public var fallbackPath: String
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        displayName: String,
        bookmarkData: Data? = nil,
        fallbackPath: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.displayName = displayName
        self.bookmarkData = bookmarkData
        self.fallbackPath = fallbackPath
        self.createdAt = createdAt
    }

    /// Resolves the security-scoped bookmark and generates refreshed bookmark bytes if the bookmark is stale (P04/P023).
    public func resolveBookmark() -> LocalBookmarkResolution {
        if let bookmarkData {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    let refreshed = try? url.bookmarkData(
                        options: [],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    )
                    return LocalBookmarkResolution(
                        url: url,
                        refreshedBookmarkData: refreshed,
                        wasStale: true,
                        healed: refreshed != nil
                    )
                }
                return LocalBookmarkResolution(
                    url: url,
                    refreshedBookmarkData: nil,
                    wasStale: false,
                    healed: false
                )
            }
        }
        return LocalBookmarkResolution(
            url: URL(fileURLWithPath: fallbackPath, isDirectory: true),
            refreshedBookmarkData: nil,
            wasStale: bookmarkData != nil,
            healed: false
        )
    }

    public func resolveURL() -> URL {
        resolveBookmark().url
    }
}

// MARK: - Sidecar Subtitle & NFO Auto-Discovery (P04 / P024 / P025 / B028 / B029)

/// Discovered external subtitle sidecar paired with a local video file.
public struct LocalSubtitleSidecar: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let url: URL
    public let relativePath: String
    public let fileName: String
    public let format: String
    public let languageCode: String?
    public let isForced: Bool
    public let isSDH: Bool
    public let byteSize: Int64?

    public init(
        url: URL,
        relativePath: String,
        fileName: String,
        format: String,
        languageCode: String? = nil,
        isForced: Bool = false,
        isSDH: Bool = false,
        byteSize: Int64? = nil
    ) {
        self.id = relativePath
        self.url = url
        self.relativePath = relativePath
        self.fileName = fileName
        self.format = format
        self.languageCode = languageCode
        self.isForced = isForced
        self.isSDH = isSDH
        self.byteSize = byteSize
    }
}

/// Parsed Kodi/Emby/Jellyfin `.nfo` metadata discovered alongside a local media file (P025).
public struct LocalNFOMetadata: Codable, Hashable, Sendable {
    public let url: URL
    public let relativePath: String
    public let title: String?
    public let originalTitle: String?
    public let year: Int?
    public let plot: String?
    public let rating: Double?
    public let imdbID: String?
    public let tmdbID: String?
    public let genres: [String]
    public let season: Int?
    public let episode: Int?
    public let tagline: String?
    public let studio: String?
    public let premiered: String?
    public let directors: [String]
    public let actors: [String]

    public init(
        url: URL,
        relativePath: String,
        title: String? = nil,
        originalTitle: String? = nil,
        year: Int? = nil,
        plot: String? = nil,
        rating: Double? = nil,
        imdbID: String? = nil,
        tmdbID: String? = nil,
        genres: [String] = [],
        season: Int? = nil,
        episode: Int? = nil,
        tagline: String? = nil,
        studio: String? = nil,
        premiered: String? = nil,
        directors: [String] = [],
        actors: [String] = []
    ) {
        self.url = url
        self.relativePath = relativePath
        self.title = title
        self.originalTitle = originalTitle
        self.year = year
        self.plot = plot
        self.rating = rating
        self.imdbID = imdbID
        self.tmdbID = tmdbID
        self.genres = genres
        self.season = season
        self.episode = episode
        self.tagline = tagline
        self.studio = studio
        self.premiered = premiered
        self.directors = directors
        self.actors = actors
    }
}

/// Combined sidecar discovery result (subtitles + `.nfo` metadata) for a media file (P04).
public struct LocalMediaSidecarBundle: Hashable, Sendable {
    public let mediaRelativePath: String
    public let subtitles: [LocalSubtitleSidecar]
    public let nfo: LocalNFOMetadata?

    public init(
        mediaRelativePath: String,
        subtitles: [LocalSubtitleSidecar],
        nfo: LocalNFOMetadata?
    ) {
        self.mediaRelativePath = mediaRelativePath
        self.subtitles = subtitles
        self.nfo = nfo
    }
}

/// O(1) hash-indexed sidecar & `.nfo` lookup map built in a single O(N) directory scan
/// (eliminates O(N^2) per-file directory enumerations when browsing large local folders).
public struct LocalDirectorySidecarIndex: Sendable {
    fileprivate struct IndexedSubtitle: Sendable {
        let url: URL
        let relativePath: String
        let fileName: String
        let stemNFC: String
        let stemLowerNFC: String
        let format: String
        let byteSize: Int64?
    }

    public let directoryURL: URL
    public let rootURL: URL
    public let indexedAt: Date
    private let subtitlesByExactStem: [String: [IndexedSubtitle]]
    private let subtitlesByPrefixToken: [String: [IndexedSubtitle]]
    private let nfoByStem: [String: URL]
    private let fallbackNFOURL: URL?

    /// Builds a stem-keyed hash index for `directory` in a single pass with strict symlink containment (B028).
    public static func build(for directory: URL, rootURL: URL? = nil) -> LocalDirectorySidecarIndex {
        let baseRoot = (rootURL ?? directory).standardizedFileURL
        let resolvedRoot = baseRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let fm = FileManager.default

        var scannedDirs = Set<String>()
        var candidateURLs: [URL] = []

        func collectDirectory(_ dir: URL) {
            let resolvedDir = dir.resolvingSymlinksInPath().standardizedFileURL.path
            guard LocalMediaSidecarDiscovery.isContained(path: resolvedDir, within: resolvedRoot) else { return }
            guard scannedDirs.insert(resolvedDir).inserted else { return }
            if let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) {
                candidateURLs.append(contentsOf: items)
            }
        }

        collectDirectory(directory)
        for subDirName in ["Subs", "Subtitles", "subs", "subtitles"] {
            collectDirectory(directory.appendingPathComponent(subDirName, isDirectory: true))
        }

        var seenFiles = Set<String>()
        var byExact: [String: [IndexedSubtitle]] = [:]
        var byPrefix: [String: [IndexedSubtitle]] = [:]
        var nfos: [String: URL] = [:]
        var fallbackNFO: URL?

        for url in candidateURLs {
            // B028: Verify resolved symlink target stays within rootURL and deduplicate canonical paths.
            let resolvedPath = url.resolvingSymlinksInPath().standardizedFileURL.path
            guard LocalMediaSidecarDiscovery.isContained(path: resolvedPath, within: resolvedRoot) else {
                continue
            }
            guard seenFiles.insert(resolvedPath).inserted else { continue }

            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if let isRegular = values?.isRegularFile, !isRegular { continue }

            let ext = url.pathExtension.lowercased()
            let fileName = url.lastPathComponent
            let stemNFC = url.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
            let stemLower = stemNFC.lowercased()

            if LocalMediaSidecarDiscovery.supportedSubtitleExtensions.contains(ext) {
                let rel = LocalMediaSidecarDiscovery.relativePath(of: url, from: baseRoot)
                let entry = IndexedSubtitle(
                    url: url,
                    relativePath: rel,
                    fileName: fileName,
                    stemNFC: stemNFC,
                    stemLowerNFC: stemLower,
                    format: ext,
                    byteSize: values?.fileSize.map(Int64.init)
                )
                byExact[stemLower, default: []].append(entry)
                // Also index by every prefix before `.`, `_`, `-`, ` ` so prefixed subtitle stems resolve in O(1)!
                for prefix in LocalMediaSidecarDiscovery.delimiterPrefixes(of: stemLower) {
                    byPrefix[prefix, default: []].append(entry)
                }
            } else if ext == "nfo" {
                let lowerName = fileName.lowercased()
                if lowerName == "movie.nfo" || lowerName == "tvshow.nfo" {
                    if fallbackNFO == nil {
                        fallbackNFO = url
                    }
                } else {
                    nfos[stemLower] = url
                }
            }
        }

        return LocalDirectorySidecarIndex(
            directoryURL: directory,
            rootURL: baseRoot,
            indexedAt: Date(),
            subtitlesByExactStem: byExact,
            subtitlesByPrefixToken: byPrefix,
            nfoByStem: nfos,
            fallbackNFOURL: fallbackNFO
        )
    }

    /// O(1) hash lookup for subtitles and `.nfo` belonging to `mediaURL`.
    public func lookup(for mediaURL: URL, parseNFOContent: Bool = true) -> LocalMediaSidecarBundle {
        let mediaStemNFC = mediaURL.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
        let mediaStemLower = mediaStemNFC.lowercased()

        var matchedPaths = Set<String>()
        var subtitles: [LocalSubtitleSidecar] = []

        if let exactList = subtitlesByExactStem[mediaStemLower] {
            for item in exactList where matchedPaths.insert(item.relativePath).inserted {
                subtitles.append(LocalSubtitleSidecar(
                    url: item.url,
                    relativePath: item.relativePath,
                    fileName: item.fileName,
                    format: item.format,
                    languageCode: nil,
                    isForced: false,
                    isSDH: false,
                    byteSize: item.byteSize
                ))
            }
        }

        if let prefixedList = subtitlesByPrefixToken[mediaStemLower] {
            for item in prefixedList where matchedPaths.insert(item.relativePath).inserted {
                // B029: Anchored case-insensitive range avoids Unicode length-mismatch slicing bugs.
                let suffix: String
                if let range = item.stemNFC.range(of: mediaStemNFC, options: [.caseInsensitive, .anchored]) {
                    suffix = String(item.stemNFC[range.upperBound...])
                } else {
                    suffix = ""
                }
                let tags = LocalMediaSidecarDiscovery.parseSubtitleTags(suffix)
                subtitles.append(LocalSubtitleSidecar(
                    url: item.url,
                    relativePath: item.relativePath,
                    fileName: item.fileName,
                    format: item.format,
                    languageCode: tags.language,
                    isForced: tags.isForced,
                    isSDH: tags.isSDH,
                    byteSize: item.byteSize
                ))
            }
        }

        subtitles.sort { lhs, rhs in
            if lhs.isForced != rhs.isForced { return !lhs.isForced }
            return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
        }

        var parsedNFO: LocalNFOMetadata?
        if let nfoURL = nfoByStem[mediaStemLower] ?? fallbackNFOURL {
            let rel = LocalMediaSidecarDiscovery.relativePath(of: nfoURL, from: rootURL)
            if parseNFOContent,
               let data = try? Data(contentsOf: nfoURL, options: .mappedIfSafe),
               data.count <= 2 * 1024 * 1024,
               let xml = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
                parsedNFO = LocalMediaSidecarDiscovery.parseNFO(xml: xml, url: nfoURL, relativePath: rel)
            } else {
                parsedNFO = LocalNFOMetadata(url: nfoURL, relativePath: rel)
            }
        }

        return LocalMediaSidecarBundle(
            mediaRelativePath: LocalMediaSidecarDiscovery.relativePath(of: mediaURL, from: rootURL),
            subtitles: subtitles,
            nfo: parsedNFO
        )
    }
}

/// Auto-discovers sidecar subtitles (`.srt`, `.ass`, `.ssa`, `.vtt`, `.sub`, `.sup`) and `.nfo` metadata files (P04).
public enum LocalMediaSidecarDiscovery {
    public static let supportedSubtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "sup"]

    private static let knownLanguages: [String: String] = {
        var map: [String: String] = [:]
        let pairsA: [(String, String)] = [
            ("zh", "zh"), ("chi", "zh"), ("zho", "zh"), ("chs", "zh-Hans"), ("sc", "zh-Hans"), ("gb", "zh-Hans"),
            ("cht", "zh-Hant"), ("tc", "zh-Hant"), ("big5", "zh-Hant"), ("zh-cn", "zh-Hans"), ("zh-tw", "zh-Hant")
        ]
        let pairsB: [(String, String)] = [
            ("zh-hans", "zh-Hans"), ("zh-hant", "zh-Hant"), ("en", "en"), ("eng", "en"),
            ("ja", "ja"), ("jpn", "ja"), ("jp", "ja"), ("ko", "ko"), ("kor", "ko"), ("kr", "ko")
        ]
        let pairsC: [(String, String)] = [
            ("fr", "fr"), ("fre", "fr"), ("fra", "fr"), ("de", "de"), ("ger", "de"), ("deu", "de"),
            ("es", "es"), ("spa", "es"), ("ru", "ru"), ("rus", "ru"), ("pt", "pt"), ("it", "it")
        ]
        for (k, v) in pairsA { map[k] = v }
        for (k, v) in pairsB { map[k] = v }
        for (k, v) in pairsC { map[k] = v }
        return map
    }()

    public static func discover(
        for mediaURL: URL,
        rootURL: URL? = nil,
        parseNFOContent: Bool = true
    ) -> LocalMediaSidecarBundle {
        let directory = mediaURL.deletingLastPathComponent()
        let index = LocalDirectorySidecarIndex.build(for: directory, rootURL: rootURL ?? directory)
        return index.lookup(for: mediaURL, parseNFOContent: parseNFOContent)
    }

    /// Parses Kodi/Emby/Jellyfin `.nfo` XML supporting attributes, CDATA, `<uniqueid>`, and proper entity unescaping (P025/B029).
    public static func parseNFO(xml: String, url: URL, relativePath: String) -> LocalNFOMetadata {
        func stripCDATA(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("<![CDATA[") && s.hasSuffix("]]>") {
                s = String(s.dropFirst(9).dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return s
        }

        func extractFirst(_ tag: String) -> String? {
            let lowerTag = tag.lowercased()
            let openPrefix = "<\(lowerTag)"
            let closeToken = "</\(lowerTag)>"
            var searchStart = xml.startIndex
            while let openRange = xml.range(of: openPrefix, options: .caseInsensitive, range: searchStart..<xml.endIndex) {
                let afterTag = openRange.upperBound
                guard afterTag < xml.endIndex else { break }
                let boundary = xml[afterTag]
                if boundary != ">" && !boundary.isWhitespace && boundary != "/" {
                    searchStart = afterTag
                    continue
                }
                guard let tagEnd = xml.range(of: ">", range: afterTag..<xml.endIndex) else { break }
                // Skip self-closing tags like `<plot/>`
                let beforeClose = xml.index(before: tagEnd.lowerBound)
                if beforeClose >= afterTag && xml[beforeClose] == "/" {
                    searchStart = tagEnd.upperBound
                    continue
                }
                guard let closeRange = xml.range(of: closeToken, options: .caseInsensitive, range: tagEnd.upperBound..<xml.endIndex) else {
                    break
                }
                let raw = stripCDATA(String(xml[tagEnd.upperBound..<closeRange.lowerBound]))
                if !raw.isEmpty {
                    return decodeXMLEntities(raw)
                }
                searchStart = closeRange.upperBound
            }
            return nil
        }

        func extractAll(_ tag: String) -> [String] {
            let lowerTag = tag.lowercased()
            let openPrefix = "<\(lowerTag)"
            let closeToken = "</\(lowerTag)>"
            var results: [String] = []
            var cursor = xml.startIndex
            while let openRange = xml.range(of: openPrefix, options: .caseInsensitive, range: cursor..<xml.endIndex) {
                let afterTag = openRange.upperBound
                guard afterTag < xml.endIndex else { break }
                let boundary = xml[afterTag]
                if boundary != ">" && !boundary.isWhitespace && boundary != "/" {
                    cursor = afterTag
                    continue
                }
                guard let tagEnd = xml.range(of: ">", range: afterTag..<xml.endIndex) else { break }
                let beforeClose = xml.index(before: tagEnd.lowerBound)
                if beforeClose >= afterTag && xml[beforeClose] == "/" {
                    cursor = tagEnd.upperBound
                    continue
                }
                guard let closeRange = xml.range(of: closeToken, options: .caseInsensitive, range: tagEnd.upperBound..<xml.endIndex) else {
                    break
                }
                let raw = stripCDATA(String(xml[tagEnd.upperBound..<closeRange.lowerBound]))
                if !raw.isEmpty {
                    results.append(decodeXMLEntities(raw))
                }
                cursor = closeRange.upperBound
            }
            return results
        }

        func extractUniqueID(type targetType: String) -> String? {
            let openPrefix = "<uniqueid"
            let closeToken = "</uniqueid>"
            var cursor = xml.startIndex
            while let openRange = xml.range(of: openPrefix, options: .caseInsensitive, range: cursor..<xml.endIndex) {
                guard let tagEnd = xml.range(of: ">", range: openRange.upperBound..<xml.endIndex) else { break }
                let attrs = String(xml[openRange.upperBound..<tagEnd.lowerBound]).lowercased()
                guard let closeRange = xml.range(of: closeToken, options: .caseInsensitive, range: tagEnd.upperBound..<xml.endIndex) else {
                    break
                }
                if attrs.contains("type=\"\(targetType)\"") || attrs.contains("type='\(targetType)'") {
                    let raw = stripCDATA(String(xml[tagEnd.upperBound..<closeRange.lowerBound]))
                    if !raw.isEmpty { return decodeXMLEntities(raw) }
                }
                cursor = closeRange.upperBound
            }
            return nil
        }

        func extractActorNames() -> [String] {
            var names: [String] = []
            var cursor = xml.startIndex
            while let open = xml.range(of: "<actor>", options: .caseInsensitive, range: cursor..<xml.endIndex),
                  let close = xml.range(of: "</actor>", options: .caseInsensitive, range: open.upperBound..<xml.endIndex) {
                let block = String(xml[open.upperBound..<close.lowerBound])
                if let nStart = block.range(of: "<name>", options: .caseInsensitive),
                   let nEnd = block.range(of: "</name>", options: .caseInsensitive, range: nStart.upperBound..<block.endIndex) {
                    let val = stripCDATA(String(block[nStart.upperBound..<nEnd.lowerBound]))
                    if !val.isEmpty { names.append(decodeXMLEntities(val)) }
                }
                cursor = close.upperBound
            }
            return names
        }

        let year = extractFirst("year").flatMap(Int.init)
        let rating = (extractFirst("rating") ?? extractFirst("value")).flatMap(Double.init)
        let imdbID = extractUniqueID(type: "imdb") ?? extractFirst("imdbid") ?? extractFirst("id")
        let tmdbID = extractUniqueID(type: "tmdb") ?? extractFirst("tmdbid")

        return LocalNFOMetadata(
            url: url,
            relativePath: relativePath,
            title: extractFirst("title"),
            originalTitle: extractFirst("originaltitle"),
            year: year,
            plot: extractFirst("plot") ?? extractFirst("outline"),
            rating: rating,
            imdbID: imdbID,
            tmdbID: tmdbID,
            genres: extractAll("genre"),
            season: extractFirst("season").flatMap(Int.init),
            episode: extractFirst("episode").flatMap(Int.init),
            tagline: extractFirst("tagline"),
            studio: extractFirst("studio"),
            premiered: extractFirst("premiered") ?? extractFirst("aired"),
            directors: extractAll("director"),
            actors: extractActorNames()
        )
    }

    fileprivate static func parseSubtitleTags(_ suffix: String) -> (language: String?, isForced: Bool, isSDH: Bool) {
        let lower = suffix.lowercased()
        let tokens = lower
            .split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "-" || $0 == " " })
            .map(String.init)
        var language: String?
        var isForced = false
        var isSDH = false

        // Check compound language tags like zh-cn / zh-tw / zh-hans / zh-hant first.
        if lower.contains("zh-hans") || lower.contains("zh-cn") || lower.contains("zh_cn") {
            language = "zh-Hans"
        } else if lower.contains("zh-hant") || lower.contains("zh-tw") || lower.contains("zh_tw") || lower.contains("zh-hk") {
            language = "zh-Hant"
        }

        for token in tokens {
            if token == "forced" || token == "force" {
                isForced = true
            } else if token == "sdh" || token == "hi" || token == "cc" {
                isSDH = true
            } else if language == nil, let mapped = knownLanguages[token] {
                language = mapped
            }
        }
        return (language, isForced, isSDH)
    }

    fileprivate static func delimiterPrefixes(of stemLower: String) -> [String] {
        var prefixes: [String] = []
        var idx = stemLower.startIndex
        while idx < stemLower.endIndex {
            let ch = stemLower[idx]
            if (ch == "." || ch == "_" || ch == "-" || ch == " ") && idx > stemLower.startIndex {
                prefixes.append(String(stemLower[..<idx]))
            }
            idx = stemLower.index(after: idx)
        }
        return prefixes
    }

    // B029: Decode `&amp;` LAST to avoid double-unescaping `&amp;lt;` -> `<`.
    public static func decodeXMLEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#34;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    fileprivate static func isContained(path: String, within rootPath: String) -> Bool {
        if path == rootPath { return true }
        let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
        return path.hasPrefix(prefix)
    }

    fileprivate static func relativePath(of url: URL, from rootURL: URL) -> String {
        let stdPath = url.standardizedFileURL.path
        let rootPath = rootURL.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
        if stdPath.hasPrefix(prefix) {
            return String(stdPath.dropFirst(prefix.count))
        }
        return url.lastPathComponent
    }
}

// MARK: - Local Media Source Store

/// Manages local imported folders and the built-in app Documents/Media inbox directory,
/// with automatic stale security-scoped bookmark healing (P04/P023).
public actor LocalMediaSourceStore {
    public static let shared = LocalMediaSourceStore()

    private let defaultsBox: LocalSendableUserDefaults
    private let key = "plozz.local.sources.v1"

    public init(defaults: UserDefaults = .standard) {
        self.defaultsBox = LocalSendableUserDefaults(defaults)
    }

    public static var defaultInboxDirectory: URL {
        #if os(tvOS)
        let baseDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #else
        let baseDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #endif
        let inbox = baseDir.appendingPathComponent("LocalMedia", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        return inbox
    }

    public func sources() -> [LocalMediaSource] {
        guard let data = defaultsBox.defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([LocalMediaSource].self, from: data) else {
            return [
                LocalMediaSource(
                    id: "local-inbox",
                    displayName: "本机文件",
                    bookmarkData: nil,
                    fallbackPath: Self.defaultInboxDirectory.path
                )
            ]
        }
        return decoded
    }

    public func source(id: String) -> LocalMediaSource? {
        sources().first { $0.id == id }
    }

    /// Resolves a stored folder source's URL and persists regenerated bookmark data if stale (P04/P023).
    public func resolveAndHealURL(for sourceID: String) -> URL? {
        var all = sources()
        guard let idx = all.firstIndex(where: { $0.id == sourceID }) else { return nil }
        let resolution = all[idx].resolveBookmark()
        if resolution.healed, let refreshed = resolution.refreshedBookmarkData {
            all[idx].bookmarkData = refreshed
            all[idx].fallbackPath = resolution.url.path
            if let encoded = try? JSONEncoder().encode(all) {
                defaultsBox.defaults.set(encoded, forKey: key)
            }
        }
        return resolution.url
    }

    public func addFolder(url: URL, displayName: String? = nil) throws -> LocalMediaSource {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        let standardizedPath = url.standardizedFileURL.path
        let bookmark = try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        var all = sources()
        if let existingIndex = all.firstIndex(where: {
            URL(fileURLWithPath: $0.fallbackPath).standardizedFileURL.path == standardizedPath
        }) {
            var updated = all[existingIndex]
            if let displayName, !displayName.isEmpty {
                updated.displayName = displayName
            }
            if let bookmark {
                updated.bookmarkData = bookmark
            }
            updated.fallbackPath = standardizedPath
            all[existingIndex] = updated
            let data = try JSONEncoder().encode(all)
            defaultsBox.defaults.set(data, forKey: key)
            return updated
        }

        let source = LocalMediaSource(
            displayName: displayName ?? url.lastPathComponent,
            bookmarkData: bookmark,
            fallbackPath: standardizedPath
        )
        all.append(source)
        let data = try JSONEncoder().encode(all)
        defaultsBox.defaults.set(data, forKey: key)
        return source
    }

    /// Atomically imports an external file using a temp staging copy and clean rollback on failure (P023).
    public func importFile(from externalURL: URL, into directory: URL? = nil) throws -> URL {
        let accessed = externalURL.startAccessingSecurityScopedResource()
        defer { if accessed { externalURL.stopAccessingSecurityScopedResource() } }

        let targetDir = directory ?? Self.defaultInboxDirectory
        let targetAccessed = directory?.startAccessingSecurityScopedResource() ?? false
        defer { if targetAccessed { directory?.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let rawName = externalURL.lastPathComponent
        let stagingURL = targetDir.appendingPathComponent(".import-\(UUID().uuidString).tmp")
        do {
            try fm.copyItem(at: externalURL, to: stagingURL)
            var destination = targetDir.appendingPathComponent(rawName)
            var counter = 1
            while fm.fileExists(atPath: destination.path) {
                let stem = externalURL.deletingPathExtension().lastPathComponent
                let ext = externalURL.pathExtension
                let candidate = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
                destination = targetDir.appendingPathComponent(candidate)
                counter += 1
            }
            try fm.moveItem(at: stagingURL, to: destination)
            return destination
        } catch {
            try? fm.removeItem(at: stagingURL)
            throw error
        }
    }

    public func removeSource(id: String) {
        guard id != "local-inbox" else { return }
        var all = sources()
        all.removeAll { $0.id == id }
        if let data = try? JSONEncoder().encode(all) {
            defaultsBox.defaults.set(data, forKey: key)
        }
    }
}

// MARK: - Local File Byte Source (B030 / P026)

/// Random-access `MediaTransportByteSource` backed by POSIX `pread` on a dedicated I/O queue.
/// Never blocks the Swift cooperative thread pool and asynchronously drains all active readers on `shutdown()`.
public final class LocalFileByteSource: MediaTransportByteSource, @unchecked Sendable {
    public let byteSize: Int64
    public var preferredReadSize: Int { 4 * 1024 * 1024 }
    public var supportsPersistentByteReuse: Bool { true }

    private static let ioQueue = DispatchQueue(
        label: "com.thatcube.plozz.local-file-io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let fileURL: URL
    private let securityScopedURL: URL
    private let lock = NSLock()
    private var handleBox: SendableFileHandleBox?
    private var accessedSecurityScope: Bool
    private var activeReads: Int = 0
    private var isClosed: Bool = false
    private var shutdownWaiters: [CheckedContinuation<Void, Never>] = []

    public init(fileURL: URL, securityScopedRootURL: URL? = nil) throws {
        self.fileURL = fileURL
        let scopeTarget = securityScopedRootURL ?? fileURL
        self.securityScopedURL = scopeTarget
        let accessed = scopeTarget.startAccessingSecurityScopedResource()
        self.accessedSecurityScope = accessed
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            self.byteSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let fh = try FileHandle(forReadingFrom: fileURL)
            self.handleBox = SendableFileHandleBox(fh)
        } catch {
            if accessed {
                scopeTarget.stopAccessingSecurityScopedResource()
            }
            throw MediaTransportError.transport(code: (error as NSError).code)
        }
    }

    deinit {
        let (boxToClose, shouldStopScope, waiters) = beginCloseLocked()
        releaseResourcesOutsideLock(handleBox: boxToClose, stopScope: shouldStopScope, waiters: waiters)
    }

    public func read(at offset: Int64, length: Int) async throws -> Data {
        try Task.checkCancellation()
        guard offset >= 0 else {
            throw MediaTransportError.invalidInput(reason: "negative local read offset")
        }
        guard length > 0 else { return Data() }
        if offset >= byteSize { return Data() }

        let clampedLength = Int(min(Int64(length), byteSize - offset))
        guard clampedLength > 0 else { return Data() }

        let box: SendableFileHandleBox = try lock.withLock {
            guard !isClosed, let handleBox else {
                throw MediaTransportError.cancelled
            }
            activeReads += 1
            return handleBox
        }

        return try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async {
                defer {
                    self.finishRead()
                }
                #if canImport(Darwin)
                let fd = box.fileDescriptor
                var data = Data(count: clampedLength)
                var totalRead = 0
                var readError: Int32 = 0
                data.withUnsafeMutableBytes { rawBuffer in
                    guard let base = rawBuffer.baseAddress else { return }
                    while totalRead < clampedLength {
                        let n = Darwin.pread(
                            fd,
                            base.advanced(by: totalRead),
                            clampedLength - totalRead,
                            off_t(offset + Int64(totalRead))
                        )
                        if n > 0 {
                            totalRead += n
                        } else if n == 0 {
                            break
                        } else {
                            let err = errno
                            if err == EINTR { continue }
                            readError = err
                            break
                        }
                    }
                }
                if readError != 0 {
                    continuation.resume(throwing: MediaTransportError.transport(code: Int(readError)))
                } else {
                    if totalRead < clampedLength {
                        data.count = totalRead
                    }
                    continuation.resume(returning: data)
                }
                #else
                do {
                    try box.handle.seek(toOffset: UInt64(offset))
                    let data = try box.handle.read(upToCount: clampedLength) ?? Data()
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: MediaTransportError.transport(code: (error as NSError).code))
                }
                #endif
            }
        }
    }

    /// Asynchronously drains all in-flight `pread` operations before closing the file descriptor (B030).
    public func shutdown() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var boxToClose: SendableFileHandleBox?
            var shouldStopScope = false
            var immediateWaiters: [CheckedContinuation<Void, Never>] = []

            lock.withLock {
                isClosed = true
                if activeReads == 0 {
                    boxToClose = handleBox
                    handleBox = nil
                    shouldStopScope = accessedSecurityScope
                    accessedSecurityScope = false
                    immediateWaiters = shutdownWaiters
                    shutdownWaiters.removeAll()
                    immediateWaiters.append(continuation)
                } else {
                    shutdownWaiters.append(continuation)
                }
            }
            releaseResourcesOutsideLock(handleBox: boxToClose, stopScope: shouldStopScope, waiters: immediateWaiters)
        }
    }

    private func finishRead() {
        var boxToClose: SendableFileHandleBox?
        var shouldStopScope = false
        var waitersToResume: [CheckedContinuation<Void, Never>] = []

        lock.withLock {
            activeReads = max(0, activeReads - 1)
            if isClosed && activeReads == 0 {
                boxToClose = handleBox
                handleBox = nil
                shouldStopScope = accessedSecurityScope
                accessedSecurityScope = false
                waitersToResume = shutdownWaiters
                shutdownWaiters.removeAll()
            }
        }
        releaseResourcesOutsideLock(handleBox: boxToClose, stopScope: shouldStopScope, waiters: waitersToResume)
    }

    private func beginCloseLocked() -> (SendableFileHandleBox?, Bool, [CheckedContinuation<Void, Never>]) {
        lock.withLock {
            isClosed = true
            guard activeReads == 0 else { return (nil, false, []) }
            let box = handleBox
            handleBox = nil
            let stopScope = accessedSecurityScope
            accessedSecurityScope = false
            let waiters = shutdownWaiters
            shutdownWaiters.removeAll()
            return (box, stopScope, waiters)
        }
    }

    private func releaseResourcesOutsideLock(
        handleBox: SendableFileHandleBox?,
        stopScope: Bool,
        waiters: [CheckedContinuation<Void, Never>]
    ) {
        if let handleBox {
            try? handleBox.handle.close()
        }
        if stopScope {
            securityScopedURL.stopAccessingSecurityScopedResource()
        }
        for waiter in waiters {
            waiter.resume()
        }
    }
}

// MARK: - Directory Tree Snapshot Index (100x perf)

/// Lightweight file metadata node inside a `LocalDirectoryTreeSnapshot`.
public struct LocalFileSnapshotNode: Codable, Hashable, Sendable {
    public let relativePath: String
    public let isDirectory: Bool
    public let byteSize: Int64
    public let modifiedAt: Date?

    public init(relativePath: String, isDirectory: Bool, byteSize: Int64, modifiedAt: Date?) {
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.byteSize = byteSize
        self.modifiedAt = modifiedAt
    }
}

/// Immutable snapshot of a local directory tree with per-directory mtimes for O(1) incremental diffing.
public struct LocalDirectoryTreeSnapshot: Hashable, Sendable {
    public let rootPath: String
    public let capturedAt: Date
    public let directoryMtimes: [String: Date]
    public let filesByPath: [String: LocalFileSnapshotNode]

    public init(
        rootPath: String,
        capturedAt: Date = Date(),
        directoryMtimes: [String: Date],
        filesByPath: [String: LocalFileSnapshotNode]
    ) {
        self.rootPath = rootPath
        self.capturedAt = capturedAt
        self.directoryMtimes = directoryMtimes
        self.filesByPath = filesByPath
    }
}

// MARK: - Local Folder Media FileSystem (B027 / P024 / P026 / 100x perf)

/// `MediaTransportFileSystem` for local device directories featuring:
/// - Strict path-traversal & dangling-symlink protection (prevents `..` and symlink escapes outside `rootURL`).
/// - Bounded LRU directory cache with freshness validation for in-place file edits (B027).
/// - Single-pass stem-indexed `LocalDirectorySidecarIndex` for O(1) subtitle & `.nfo` lookups.
/// - Directory-tree snapshot capture with O(1) directory mtime diffing.
public actor LocalFolderMediaFileSystem: MediaTransportFileSystem {
    private struct CachedDirectory {
        var mtime: Date?
        var cachedAt: Date
        var lastAccessedAt: Date
        var entries: [RemoteFileEntry]
        var entriesByPath: [String: RemoteFileEntry]
        var sidecarIndex: LocalDirectorySidecarIndex?
    }

    private let rootURL: URL
    private let standardizedRootPath: String
    private let resolvedRootPath: String
    private let includeHiddenFiles: Bool
    private let maxCachedDirectories: Int
    private let inPlaceFreshnessTTL: TimeInterval
    private var directoryCache: [String: CachedDirectory] = [:]

    public init(
        rootURL: URL,
        includeHiddenFiles: Bool = false,
        maxCachedDirectories: Int = 256,
        inPlaceFreshnessTTL: TimeInterval = 1.0
    ) {
        self.rootURL = rootURL
        self.standardizedRootPath = rootURL.standardizedFileURL.path
        self.resolvedRootPath = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        self.includeHiddenFiles = includeHiddenFiles
        self.maxCachedDirectories = max(16, maxCachedDirectories)
        self.inPlaceFreshnessTTL = max(0, inPlaceFreshnessTTL)
    }

    /// Invalidates cached metadata for a specific relative directory, or all directories if `nil`.
    public func invalidateCache(relativePath: String? = nil) {
        if let relativePath {
            let clean = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            directoryCache.removeValue(forKey: clean)
        } else {
            directoryCache.removeAll()
        }
    }

    public func validate() async throws {
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw MediaTransportError.transport(code: 404)
        }
    }

    public func probe() async throws -> MediaTransportProbe {
        try await validate()
        let capabilities = try MediaTransportCapabilities(
            supportsList: true,
            supportsStat: true,
            supportsBoundedWholeFileRead: true,
            byteRangeBehavior: .randomAccess,
            maximumBoundedWholeFileReadBytes: 32 * 1024 * 1024,
            consistency: .changeDetecting
        )
        return MediaTransportProbe(capabilities: capabilities)
    }

    public func list(relativePath: String) async throws -> [RemoteFileEntry] {
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }

        let (cleanRel, targetURL) = try safeResolveURL(relativePath: relativePath)
        let currentMtime = (try? targetURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let now = Date()

        // B027: Fast O(1) hit if dir mtime matches within freshness TTL; if TTL elapsed, refresh file sizes/mtimes in place.
        if let currentMtime, var cached = directoryCache[cleanRel], cached.mtime == currentMtime {
            if now.timeIntervalSince(cached.cachedAt) < inPlaceFreshnessTTL {
                cached.lastAccessedAt = now
                directoryCache[cleanRel] = cached
                return cached.entries
            }
            var refreshedEntries: [RemoteFileEntry] = []
            var refreshedByPath: [String: RemoteFileEntry] = [:]
            refreshedEntries.reserveCapacity(cached.entries.count)
            refreshedByPath.reserveCapacity(cached.entries.count)
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
            var structureChanged = false

            for existing in cached.entries {
                let childURL = rootURL.appendingPathComponent(existing.relativePath)
                guard let vals = try? childURL.resourceValues(forKeys: keys) else {
                    structureChanged = true
                    break
                }
                let isDir = vals.isDirectory ?? (existing.kind == .directory)
                let size = isDir ? nil : vals.fileSize.map(Int64.init)
                if let updated = try? RemoteFileEntry(
                    relativePath: existing.relativePath,
                    kind: isDir ? .directory : .file,
                    size: size,
                    modifiedAt: vals.contentModificationDate,
                    createdAt: vals.creationDate
                ) {
                    refreshedEntries.append(updated)
                    refreshedByPath[existing.relativePath] = updated
                }
            }
            if !structureChanged {
                cached.cachedAt = now
                cached.lastAccessedAt = now
                cached.entries = refreshedEntries
                cached.entriesByPath = refreshedByPath
                directoryCache[cleanRel] = cached
                return refreshedEntries
            }
        }

        let options: FileManager.DirectoryEnumerationOptions = includeHiddenFiles ? [] : [.skipsHiddenFiles]
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(
                at: targetURL,
                includingPropertiesForKeys: keys,
                options: options
            )
        } catch {
            throw Self.mapFileError(error)
        }

        var entries: [RemoteFileEntry] = []
        var byPath: [String: RemoteFileEntry] = [:]
        entries.reserveCapacity(urls.count)
        byPath.reserveCapacity(urls.count)

        let keySet = Set(keys)
        for itemURL in urls {
            // Skip any symlink escaping rootURL.
            let resolvedItem = itemURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard isContained(resolvedPath: resolvedItem, within: resolvedRootPath) else { continue }

            let values = try? itemURL.resourceValues(forKeys: keySet)
            let isDir = values?.isDirectory ?? false
            let rel = cleanRel.isEmpty ? itemURL.lastPathComponent : "\(cleanRel)/\(itemURL.lastPathComponent)"
            let size = isDir ? nil : values?.fileSize.map(Int64.init)
            if let entry = try? RemoteFileEntry(
                relativePath: rel,
                kind: isDir ? .directory : .file,
                size: size,
                modifiedAt: values?.contentModificationDate,
                createdAt: values?.creationDate
            ) {
                entries.append(entry)
                byPath[rel] = entry
            }
        }

        evictOldestDirectoryIfNeeded(for: cleanRel)
        directoryCache[cleanRel] = CachedDirectory(
            mtime: currentMtime,
            cachedAt: now,
            lastAccessedAt: now,
            entries: entries,
            entriesByPath: byPath,
            sidecarIndex: nil
        )
        return entries
    }

    /// Always validates individual file metadata so in-place edits are immediately reflected (B027).
    public func stat(relativePath: String) async throws -> RemoteFileEntry {
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }

        let (cleanRel, targetURL) = try safeResolveURL(relativePath: relativePath)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        let values: URLResourceValues
        do {
            values = try targetURL.resourceValues(forKeys: keys)
        } catch {
            throw Self.mapFileError(error)
        }
        let isDir = values.isDirectory ?? false
        let freshEntry = try RemoteFileEntry(
            relativePath: cleanRel.isEmpty ? "root" : cleanRel,
            kind: isDir ? .directory : .file,
            size: isDir ? nil : values.fileSize.map(Int64.init),
            modifiedAt: values.contentModificationDate,
            createdAt: values.creationDate
        )

        // Keep cached parent directory entry synchronized with the fresh stat.
        if !cleanRel.isEmpty {
            let parentRel = Self.parentPath(of: cleanRel)
            if var cached = directoryCache[parentRel] {
                cached.entriesByPath[cleanRel] = freshEntry
                if let idx = cached.entries.firstIndex(where: { $0.relativePath == cleanRel }) {
                    cached.entries[idx] = freshEntry
                }
                directoryCache[parentRel] = cached
            }
        }
        return freshEntry
    }

    public func readSmallFile(relativePath: String, maximumBytes: Int) async throws -> Data {
        guard maximumBytes > 0 else { return Data() }
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
        let (_, targetURL) = try safeResolveURL(relativePath: relativePath)
        do {
            let handle = try FileHandle(forReadingFrom: targetURL)
            defer { try? handle.close() }
            return try handle.read(upToCount: maximumBytes) ?? Data()
        } catch {
            throw Self.mapFileError(error)
        }
    }

    public func openSource(for locator: NetworkFileLocator) async throws -> MediaTransportSourceLease {
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
        let (_, targetURL) = try safeResolveURL(relativePath: locator.relativePath)
        let source = try LocalFileByteSource(fileURL: targetURL, securityScopedRootURL: rootURL)
        return MediaTransportSourceLease(source: source)
    }

    /// Auto-discovers sidecar subtitles (`.srt`/`.ass`/`.vtt`) and `.nfo` metadata for a relative media path
    /// using the cached O(1) stem-keyed `LocalDirectorySidecarIndex` (P04 / 100x perf).
    public func discoverSidecars(for relativePath: String) async throws -> LocalMediaSidecarBundle {
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
        let (cleanRel, targetURL) = try safeResolveURL(relativePath: relativePath)
        let parentRel = Self.parentPath(of: cleanRel)
        let index = sidecarIndexForDirectory(parentRelativePath: parentRel, directoryURL: targetURL.deletingLastPathComponent())
        return index.lookup(for: targetURL, parseNFOContent: true)
    }

    /// Batch-discovers sidecars for many media files in O(N) total time by sharing directory stem hash tables (100x perf).
    public func discoverSidecarsBatch(for relativePaths: [String], parseNFOContent: Bool = true) async -> [String: LocalMediaSidecarBundle] {
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }

        var results: [String: LocalMediaSidecarBundle] = [:]
        results.reserveCapacity(relativePaths.count)
        for rel in relativePaths {
            guard let (cleanRel, targetURL) = try? safeResolveURL(relativePath: rel) else { continue }
            let parentRel = Self.parentPath(of: cleanRel)
            let index = sidecarIndexForDirectory(parentRelativePath: parentRel, directoryURL: targetURL.deletingLastPathComponent())
            results[rel] = index.lookup(for: targetURL, parseNFOContent: parseNFOContent)
        }
        return results
    }

    /// Captures a full recursive directory-tree snapshot with per-directory mtimes for O(1) incremental diffing (P026).
    public func captureTreeSnapshot(previous: LocalDirectoryTreeSnapshot? = nil) async -> LocalDirectoryTreeSnapshot {
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }

        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let keySet = Set(keys)
        let options: FileManager.DirectoryEnumerationOptions = includeHiddenFiles ? [] : [.skipsHiddenFiles]

        var previousDirectChildren: [String: [LocalFileSnapshotNode]] = [:]
        if let previous {
            for node in previous.filesByPath.values {
                let parent = Self.parentPath(of: node.relativePath)
                previousDirectChildren[parent, default: []].append(node)
            }
        }

        var dirMtimes: [String: Date] = [:]
        var files: [String: LocalFileSnapshotNode] = [:]
        var visitedDirs = Set<String>()
        var queue: [(String, URL)] = [("", rootURL)]

        while !queue.isEmpty {
            let (relDir, dirURL) = queue.removeFirst()
            let resolvedDir = dirURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard isContained(resolvedPath: resolvedDir, within: resolvedRootPath),
                  visitedDirs.insert(resolvedDir).inserted else {
                continue
            }

            let mtime = (try? dirURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let mtime {
                dirMtimes[relDir] = mtime
            }

            if let previous,
               let mtime,
               previous.directoryMtimes[relDir] == mtime,
               let cachedChildren = previousDirectChildren[relDir] {
                for childNode in cachedChildren {
                    let childURL = rootURL.appendingPathComponent(childNode.relativePath)
                    if childNode.isDirectory {
                        files[childNode.relativePath] = childNode
                        queue.append((childNode.relativePath, childURL))
                    } else if let vals = try? childURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
                        files[childNode.relativePath] = LocalFileSnapshotNode(
                            relativePath: childNode.relativePath,
                            isDirectory: false,
                            byteSize: Int64(vals.fileSize ?? 0),
                            modifiedAt: vals.contentModificationDate
                        )
                    } else {
                        files[childNode.relativePath] = childNode
                    }
                }
                continue
            }

            guard let children = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: keys,
                options: options
            ) else {
                continue
            }

            for child in children {
                let resolvedChild = child.resolvingSymlinksInPath().standardizedFileURL.path
                guard isContained(resolvedPath: resolvedChild, within: resolvedRootPath) else { continue }
                let vals = try? child.resourceValues(forKeys: keySet)
                let isDir = vals?.isDirectory ?? false
                let relPath = relDir.isEmpty ? child.lastPathComponent : "\(relDir)/\(child.lastPathComponent)"
                let size = isDir ? 0 : Int64(vals?.fileSize ?? 0)
                let node = LocalFileSnapshotNode(
                    relativePath: relPath,
                    isDirectory: isDir,
                    byteSize: size,
                    modifiedAt: vals?.contentModificationDate
                )
                files[relPath] = node
                if isDir {
                    queue.append((relPath, child))
                }
            }
        }

        return LocalDirectoryTreeSnapshot(
            rootPath: resolvedRootPath,
            capturedAt: Date(),
            directoryMtimes: dirMtimes,
            filesByPath: files
        )
    }

    // MARK: - Sidecar Index & Cache Helpers

    private func sidecarIndexForDirectory(parentRelativePath: String, directoryURL: URL) -> LocalDirectorySidecarIndex {
        let currentMtime = (try? directoryURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        if var cached = directoryCache[parentRelativePath],
           let existingIndex = cached.sidecarIndex,
           cached.mtime == currentMtime {
            cached.lastAccessedAt = Date()
            directoryCache[parentRelativePath] = cached
            return existingIndex
        }
        let freshIndex = LocalDirectorySidecarIndex.build(for: directoryURL, rootURL: rootURL)
        if var cached = directoryCache[parentRelativePath] {
            cached.sidecarIndex = freshIndex
            cached.mtime = currentMtime
            cached.lastAccessedAt = Date()
            directoryCache[parentRelativePath] = cached
        } else {
            evictOldestDirectoryIfNeeded(for: parentRelativePath)
            directoryCache[parentRelativePath] = CachedDirectory(
                mtime: currentMtime,
                cachedAt: Date.distantPast,
                lastAccessedAt: Date(),
                entries: [],
                entriesByPath: [:],
                sidecarIndex: freshIndex
            )
        }
        return freshIndex
    }

    private func evictOldestDirectoryIfNeeded(for incomingKey: String) {
        guard directoryCache[incomingKey] == nil, directoryCache.count >= maxCachedDirectories else { return }
        if let oldest = directoryCache.min(by: { $0.value.lastAccessedAt < $1.value.lastAccessedAt })?.key {
            directoryCache.removeValue(forKey: oldest)
        }
    }

    // MARK: - Path traversal & symlink protection (P024 / B027)

    private func safeResolveURL(relativePath: String) throws -> (String, URL) {
        let replaced = relativePath.replacingOccurrences(of: "\\", with: "/")
        guard !replaced.contains("\0") else {
            throw MediaTransportError.invalidInput(reason: "null byte in local path")
        }
        var components: [String] = []
        for segment in replaced.split(separator: "/", omittingEmptySubsequences: true) {
            guard segment != ".", segment != ".." else {
                throw MediaTransportError.invalidInput(reason: "path traversal rejected")
            }
            components.append(String(segment))
        }
        let cleanRel = components.joined(separator: "/")
        let candidate = cleanRel.isEmpty ? rootURL : rootURL.appendingPathComponent(cleanRel)
        let standardizedCandidate = candidate.standardizedFileURL.path
        guard isContained(resolvedPath: standardizedCandidate, within: standardizedRootPath) else {
            throw MediaTransportError.invalidInput(reason: "resolved path escapes root")
        }

        // Verify symlink targets (including dangling symlinks via lstat/destinationOfSymbolicLink) cannot escape rootURL.
        let existsOrIsSymlink = FileManager.default.fileExists(atPath: candidate.path)
            || ((try? FileManager.default.attributesOfItem(atPath: candidate.path)) != nil)
        if existsOrIsSymlink {
            let resolvedTarget = candidate.resolvingSymlinksInPath().standardizedFileURL.path
            guard isContained(resolvedPath: resolvedTarget, within: resolvedRootPath) else {
                throw MediaTransportError.invalidInput(reason: "symlink target escapes root")
            }
            if let linkDest = try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path) {
                let linkTargetURL: URL
                if linkDest.hasPrefix("/") {
                    linkTargetURL = URL(fileURLWithPath: linkDest)
                } else {
                    linkTargetURL = candidate.deletingLastPathComponent().appendingPathComponent(linkDest)
                }
                let stdLinkTarget = linkTargetURL.standardizedFileURL.path
                guard isContained(resolvedPath: stdLinkTarget, within: resolvedRootPath) else {
                    throw MediaTransportError.invalidInput(reason: "dangling symlink target escapes root")
                }
            }
        }
        return (cleanRel, candidate)
    }

    private func isContained(resolvedPath: String, within rootPath: String) -> Bool {
        if resolvedPath == rootPath { return true }
        let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
        return resolvedPath.hasPrefix(prefix)
    }

    private static func parentPath(of relativePath: String) -> String {
        let parts = relativePath.split(separator: "/")
        guard parts.count > 1 else { return "" }
        return parts.dropLast().joined(separator: "/")
    }

    private static func mapFileError(_ error: Error) -> MediaTransportError {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileReadNoSuchFileError, NSFileNoSuchFileError:
                return .transport(code: 404)
            case NSFileReadNoPermissionError, NSFileWriteNoPermissionError:
                return .permissionDenied
            default:
                break
            }
        }
        return .transport(code: nsError.code)
    }
}
