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

/// Result of resolving a security-scoped bookmark, including auto-healed bookmark data when stale (P04).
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

    /// Resolves the security-scoped bookmark and generates refreshed bookmark bytes if the bookmark is stale (P04).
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

// MARK: - Sidecar Subtitle & NFO Auto-Discovery (P04)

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

/// Parsed Kodi/Emby/Jellyfin `.nfo` metadata discovered alongside a local media file.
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
        genres: [String] = []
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

/// Auto-discovers sidecar subtitles (`.srt`, `.ass`, `.ssa`, `.vtt`, `.sub`, `.sup`) and `.nfo` metadata files (P04).
public enum LocalMediaSidecarDiscovery {
    public static let supportedSubtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "sup"]

    public static func discover(
        for mediaURL: URL,
        rootURL: URL? = nil,
        parseNFOContent: Bool = true
    ) -> LocalMediaSidecarBundle {
        let directory = mediaURL.deletingLastPathComponent()
        let mediaStem = mediaURL.deletingPathExtension().lastPathComponent
        let mediaStemLower = mediaStem.lowercased()
        let baseRoot = (rootURL ?? directory).standardizedFileURL

        let fm = FileManager.default
        var candidateURLs: [URL] = []
        if let dirItems = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            candidateURLs.append(contentsOf: dirItems)
        }
        // Also scan standard subtitle subdirectories (`Subs`, `Subtitles`).
        for subDirName in ["Subs", "Subtitles", "subs", "subtitles"] {
            let subDir = directory.appendingPathComponent(subDirName, isDirectory: true)
            if let subItems = try? fm.contentsOfDirectory(
                at: subDir,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) {
                candidateURLs.append(contentsOf: subItems)
            }
        }

        var subtitles: [LocalSubtitleSidecar] = []
        var exactNFOURL: URL?
        var fallbackNFOURL: URL?

        for url in candidateURLs {
            let ext = url.pathExtension.lowercased()
            let fileName = url.lastPathComponent
            let stem = url.deletingPathExtension().lastPathComponent
            let stemLower = stem.lowercased()

            if supportedSubtitleExtensions.contains(ext) {
                let isExact = stemLower == mediaStemLower
                let isPrefixed = stemLower.hasPrefix(mediaStemLower + ".")
                    || stemLower.hasPrefix(mediaStemLower + "_")
                    || stemLower.hasPrefix(mediaStemLower + "-")
                    || stemLower.hasPrefix(mediaStemLower + " ")
                guard isExact || isPrefixed else { continue }

                let suffix = isExact ? "" : String(stem.dropFirst(mediaStem.count))
                let tags = parseSubtitleTags(suffix)
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
                let rel = relativePath(of: url, from: baseRoot)

                subtitles.append(LocalSubtitleSidecar(
                    url: url,
                    relativePath: rel,
                    fileName: fileName,
                    format: ext,
                    languageCode: tags.language,
                    isForced: tags.isForced,
                    isSDH: tags.isSDH,
                    byteSize: size
                ))
            } else if ext == "nfo" {
                if stemLower == mediaStemLower {
                    exactNFOURL = url
                } else if fallbackNFOURL == nil && (fileName.lowercased() == "movie.nfo" || fileName.lowercased() == "tvshow.nfo") {
                    fallbackNFOURL = url
                }
            }
        }

        subtitles.sort { lhs, rhs in
            if lhs.isForced != rhs.isForced { return !lhs.isForced }
            return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
        }

        var parsedNFO: LocalNFOMetadata?
        if let nfoURL = exactNFOURL ?? fallbackNFOURL {
            let rel = relativePath(of: nfoURL, from: baseRoot)
            if parseNFOContent, let data = try? Data(contentsOf: nfoURL, options: .mappedIfSafe),
               data.count <= 2 * 1024 * 1024,
               let xml = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
                parsedNFO = parseNFO(xml: xml, url: nfoURL, relativePath: rel)
            } else {
                parsedNFO = LocalNFOMetadata(url: nfoURL, relativePath: rel)
            }
        }

        return LocalMediaSidecarBundle(
            mediaRelativePath: relativePath(of: mediaURL, from: baseRoot),
            subtitles: subtitles,
            nfo: parsedNFO
        )
    }

    public static func parseNFO(xml: String, url: URL, relativePath: String) -> LocalNFOMetadata {
        func extractFirst(_ tag: String) -> String? {
            let open = "<\(tag)>"
            let close = "</\(tag)>"
            guard let startRange = xml.range(of: open, options: .caseInsensitive),
                  let endRange = xml.range(of: close, options: .caseInsensitive, range: startRange.upperBound..<xml.endIndex) else {
                return nil
            }
            let raw = String(xml[startRange.upperBound..<endRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? nil : decodeXMLEntities(raw)
        }

        func extractAll(_ tag: String) -> [String] {
            let open = "<\(tag)>"
            let close = "</\(tag)>"
            var results: [String] = []
            var cursor = xml.startIndex
            while let startRange = xml.range(of: open, options: .caseInsensitive, range: cursor..<xml.endIndex),
                  let endRange = xml.range(of: close, options: .caseInsensitive, range: startRange.upperBound..<xml.endIndex) {
                let raw = String(xml[startRange.upperBound..<endRange.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    results.append(decodeXMLEntities(raw))
                }
                cursor = endRange.upperBound
            }
            return results
        }

        let year = extractFirst("year").flatMap(Int.init)
        let rating = (extractFirst("rating") ?? extractFirst("value")).flatMap(Double.init)
        let imdbID = extractFirst("imdbid") ?? extractFirst("id")
        let tmdbID = extractFirst("tmdbid")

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
            genres: extractAll("genre")
        )
    }

    private static func parseSubtitleTags(_ suffix: String) -> (language: String?, isForced: Bool, isSDH: Bool) {
        let tokens = suffix
            .lowercased()
            .split(whereSeparator: { $0 == "." || $0 == "_" || $0 == "-" || $0 == " " })
            .map(String.init)
        var language: String?
        var isForced = false
        var isSDH = false
        let knownLanguages: [String: String] = [
            "zh": "zh", "chi": "zh", "zho": "zh", "chs": "zh-Hans", "sc": "zh-Hans", "gb": "zh-Hans",
            "cht": "zh-Hant", "tc": "zh-Hant", "big5": "zh-Hant", "zh-cn": "zh-Hans", "zh-tw": "zh-Hant",
            "en": "en", "eng": "en",
            "ja": "ja", "jpn": "ja", "jp": "ja",
            "ko": "ko", "kor": "ko", "kr": "ko",
            "fr": "fr", "fre": "fr", "fra": "fr",
            "de": "de", "ger": "de", "deu": "de",
            "es": "es", "spa": "es",
            "ru": "ru", "rus": "ru"
        ]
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

    private static func decodeXMLEntities(_ text: String) -> String {
        text.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
    }

    private static func relativePath(of url: URL, from rootURL: URL) -> String {
        let stdPath = url.standardizedFileURL.path
        let rootPath = rootURL.standardizedFileURL.path
        if stdPath.hasPrefix(rootPath + "/") {
            return String(stdPath.dropFirst(rootPath.count + 1))
        }
        return url.lastPathComponent
    }
}

// MARK: - Local Media Source Store

/// Manages local imported folders and the built-in app Documents/Media inbox directory,
/// with automatic stale security-scoped bookmark healing (P04).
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

    /// Resolves a stored folder source's URL and persists regenerated bookmark data if stale (P04).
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

    public func importFile(from externalURL: URL, into directory: URL? = nil) throws -> URL {
        let accessed = externalURL.startAccessingSecurityScopedResource()
        defer { if accessed { externalURL.stopAccessingSecurityScopedResource() } }

        let targetDir = directory ?? Self.defaultInboxDirectory
        let targetAccessed = directory?.startAccessingSecurityScopedResource() ?? false
        defer { if targetAccessed { directory?.stopAccessingSecurityScopedResource() } }

        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        var destination = targetDir.appendingPathComponent(externalURL.lastPathComponent)
        var counter = 1
        while FileManager.default.fileExists(atPath: destination.path) {
            let stem = externalURL.deletingPathExtension().lastPathComponent
            let ext = externalURL.pathExtension
            let candidate = ext.isEmpty ? "\(stem) (\(counter))" : "\(stem) (\(counter)).\(ext)"
            destination = targetDir.appendingPathComponent(candidate)
            counter += 1
        }
        try FileManager.default.copyItem(at: externalURL, to: destination)
        return destination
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

// MARK: - Local File Byte Source

/// Random-access `MediaTransportByteSource` backed by POSIX `pread` on a dedicated I/O queue
/// (never blocks the Swift cooperative thread pool and safely drains concurrent readers on shutdown).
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
    private var handle: FileHandle?
    private var accessedSecurityScope: Bool
    private var activeReads: Int = 0
    private var isClosed: Bool = false

    public init(fileURL: URL, securityScopedRootURL: URL? = nil) throws {
        self.fileURL = fileURL
        let scopeTarget = securityScopedRootURL ?? fileURL
        self.securityScopedURL = scopeTarget
        let accessed = scopeTarget.startAccessingSecurityScopedResource()
        self.accessedSecurityScope = accessed
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            self.byteSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            self.handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            if accessed {
                scopeTarget.stopAccessingSecurityScopedResource()
            }
            throw MediaTransportError.transport(code: (error as NSError).code)
        }
    }

    deinit {
        closeResourcesIfIdle()
    }

    public func read(at offset: Int64, length: Int) async throws -> Data {
        guard offset >= 0 else {
            throw MediaTransportError.invalidInput(reason: "negative local read offset")
        }
        guard length > 0 else { return Data() }
        if offset >= byteSize { return Data() }

        let clampedLength = Int(min(Int64(length), byteSize - offset))
        guard clampedLength > 0 else { return Data() }

        let fdOrHandle: FileHandle = try lock.withLock {
            guard !isClosed, let handle else {
                throw MediaTransportError.cancelled
            }
            activeReads += 1
            return handle
        }

        return try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async {
                defer {
                    self.finishRead()
                }
                #if canImport(Darwin)
                let fd = fdOrHandle.fileDescriptor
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
                    try fdOrHandle.seek(toOffset: UInt64(offset))
                    let data = try fdOrHandle.read(upToCount: clampedLength) ?? Data()
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: MediaTransportError.transport(code: (error as NSError).code))
                }
                #endif
            }
        }
    }

    public func shutdown() async {
        closeResourcesIfIdle()
    }

    private func finishRead() {
        lock.withLock {
            activeReads = max(0, activeReads - 1)
            if isClosed && activeReads == 0 {
                releaseHandlesLocked()
            }
        }
    }

    private func closeResourcesIfIdle() {
        lock.withLock {
            isClosed = true
            if activeReads == 0 {
                releaseHandlesLocked()
            }
        }
    }

    private func releaseHandlesLocked() {
        try? handle?.close()
        handle = nil
        if accessedSecurityScope {
            securityScopedURL.stopAccessingSecurityScopedResource()
            accessedSecurityScope = false
        }
    }
}

// MARK: - Local Folder Media FileSystem

/// `MediaTransportFileSystem` for local device directories featuring:
/// - Strict path-traversal protection (prevents `..` and symlink escapes outside `rootURL`).
/// - **mtime-keyed directory metadata cache** for instant incremental refreshes on unchanged directories.
/// - Sidecar subtitle & `.nfo` auto-discovery (P04).
public actor LocalFolderMediaFileSystem: MediaTransportFileSystem {
    private struct CachedDirectory {
        let mtime: Date?
        let entries: [RemoteFileEntry]
        let entriesByPath: [String: RemoteFileEntry]
    }

    private let rootURL: URL
    private let standardizedRootPath: String
    private let includeHiddenFiles: Bool
    private var directoryCache: [String: CachedDirectory] = [:]

    public init(rootURL: URL, includeHiddenFiles: Bool = false) {
        self.rootURL = rootURL
        self.standardizedRootPath = rootURL.standardizedFileURL.path
        self.includeHiddenFiles = includeHiddenFiles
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

        // Fast path: directory mtime unchanged -> instant O(1) cache hit with zero enumeration syscalls.
        if let currentMtime,
           let cached = directoryCache[cleanRel],
           cached.mtime == currentMtime {
            return cached.entries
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

        directoryCache[cleanRel] = CachedDirectory(
            mtime: currentMtime,
            entries: entries,
            entriesByPath: byPath
        )
        return entries
    }

    public func stat(relativePath: String) async throws -> RemoteFileEntry {
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }

        let (cleanRel, targetURL) = try safeResolveURL(relativePath: relativePath)

        // Fast path: check mtime-validated parent directory cache first.
        if !cleanRel.isEmpty {
            let parentRel = Self.parentPath(of: cleanRel)
            if let cached = directoryCache[parentRel],
               let cachedEntry = cached.entriesByPath[cleanRel] {
                let parentURL = parentRel.isEmpty ? rootURL : rootURL.appendingPathComponent(parentRel)
                let parentMtime = (try? parentURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let parentMtime, parentMtime == cached.mtime {
                    return cachedEntry
                }
            }
        }

        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        let values: URLResourceValues
        do {
            values = try targetURL.resourceValues(forKeys: keys)
        } catch {
            throw Self.mapFileError(error)
        }
        let isDir = values.isDirectory ?? false
        return try RemoteFileEntry(
            relativePath: cleanRel.isEmpty ? "root" : cleanRel,
            kind: isDir ? .directory : .file,
            size: isDir ? nil : values.fileSize.map(Int64.init),
            modifiedAt: values.contentModificationDate,
            createdAt: values.creationDate
        )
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
        let (_, targetURL) = try safeResolveURL(relativePath: locator.relativePath)
        let source = try LocalFileByteSource(fileURL: targetURL, securityScopedRootURL: rootURL)
        return MediaTransportSourceLease(source: source)
    }

    /// Auto-discovers sidecar subtitles (`.srt`/`.ass`/`.vtt`) and `.nfo` metadata for a relative media path (P04).
    public func discoverSidecars(for relativePath: String) async throws -> LocalMediaSidecarBundle {
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }
        let (_, targetURL) = try safeResolveURL(relativePath: relativePath)
        return LocalMediaSidecarDiscovery.discover(for: targetURL, rootURL: rootURL)
    }

    // MARK: - Path traversal protection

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
        guard standardizedCandidate == standardizedRootPath ||
              standardizedCandidate.hasPrefix(standardizedRootPath + "/") else {
            throw MediaTransportError.invalidInput(reason: "resolved path escapes root")
        }
        // Also verify symlink targets cannot escape rootURL when the file already exists.
        if FileManager.default.fileExists(atPath: candidate.path) {
            let resolvedRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
            let resolvedTarget = candidate.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedTarget == resolvedRoot || resolvedTarget.hasPrefix(resolvedRoot + "/") else {
                throw MediaTransportError.invalidInput(reason: "symlink target escapes root")
            }
        }
        return (cleanRel, candidate)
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
