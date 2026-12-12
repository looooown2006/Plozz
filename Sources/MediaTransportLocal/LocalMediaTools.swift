import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - N019: LocalDirectoryWatcher (Incremental Rescan Diff)

/// Change set computed between two snapshots of a local media directory tree (N019).
public struct LocalDirectoryDiff: Hashable, Sendable {
    public let rootPath: String
    public let capturedAt: Date
    public let added: [LocalFileSnapshotNode]
    public let removed: [LocalFileSnapshotNode]
    public let modified: [LocalFileSnapshotNode]
    public let unchangedCount: Int
    public let skippedUnchangedDirectories: Int
    public let scanDurationMs: Double

    public var hasChanges: Bool {
        !added.isEmpty || !removed.isEmpty || !modified.isEmpty
    }

    public init(
        rootPath: String,
        capturedAt: Date = Date(),
        added: [LocalFileSnapshotNode],
        removed: [LocalFileSnapshotNode],
        modified: [LocalFileSnapshotNode],
        unchangedCount: Int,
        skippedUnchangedDirectories: Int = 0,
        scanDurationMs: Double = 0
    ) {
        self.rootPath = rootPath
        self.capturedAt = capturedAt
        self.added = added
        self.removed = removed
        self.modified = modified
        self.unchangedCount = unchangedCount
        self.skippedUnchangedDirectories = skippedUnchangedDirectories
        self.scanDurationMs = scanDurationMs
    }
}

#if canImport(Darwin)
private final class SendableVNodeSource: @unchecked Sendable {
    private let source: DispatchSourceFileSystemObject
    init(_ source: DispatchSourceFileSystemObject) {
        self.source = source
    }
    func cancel() {
        source.cancel()
    }
}
#endif

/// Incremental directory-tree watcher with O(1) directory mtime diffing and optional vnode event notification (N019).
public actor LocalDirectoryWatcher {
    private let rootURL: URL
    private let resolvedRootPath: String
    private let includeHiddenFiles: Bool
    private var lastSnapshot: LocalDirectoryTreeSnapshot?
    private var continuations: [UUID: AsyncStream<LocalDirectoryDiff>.Continuation] = [:]
    private var pollTask: Task<Void, Never>?
    #if canImport(Darwin)
    private var vnodeSource: SendableVNodeSource?
    #endif

    public init(rootURL: URL, includeHiddenFiles: Bool = false) {
        self.rootURL = rootURL
        self.resolvedRootPath = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        self.includeHiddenFiles = includeHiddenFiles
    }

    deinit {
        pollTask?.cancel()
        #if canImport(Darwin)
        vnodeSource?.cancel()
        #endif
    }

    /// Returns the most recently captured tree snapshot, if any.
    public func currentSnapshot() -> LocalDirectoryTreeSnapshot? {
        lastSnapshot
    }

    /// Performs an incremental rescan comparing against the previous snapshot and returns the exact diff.
    public func rescan() async -> LocalDirectoryDiff {
        let start = Date()
        let accessed = rootURL.startAccessingSecurityScopedResource()
        defer { if accessed { rootURL.stopAccessingSecurityScopedResource() } }

        let previous = lastSnapshot
        let (snapshot, skippedDirs) = captureIncrementalSnapshot(previous: previous)
        lastSnapshot = snapshot

        let diff = Self.computeDiff(
            previous: previous,
            current: snapshot,
            skippedUnchangedDirectories: skippedDirs,
            scanDurationMs: Date().timeIntervalSince(start) * 1000.0
        )

        if diff.hasChanges {
            for (_, cont) in continuations {
                cont.yield(diff)
            }
        }
        return diff
    }

    /// Computes a deterministic diff between two arbitrary snapshots without touching disk.
    public static func computeDiff(
        previous: LocalDirectoryTreeSnapshot?,
        current: LocalDirectoryTreeSnapshot,
        skippedUnchangedDirectories: Int = 0,
        scanDurationMs: Double = 0
    ) -> LocalDirectoryDiff {
        guard let previous else {
            let allAdded = current.filesByPath.values.sorted { $0.relativePath < $1.relativePath }
            return LocalDirectoryDiff(
                rootPath: current.rootPath,
                capturedAt: current.capturedAt,
                added: allAdded,
                removed: [],
                modified: [],
                unchangedCount: 0,
                skippedUnchangedDirectories: skippedUnchangedDirectories,
                scanDurationMs: scanDurationMs
            )
        }

        var added: [LocalFileSnapshotNode] = []
        var removed: [LocalFileSnapshotNode] = []
        var modified: [LocalFileSnapshotNode] = []
        var unchangedCount = 0

        for (path, curNode) in current.filesByPath {
            if let oldNode = previous.filesByPath[path] {
                if oldNode.byteSize != curNode.byteSize ||
                    oldNode.modifiedAt != curNode.modifiedAt ||
                    oldNode.isDirectory != curNode.isDirectory {
                    modified.append(curNode)
                } else {
                    unchangedCount += 1
                }
            } else {
                added.append(curNode)
            }
        }

        for (path, oldNode) in previous.filesByPath where current.filesByPath[path] == nil {
            removed.append(oldNode)
        }

        added.sort { $0.relativePath < $1.relativePath }
        removed.sort { $0.relativePath < $1.relativePath }
        modified.sort { $0.relativePath < $1.relativePath }

        return LocalDirectoryDiff(
            rootPath: current.rootPath,
            capturedAt: current.capturedAt,
            added: added,
            removed: removed,
            modified: modified,
            unchangedCount: unchangedCount,
            skippedUnchangedDirectories: skippedUnchangedDirectories,
            scanDurationMs: scanDurationMs
        )
    }

    /// Returns an `AsyncStream` emitting incremental diffs whenever changes are detected.
    public func changesStream() -> AsyncStream<LocalDirectoryDiff> {
        let token = UUID()
        return AsyncStream { continuation in
            continuations[token] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeContinuation(id: token) }
            }
        }
    }

    /// Starts periodic incremental monitoring (plus root vnode event trigger on Darwin).
    public func startMonitoring(pollIntervalSeconds: TimeInterval = 5.0) {
        stopMonitoring()
        let intervalNs = UInt64(max(0.5, pollIntervalSeconds) * 1_000_000_000)

        #if canImport(Darwin)
        let fd = Darwin.open(rootURL.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .extend],
                queue: DispatchQueue.global(qos: .utility)
            )
            source.setEventHandler { [weak self] in
                guard let self else { return }
                Task { _ = await self.rescan() }
            }
            source.setCancelHandler {
                Darwin.close(fd)
            }
            source.resume()
            vnodeSource = SendableVNodeSource(source)
        }
        #endif

        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                _ = await self.rescan()
                try? await Task.sleep(nanoseconds: intervalNs)
            }
        }
    }

    /// Stops periodic and vnode monitoring.
    public func stopMonitoring() {
        pollTask?.cancel()
        pollTask = nil
        #if canImport(Darwin)
        vnodeSource?.cancel()
        vnodeSource = nil
        #endif
    }

    private func removeContinuation(id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func captureIncrementalSnapshot(
        previous: LocalDirectoryTreeSnapshot?
    ) -> (LocalDirectoryTreeSnapshot, Int) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        let keySet = Set(keys)
        let options: FileManager.DirectoryEnumerationOptions = includeHiddenFiles ? [] : [.skipsHiddenFiles]

        var dirMtimes: [String: Date] = [:]
        var files: [String: LocalFileSnapshotNode] = [:]
        var visitedDirs = Set<String>()
        var queue: [(String, URL)] = [("", rootURL)]
        var skippedDirs = 0

        // Group previous direct children by parent directory so unchanged directories skip contentsOfDirectory in O(1).
        var previousDirectChildren: [String: [LocalFileSnapshotNode]] = [:]
        if let previous {
            for node in previous.filesByPath.values {
                let parent = Self.parentDirectory(of: node.relativePath)
                previousDirectChildren[parent, default: []].append(node)
            }
        }

        let rootPrefix = resolvedRootPath.hasSuffix("/") ? resolvedRootPath : (resolvedRootPath + "/")

        while !queue.isEmpty {
            let (relDir, dirURL) = queue.removeFirst()
            let resolvedDir = dirURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard (resolvedDir == resolvedRootPath || resolvedDir.hasPrefix(rootPrefix)),
                  visitedDirs.insert(resolvedDir).inserted else {
                continue
            }

            let mtime = (try? dirURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let mtime {
                dirMtimes[relDir] = mtime
            }

            // O(1) directory-level mtime fast path: no entries added/removed, only refresh file stats in place.
            if let previous,
               let mtime,
               let prevMtime = previous.directoryMtimes[relDir],
               prevMtime == mtime,
               let cachedChildren = previousDirectChildren[relDir] {
                skippedDirs += 1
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
                guard resolvedChild == resolvedRootPath || resolvedChild.hasPrefix(rootPrefix) else { continue }
                let vals = try? child.resourceValues(forKeys: keySet)
                let isDir = vals?.isDirectory ?? false
                let relPath = relDir.isEmpty ? child.lastPathComponent : "\(relDir)/\(child.lastPathComponent)"
                let node = LocalFileSnapshotNode(
                    relativePath: relPath,
                    isDirectory: isDir,
                    byteSize: isDir ? 0 : Int64(vals?.fileSize ?? 0),
                    modifiedAt: vals?.contentModificationDate
                )
                files[relPath] = node
                if isDir {
                    queue.append((relPath, child))
                }
            }
        }

        let snapshot = LocalDirectoryTreeSnapshot(
            rootPath: resolvedRootPath,
            capturedAt: Date(),
            directoryMtimes: dirMtimes,
            filesByPath: files
        )
        return (snapshot, skippedDirs)
    }

    private static func parentDirectory(of relativePath: String) -> String {
        guard let idx = relativePath.lastIndex(of: "/") else { return "" }
        return String(relativePath[..<idx])
    }
}

// MARK: - N020: LocalNFOWriter (Kodi / Emby .nfo XML Reader & Writer)

/// Kodi/Emby/Jellyfin `.nfo` document root kind (N020).
public enum LocalNFODocumentKind: String, Codable, Hashable, Sendable {
    case movie = "movie"
    case tvshow = "tvshow"
    case episode = "episodedetails"
}

/// Reads and writes Kodi/Emby-compatible `.nfo` XML files safely and atomically (N020).
public enum LocalNFOWriter {
    /// Serializes `LocalNFOMetadata` into standards-compliant Kodi/Emby XML.
    public static func renderXML(
        _ metadata: LocalNFOMetadata,
        kind: LocalNFODocumentKind = .movie
    ) -> String {
        var lines: [String] = []
        lines.append("<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>")
        lines.append("<\(kind.rawValue)>")

        if let title = metadata.title, !title.isEmpty {
            lines.append("  <title>\(escapeXML(title))</title>")
        }
        if let original = metadata.originalTitle, !original.isEmpty {
            lines.append("  <originaltitle>\(escapeXML(original))</originaltitle>")
        }
        if let year = metadata.year {
            lines.append("  <year>\(year)</year>")
        }
        if let premiered = metadata.premiered, !premiered.isEmpty {
            let tag = kind == .episode ? "aired" : "premiered"
            lines.append("  <\(tag)>\(escapeXML(premiered))</\(tag)>")
        }
        if let season = metadata.season {
            lines.append("  <season>\(season)</season>")
        }
        if let episode = metadata.episode {
            lines.append("  <episode>\(episode)</episode>")
        }
        if let rating = metadata.rating, rating.isFinite {
            let formatted = String(format: "%.1f", rating)
            lines.append("  <rating>\(formatted)</rating>")
            lines.append("  <ratings>")
            lines.append("    <rating name=\"default\" max=\"10\" default=\"true\">")
            lines.append("      <value>\(formatted)</value>")
            lines.append("    </rating>")
            lines.append("  </ratings>")
        }
        if let tagline = metadata.tagline, !tagline.isEmpty {
            lines.append("  <tagline>\(escapeXML(tagline))</tagline>")
        }
        if let plot = metadata.plot, !plot.isEmpty {
            lines.append("  <plot>\(escapeXML(plot))</plot>")
        }
        if let studio = metadata.studio, !studio.isEmpty {
            lines.append("  <studio>\(escapeXML(studio))</studio>")
        }
        if let imdbID = metadata.imdbID, !imdbID.isEmpty {
            lines.append("  <imdbid>\(escapeXML(imdbID))</imdbid>")
            lines.append("  <uniqueid type=\"imdb\" default=\"true\">\(escapeXML(imdbID))</uniqueid>")
        }
        if let tmdbID = metadata.tmdbID, !tmdbID.isEmpty {
            lines.append("  <tmdbid>\(escapeXML(tmdbID))</tmdbid>")
            lines.append("  <uniqueid type=\"tmdb\">\(escapeXML(tmdbID))</uniqueid>")
        }
        for genre in metadata.genres where !genre.isEmpty {
            lines.append("  <genre>\(escapeXML(genre))</genre>")
        }
        for director in metadata.directors where !director.isEmpty {
            lines.append("  <director>\(escapeXML(director))</director>")
        }
        for actor in metadata.actors where !actor.isEmpty {
            lines.append("  <actor><name>\(escapeXML(actor))</name></actor>")
        }

        lines.append("</\(kind.rawValue)>")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Reads and parses a `.nfo` file from disk.
    public static func read(from url: URL, rootURL: URL? = nil) throws -> LocalNFOMetadata {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let xml = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        let rel: String
        if let rootURL {
            let rootPath = rootURL.standardizedFileURL.path
            let filePath = url.standardizedFileURL.path
            let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
            rel = filePath.hasPrefix(prefix) ? String(filePath.dropFirst(prefix.count)) : url.lastPathComponent
        } else {
            rel = url.lastPathComponent
        }
        return LocalMediaSidecarDiscovery.parseNFO(xml: xml, url: url, relativePath: rel)
    }

    /// Atomically writes a `.nfo` XML file to disk.
    public static func write(
        _ metadata: LocalNFOMetadata,
        to destinationURL: URL,
        kind: LocalNFODocumentKind = .movie
    ) throws {
        let xml = renderXML(metadata, kind: kind)
        guard let data = xml.data(using: .utf8) else {
            throw NSError(domain: "LocalNFOWriter", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to encode NFO UTF-8"])
        }
        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try data.write(to: destinationURL, options: .atomic)
    }

    /// Computes the conventional sidecar `.nfo` URL alongside a media file.
    public static func sidecarNFOURL(for mediaURL: URL) -> URL {
        mediaURL.deletingPathExtension().appendingPathExtension("nfo")
    }

    public static func escapeXML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

// MARK: - N021: LocalMediaProbe (Fast Header Container Sniffer)

/// Container format identified by `LocalMediaProbe` (N021).
public enum LocalMediaContainerFormat: String, Codable, Hashable, Sendable {
    case mp4 = "MP4"
    case quickTime = "MOV"
    case matroska = "MKV"
    case webm = "WebM"
    case flac = "FLAC"
    case wav = "WAV"
    case mp3 = "MP3"
    case mpegTS = "MPEG-TS"
    case unknown = "Unknown"
}

/// Fast zero-decode container probe result (duration, codecs, resolution, audio specs) (N021).
public struct LocalMediaProbeResult: Codable, Hashable, Sendable {
    public let container: LocalMediaContainerFormat
    public let fileSizeBytes: Int64
    public let durationSeconds: TimeInterval?
    public let videoCodec: String?
    public let width: Int?
    public let height: Int?
    public let audioCodec: String?
    public let audioChannels: Int?
    public let sampleRateHz: Int?
    public let bitDepth: Int?
    public let estimatedBitrateBps: Int64?

    public init(
        container: LocalMediaContainerFormat,
        fileSizeBytes: Int64,
        durationSeconds: TimeInterval? = nil,
        videoCodec: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        audioCodec: String? = nil,
        audioChannels: Int? = nil,
        sampleRateHz: Int? = nil,
        bitDepth: Int? = nil,
        estimatedBitrateBps: Int64? = nil
    ) {
        self.container = container
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
        self.videoCodec = videoCodec
        self.width = width
        self.height = height
        self.audioCodec = audioCodec
        self.audioChannels = audioChannels
        self.sampleRateHz = sampleRateHz
        self.bitDepth = bitDepth
        self.estimatedBitrateBps = estimatedBitrateBps
    }
}

/// Fast header-only MP4/MOV, MKV/WebM, FLAC, WAV, MP3, and MPEG-TS sniffer without decoding frames (N021).
public enum LocalMediaProbe {
    /// Probes a local media file by reading only bounded header/footer chunks (< 1 MB total).
    public static func probe(url: URL, maxHeaderBytes: Int = 512 * 1024) throws -> LocalMediaProbeResult {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let headLimit = Int(min(Int64(max(4096, maxHeaderBytes)), fileSize))
        let headData = (try? handle.read(upToCount: headLimit)) ?? Data()
        let bytes = Array(headData)

        // 1. FLAC ("fLaC")
        if bytes.count >= 42 && bytes[0] == 0x66 && bytes[1] == 0x4C && bytes[2] == 0x61 && bytes[3] == 0x43 {
            return parseFLAC(bytes: bytes, fileSize: fileSize)
        }

        // 2. MKV / WebM (EBML magic 0x1A 0x45 0xDF 0xA3)
        if bytes.count >= 4 && bytes[0] == 0x1A && bytes[1] == 0x45 && bytes[2] == 0xDF && bytes[3] == 0xA3 {
            return parseMatroska(bytes: bytes, fileSize: fileSize)
        }

        // 3. MP4 / M4V / MOV (`ftyp` or `moov` or `mdat` box at offset 4)
        if bytes.count >= 12 {
            let boxType = ascii4(bytes, at: 4)
            if boxType == "ftyp" || boxType == "moov" || boxType == "mdat" || boxType == "wide" || boxType == "free" {
                return parseMP4(handle: handle, headBytes: bytes, fileSize: fileSize)
            }
        }

        // 4. WAV ("RIFF....WAVE")
        if bytes.count >= 44 && ascii4(bytes, at: 0) == "RIFF" && ascii4(bytes, at: 8) == "WAVE" {
            return parseWAV(bytes: bytes, fileSize: fileSize)
        }

        // 5. MPEG-TS (0x47 sync byte spaced by 188 bytes)
        if bytes.count >= 377 && bytes[0] == 0x47 && bytes[188] == 0x47 && bytes[376] == 0x47 {
            return LocalMediaProbeResult(container: .mpegTS, fileSizeBytes: fileSize)
        }

        // 6. MP3 (ID3v2 header or MPEG frame sync 0xFF 0xE0)
        if bytes.count >= 10 && ascii3(bytes, at: 0) == "ID3" || (bytes.count >= 4 && bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0) {
            return parseMP3(bytes: bytes, fileSize: fileSize)
        }

        return LocalMediaProbeResult(container: .unknown, fileSizeBytes: fileSize)
    }

    /// Probes in-memory container header bytes directly (useful for unit tests and stream previews).
    public static func probe(headerData: Data, totalFileSize: Int64? = nil) -> LocalMediaProbeResult {
        let bytes = Array(headerData)
        let size = totalFileSize ?? Int64(bytes.count)
        if bytes.count >= 42 && bytes[0] == 0x66 && bytes[1] == 0x4C && bytes[2] == 0x61 && bytes[3] == 0x43 {
            return parseFLAC(bytes: bytes, fileSize: size)
        }
        if bytes.count >= 4 && bytes[0] == 0x1A && bytes[1] == 0x45 && bytes[2] == 0xDF && bytes[3] == 0xA3 {
            return parseMatroska(bytes: bytes, fileSize: size)
        }
        if bytes.count >= 12 {
            let boxType = ascii4(bytes, at: 4)
            if boxType == "ftyp" || boxType == "moov" || boxType == "mdat" || boxType == "wide" || boxType == "free" {
                return parseMP4Bytes(bytes, fileSize: size)
            }
        }
        if bytes.count >= 44 && ascii4(bytes, at: 0) == "RIFF" && ascii4(bytes, at: 8) == "WAVE" {
            return parseWAV(bytes: bytes, fileSize: size)
        }
        if bytes.count >= 377 && bytes[0] == 0x47 && bytes[188] == 0x47 && bytes[376] == 0x47 {
            return LocalMediaProbeResult(container: .mpegTS, fileSizeBytes: size)
        }
        if (bytes.count >= 10 && ascii3(bytes, at: 0) == "ID3") || (bytes.count >= 4 && bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0) {
            return parseMP3(bytes: bytes, fileSize: size)
        }
        return LocalMediaProbeResult(container: .unknown, fileSizeBytes: size)
    }

    // MARK: - FLAC Parser

    private static func parseFLAC(bytes: [UInt8], fileSize: Int64) -> LocalMediaProbeResult {
        // Metadata block header at offset 4: bit 0..6 = block type (0 = STREAMINFO), bytes 5..7 = length (34).
        let blockType = bytes[4] & 0x7F
        guard blockType == 0, bytes.count >= 42 else {
            return LocalMediaProbeResult(container: .flac, fileSizeBytes: fileSize, audioCodec: "FLAC")
        }
        // STREAMINFO starts at offset 8; sampleRate (20 bits), channels-1 (3 bits), bps-1 (5 bits), totalSamples (36 bits) start at offset 18.
        let b0 = UInt64(bytes[18])
        let b1 = UInt64(bytes[19])
        let b2 = UInt64(bytes[20])
        let b3 = UInt64(bytes[21])
        let b4 = UInt64(bytes[22])
        let b5 = UInt64(bytes[23])
        let b6 = UInt64(bytes[24])
        let b7 = UInt64(bytes[25])

        let sampleRate = Int((b0 << 12) | (b1 << 4) | (b2 >> 4))
        let channels = Int(((b2 >> 1) & 0x07) + 1)
        let bitDepth = Int((((b2 & 0x01) << 4) | (b3 >> 4)) + 1)
        let totalSamples = ((b3 & 0x0F) << 32) | (b4 << 24) | (b5 << 16) | (b6 << 8) | b7
        let duration: TimeInterval? = (sampleRate > 0 && totalSamples > 0) ? Double(totalSamples) / Double(sampleRate) : nil
        let bitrate = estimatedBitrate(fileSize: fileSize, duration: duration)

        return LocalMediaProbeResult(
            container: .flac,
            fileSizeBytes: fileSize,
            durationSeconds: duration,
            audioCodec: "FLAC",
            audioChannels: channels,
            sampleRateHz: sampleRate,
            bitDepth: bitDepth,
            estimatedBitrateBps: bitrate
        )
    }

    // MARK: - MP4 / MOV Parser

    private static func parseMP4(handle: FileHandle, headBytes: [UInt8], fileSize: Int64) -> LocalMediaProbeResult {
        var result = parseMP4Bytes(headBytes, fileSize: fileSize)
        // If moov box is located at the tail of the file (non-faststart MP4), read the tail 512 KB.
        if result.durationSeconds == nil && fileSize > Int64(headBytes.count) {
            let tailSize = min(Int64(512 * 1024), fileSize)
            let tailOffset = max(0, fileSize - tailSize)
            if (try? handle.seek(toOffset: UInt64(tailOffset))) != nil,
               let tailData = try? handle.read(upToCount: Int(tailSize)),
               !tailData.isEmpty {
                let tailProbe = parseMP4Bytes(Array(tailData), fileSize: fileSize, containerOverride: result.container)
                result = LocalMediaProbeResult(
                    container: result.container,
                    fileSizeBytes: fileSize,
                    durationSeconds: result.durationSeconds ?? tailProbe.durationSeconds,
                    videoCodec: result.videoCodec ?? tailProbe.videoCodec,
                    width: result.width ?? tailProbe.width,
                    height: result.height ?? tailProbe.height,
                    audioCodec: result.audioCodec ?? tailProbe.audioCodec,
                    audioChannels: result.audioChannels ?? tailProbe.audioChannels,
                    sampleRateHz: result.sampleRateHz ?? tailProbe.sampleRateHz,
                    bitDepth: result.bitDepth ?? tailProbe.bitDepth,
                    estimatedBitrateBps: estimatedBitrate(fileSize: fileSize, duration: result.durationSeconds ?? tailProbe.durationSeconds)
                )
            }
        }
        return result
    }

    private static func parseMP4Bytes(
        _ bytes: [UInt8],
        fileSize: Int64,
        containerOverride: LocalMediaContainerFormat? = nil
    ) -> LocalMediaProbeResult {
        var container: LocalMediaContainerFormat = containerOverride ?? .mp4
        var duration: TimeInterval?
        var videoCodec: String?
        var audioCodec: String?
        var width: Int?
        var height: Int?

        // Check major brand in `ftyp`
        if bytes.count >= 12 && ascii4(bytes, at: 4) == "ftyp" {
            let brand = ascii4(bytes, at: 8)
            if brand == "qt  " {
                container = .quickTime
            }
        }

        // Locate `mvhd` box for duration
        if let mvhdOffset = findASCII4("mvhd", in: bytes) {
            let body = mvhdOffset + 4
            if body + 20 <= bytes.count {
                let version = bytes[body]
                if version == 0 && body + 20 <= bytes.count {
                    let timescale = readUInt32BE(bytes, at: body + 12)
                    let dur = readUInt32BE(bytes, at: body + 16)
                    if timescale > 0 && dur > 0 {
                        duration = Double(dur) / Double(timescale)
                    }
                } else if version == 1 && body + 32 <= bytes.count {
                    let timescale = readUInt32BE(bytes, at: body + 20)
                    let dur = readUInt64BE(bytes, at: body + 24)
                    if timescale > 0 && dur > 0 {
                        duration = Double(dur) / Double(timescale)
                    }
                }
            }
        }

        // Locate video codec FourCC & dimensions in `stsd` sample entries
        let videoFourCCs: [(String, String)] = [
            ("hvc1", "HEVC"), ("hev1", "HEVC"), ("dvh1", "HEVC (Dolby Vision)"), ("dvhe", "HEVC (Dolby Vision)"),
            ("av01", "AV1"), ("avc1", "H.264"), ("avc3", "H.264"), ("vp09", "VP9"), ("apch", "ProRes"), ("apcn", "ProRes")
        ]
        for (fourCC, label) in videoFourCCs {
            if let pos = findASCII4(fourCC, in: bytes) {
                videoCodec = label
                // VisualSampleEntry: 4(type) + 6(reserved) + 2(dataRefIdx) + 16(predef/res) + 2(width) + 2(height)
                let dimPos = pos + 28
                if dimPos + 4 <= bytes.count {
                    let w = Int(readUInt16BE(bytes, at: dimPos))
                    let h = Int(readUInt16BE(bytes, at: dimPos + 2))
                    if w > 0 && h > 0 && w <= 16384 && h <= 16384 {
                        width = w
                        height = h
                    }
                }
                break
            }
        }

        let audioFourCCs: [(String, String)] = [
            ("ec-3", "E-AC-3"), ("ac-3", "AC-3"), ("mlpa", "TrueHD"), ("fLaC", "FLAC"),
            ("Opus", "Opus"), ("mp4a", "AAC"), ("alac", "ALAC")
        ]
        for (fourCC, label) in audioFourCCs {
            if findASCII4(fourCC, in: bytes) != nil {
                audioCodec = label
                break
            }
        }

        return LocalMediaProbeResult(
            container: container,
            fileSizeBytes: fileSize,
            durationSeconds: duration,
            videoCodec: videoCodec,
            width: width,
            height: height,
            audioCodec: audioCodec,
            estimatedBitrateBps: estimatedBitrate(fileSize: fileSize, duration: duration)
        )
    }

    // MARK: - Matroska / WebM EBML Parser

    private static func parseMatroska(bytes: [UInt8], fileSize: Int64) -> LocalMediaProbeResult {
        var container: LocalMediaContainerFormat = .matroska
        if findASCIISubstring("webm", in: bytes, limit: min(bytes.count, 128)) != nil {
            container = .webm
        }

        var timecodeScale: UInt64 = 1_000_000 // Default 1 ms in ns
        var rawDuration: Double?
        var pixelWidth: Int?
        var pixelHeight: Int?
        var audioChannels: Int?

        // Scan EBML elements inside header buffer for TimecodeScale (0x2AD7B1), Duration (0x4489),
        // PixelWidth (0xB0), PixelHeight (0xBA), Channels (0x9F).
        var i = 0
        let count = bytes.count
        while i + 3 < count {
            // TimecodeScale: 3-byte ID 0x2A 0xD7 0xB1
            if bytes[i] == 0x2A && bytes[i + 1] == 0xD7 && bytes[i + 2] == 0xB1 {
                if let (size, valStart) = readEBMLVInt(bytes, at: i + 3), size >= 1, size <= 8, valStart + size <= count {
                    let scale = readUIntBE(bytes, at: valStart, length: size)
                    if scale > 0 { timecodeScale = scale }
                    i = valStart + size
                    continue
                }
            }
            // Duration: 2-byte ID 0x44 0x89 (4-byte Float or 8-byte Double)
            if bytes[i] == 0x44 && bytes[i + 1] == 0x89 {
                if let (size, valStart) = readEBMLVInt(bytes, at: i + 2), valStart + size <= count {
                    if size == 4 {
                        let bits = readUInt32BE(bytes, at: valStart)
                        let f = Float(bitPattern: bits)
                        if f.isFinite && f > 0 { rawDuration = Double(f) }
                    } else if size == 8 {
                        let bits = readUInt64BE(bytes, at: valStart)
                        let d = Double(bitPattern: bits)
                        if d.isFinite && d > 0 { rawDuration = d }
                    }
                    i = valStart + size
                    continue
                }
            }
            // PixelWidth (0xB0) followed closely by PixelHeight (0xBA) inside Video element (0xE0)
            if bytes[i] == 0xE0 {
                if let (videoSize, videoStart) = readEBMLVInt(bytes, at: i + 1),
                   videoSize > 0, videoSize <= 256, videoStart + videoSize <= count {
                    var j = videoStart
                    let videoEnd = videoStart + videoSize
                    while j + 2 < videoEnd {
                        let eid = bytes[j]
                        if let (s, vStart) = readEBMLVInt(bytes, at: j + 1), vStart + s <= videoEnd, s >= 1, s <= 4 {
                            if eid == 0xB0 {
                                let w = Int(readUIntBE(bytes, at: vStart, length: s))
                                if w > 0 && w <= 16384 { pixelWidth = w }
                            } else if eid == 0xBA {
                                let h = Int(readUIntBE(bytes, at: vStart, length: s))
                                if h > 0 && h <= 16384 { pixelHeight = h }
                            }
                            j = vStart + s
                        } else {
                            break
                        }
                    }
                }
            }
            // Audio element (0xE1) containing Channels (0x9F)
            if bytes[i] == 0xE1 && audioChannels == nil {
                if let (audioSize, audioStart) = readEBMLVInt(bytes, at: i + 1),
                   audioSize > 0, audioSize <= 128, audioStart + audioSize <= count {
                    var j = audioStart
                    let audioEnd = audioStart + audioSize
                    while j + 2 < audioEnd {
                        let eid = bytes[j]
                        if let (s, vStart) = readEBMLVInt(bytes, at: j + 1), vStart + s <= audioEnd, s >= 1, s <= 8 {
                            if eid == 0x9F && s <= 2 {
                                let ch = Int(readUIntBE(bytes, at: vStart, length: s))
                                if (1...16).contains(ch) { audioChannels = ch }
                            }
                            j = vStart + s
                        } else {
                            break
                        }
                    }
                }
            }
            i += 1
        }

        let durationSeconds: TimeInterval? = rawDuration.map { ($0 * Double(timecodeScale)) / 1_000_000_000.0 }

        var videoCodec: String?
        let mkvVideoIDs: [(String, String)] = [
            ("V_MPEGH/ISO/HEVC", "HEVC"),
            ("V_MPEG4/ISO/AVC", "H.264"),
            ("V_AV1", "AV1"),
            ("V_VP9", "VP9"),
            ("V_VP8", "VP8"),
            ("V_MPEG2", "MPEG-2")
        ]
        for (codecID, label) in mkvVideoIDs {
            if findASCIISubstring(codecID, in: bytes, limit: count) != nil {
                videoCodec = label
                break
            }
        }

        var audioCodec: String?
        let mkvAudioIDs: [(String, String)] = [
            ("A_TRUEHD", "TrueHD"),
            ("A_EAC3", "E-AC-3"),
            ("A_AC3", "AC-3"),
            ("A_DTS", "DTS"),
            ("A_FLAC", "FLAC"),
            ("A_OPUS", "Opus"),
            ("A_AAC", "AAC"),
            ("A_PCM", "PCM")
        ]
        for (codecID, label) in mkvAudioIDs {
            if findASCIISubstring(codecID, in: bytes, limit: count) != nil {
                audioCodec = label
                break
            }
        }

        return LocalMediaProbeResult(
            container: container,
            fileSizeBytes: fileSize,
            durationSeconds: durationSeconds,
            videoCodec: videoCodec,
            width: pixelWidth,
            height: pixelHeight,
            audioCodec: audioCodec,
            audioChannels: audioChannels,
            estimatedBitrateBps: estimatedBitrate(fileSize: fileSize, duration: durationSeconds)
        )
    }

    // MARK: - WAV & MP3 Parsers

    private static func parseWAV(bytes: [UInt8], fileSize: Int64) -> LocalMediaProbeResult {
        var channels: Int?
        var sampleRate: Int?
        var bitDepth: Int?
        var byteRate: Int = 0
        var dataSize: Int64?

        var offset = 12
        while offset + 8 <= bytes.count {
            let chunkID = ascii4(bytes, at: offset)
            let chunkSize = Int(readUInt32LE(bytes, at: offset + 4))
            let body = offset + 8
            if chunkID == "fmt " && body + 16 <= bytes.count {
                channels = Int(readUInt16LE(bytes, at: body + 2))
                sampleRate = Int(readUInt32LE(bytes, at: body + 4))
                byteRate = Int(readUInt32LE(bytes, at: body + 8))
                bitDepth = Int(readUInt16LE(bytes, at: body + 14))
            } else if chunkID == "data" {
                dataSize = Int64(chunkSize)
                break
            }
            offset = body + chunkSize + (chunkSize & 1)
        }

        let payloadBytes = dataSize ?? max(0, fileSize - 44)
        let duration: TimeInterval? = byteRate > 0 ? Double(payloadBytes) / Double(byteRate) : nil
        return LocalMediaProbeResult(
            container: .wav,
            fileSizeBytes: fileSize,
            durationSeconds: duration,
            audioCodec: "PCM",
            audioChannels: channels,
            sampleRateHz: sampleRate,
            bitDepth: bitDepth,
            estimatedBitrateBps: byteRate > 0 ? Int64(byteRate * 8) : nil
        )
    }

    private static func parseMP3(bytes: [UInt8], fileSize: Int64) -> LocalMediaProbeResult {
        var offset = 0
        if bytes.count >= 10 && ascii3(bytes, at: 0) == "ID3" {
            let tagSize = (Int(bytes[6] & 0x7F) << 21)
                | (Int(bytes[7] & 0x7F) << 14)
                | (Int(bytes[8] & 0x7F) << 7)
                | Int(bytes[9] & 0x7F)
            offset = min(bytes.count, 10 + tagSize)
        }
        // Scan for MPEG-1 Layer III frame header (0xFF 0xFB / 0xFA / 0xF3 / 0xF2)
        let bitratesKbps = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
        let sampleRates = [44100, 48000, 32000, 0]
        while offset + 4 <= bytes.count {
            if bytes[offset] == 0xFF && (bytes[offset + 1] & 0xE0) == 0xE0 {
                let versionBits = (bytes[offset + 1] >> 3) & 0x03
                let layerBits = (bytes[offset + 1] >> 1) & 0x03
                let bitrateIdx = Int((bytes[offset + 2] >> 4) & 0x0F)
                let srIdx = Int((bytes[offset + 2] >> 2) & 0x03)
                let channelMode = (bytes[offset + 3] >> 6) & 0x03
                if versionBits == 3 && layerBits == 1 && bitrateIdx > 0 && bitrateIdx < 15 && srIdx < 3 {
                    let bps = Int64(bitratesKbps[bitrateIdx]) * 1000
                    let audioBytes = max(0, fileSize - Int64(offset))
                    let duration = bps > 0 ? Double(audioBytes * 8) / Double(bps) : nil
                    return LocalMediaProbeResult(
                        container: .mp3,
                        fileSizeBytes: fileSize,
                        durationSeconds: duration,
                        audioCodec: "MP3",
                        audioChannels: channelMode == 3 ? 1 : 2,
                        sampleRateHz: sampleRates[srIdx],
                        estimatedBitrateBps: bps
                    )
                }
            }
            offset += 1
        }
        return LocalMediaProbeResult(container: .mp3, fileSizeBytes: fileSize, audioCodec: "MP3")
    }

    // MARK: - Binary Helpers

    private static func estimatedBitrate(fileSize: Int64, duration: TimeInterval?) -> Int64? {
        guard let duration, duration > 0.1, fileSize > 0 else { return nil }
        return Int64((Double(fileSize) * 8.0) / duration)
    }

    private static func ascii3(_ b: [UInt8], at i: Int) -> String {
        String(decoding: b[i..<(i + 3)], as: UTF8.self)
    }

    private static func ascii4(_ b: [UInt8], at i: Int) -> String {
        String(decoding: b[i..<(i + 4)], as: UTF8.self)
    }

    private static func readUInt16BE(_ b: [UInt8], at i: Int) -> UInt16 {
        (UInt16(b[i]) << 8) | UInt16(b[i + 1])
    }

    private static func readUInt16LE(_ b: [UInt8], at i: Int) -> UInt16 {
        UInt16(b[i]) | (UInt16(b[i + 1]) << 8)
    }

    private static func readUInt32BE(_ b: [UInt8], at i: Int) -> UInt32 {
        (UInt32(b[i]) << 24) | (UInt32(b[i + 1]) << 16) | (UInt32(b[i + 2]) << 8) | UInt32(b[i + 3])
    }

    private static func readUInt32LE(_ b: [UInt8], at i: Int) -> UInt32 {
        UInt32(b[i]) | (UInt32(b[i + 1]) << 8) | (UInt32(b[i + 2]) << 16) | (UInt32(b[i + 3]) << 24)
    }

    private static func readUInt64BE(_ b: [UInt8], at i: Int) -> UInt64 {
        (UInt64(readUInt32BE(b, at: i)) << 32) | UInt64(readUInt32BE(b, at: i + 4))
    }

    private static func readUIntBE(_ b: [UInt8], at i: Int, length: Int) -> UInt64 {
        var acc: UInt64 = 0
        for offset in 0..<length {
            acc = (acc << 8) | UInt64(b[i + offset])
        }
        return acc
    }

    private static func readEBMLVInt(_ b: [UInt8], at i: Int) -> (Int, Int)? {
        guard i < b.count else { return nil }
        let first = b[i]
        guard first != 0 else { return nil }
        var mask: UInt8 = 0x80
        var width = 1
        while (first & mask) == 0 && width < 8 {
            mask >>= 1
            width += 1
        }
        guard i + width <= b.count else { return nil }
        var value = Int(first & ~mask)
        for k in 1..<width {
            value = (value << 8) | Int(b[i + k])
        }
        return (value, i + width)
    }

    private static func findASCII4(_ fourCC: String, in bytes: [UInt8]) -> Int? {
        let needle = Array(fourCC.utf8)
        guard needle.count == 4, bytes.count >= 4 else { return nil }
        let limit = bytes.count - 4
        var i = 0
        while i <= limit {
            if bytes[i] == needle[0] && bytes[i + 1] == needle[1] && bytes[i + 2] == needle[2] && bytes[i + 3] == needle[3] {
                return i
            }
            i += 1
        }
        return nil
    }

    private static func findASCIISubstring(_ text: String, in bytes: [UInt8], limit: Int) -> Int? {
        let needle = Array(text.utf8)
        let n = needle.count
        guard n > 0, limit >= n else { return nil }
        let end = limit - n
        var i = 0
        while i <= end {
            if bytes[i] == needle[0] {
                var j = 1
                while j < n && bytes[i + j] == needle[j] { j += 1 }
                if j == n { return i }
            }
            i += 1
        }
        return nil
    }
}

// MARK: - N022: LocalBatchRenamer (Preview + Safe Rollback Rename)

/// Naming template for `LocalBatchRenamer` (N022).
public enum LocalRenameTemplate: String, Codable, Hashable, Sendable {
    /// Movies: `Title (Year).ext`, TV: `Title - S01E02.ext`
    case plexStandard
    /// Movies: `Title (Year) [4K HEVC].ext`, TV: `Title S01E02 [1080p].ext`
    case detailedTechnical
    /// Movies: `Title.Year.ext`, TV: `Title.S01E02.ext`
    case dotSeparated
}

/// Single proposed rename operation inside a `LocalRenamePlan` (N022).
public struct LocalRenameOperation: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let sourceURL: URL
    public let destinationURL: URL
    public let parsed: ParsedMediaFilename
    public let hasConflict: Bool

    public init(
        id: UUID = UUID(),
        sourceURL: URL,
        destinationURL: URL,
        parsed: ParsedMediaFilename,
        hasConflict: Bool
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.destinationURL = destinationURL
        self.parsed = parsed
        self.hasConflict = hasConflict
    }
}

/// Previewable batch rename plan with conflict diagnostics (N022).
public struct LocalRenamePlan: Hashable, Sendable {
    public let id: UUID
    public let template: LocalRenameTemplate
    public let operations: [LocalRenameOperation]
    public let skippedCount: Int

    public var conflictCount: Int {
        operations.filter(\.hasConflict).count
    }

    public init(
        id: UUID = UUID(),
        template: LocalRenameTemplate,
        operations: [LocalRenameOperation],
        skippedCount: Int
    ) {
        self.id = id
        self.template = template
        self.operations = operations
        self.skippedCount = skippedCount
    }
}

/// Executed batch rename transaction that can be cleanly rolled back (N022).
public struct LocalRenameTransaction: Codable, Hashable, Identifiable, Sendable {
    public struct AppliedMove: Codable, Hashable, Sendable {
        public let originalURL: URL
        public let renamedURL: URL
    }

    public let id: UUID
    public let executedAt: Date
    public let appliedMoves: [AppliedMove]

    public init(id: UUID = UUID(), executedAt: Date = Date(), appliedMoves: [AppliedMove]) {
        self.id = id
        self.executedAt = executedAt
        self.appliedMoves = appliedMoves
    }
}

/// Previewable, collision-safe batch renamer powered by `MediaFilenameParser` with full rollback support (N022).
public actor LocalBatchRenamer {
    private let parser: MediaFilenameParser
    private var history: [LocalRenameTransaction] = []

    public init(parser: MediaFilenameParser = .shared) {
        self.parser = parser
    }

    /// Generates a dry-run preview plan without touching disk.
    public func preview(
        fileURLs: [URL],
        template: LocalRenameTemplate = .plexStandard,
        includeSidecars: Bool = true
    ) -> LocalRenamePlan {
        let fm = FileManager.default
        var operations: [LocalRenameOperation] = []
        var plannedDestinations = Set<String>()
        var skipped = 0

        for url in fileURLs {
            let fileName = url.lastPathComponent
            let ext = url.pathExtension
            let parsed = parser.parse(fileName)
            let targetStem = Self.formatStem(parsed: parsed, template: template)
            let sanitizedStem = Self.sanitizeFilenameComponent(targetStem)
            guard !sanitizedStem.isEmpty else {
                skipped += 1
                continue
            }
            let targetName = ext.isEmpty ? sanitizedStem : "\(sanitizedStem).\(ext)"
            let dir = url.deletingLastPathComponent()
            let destURL = dir.appendingPathComponent(targetName)

            if destURL.standardizedFileURL.path == url.standardizedFileURL.path {
                skipped += 1
                continue
            }

            let destKey = destURL.standardizedFileURL.path.lowercased()
            let existsOnDisk = fm.fileExists(atPath: destURL.path)
            let conflict = existsOnDisk || plannedDestinations.contains(destKey)
            plannedDestinations.insert(destKey)

            operations.append(LocalRenameOperation(
                sourceURL: url,
                destinationURL: destURL,
                parsed: parsed,
                hasConflict: conflict
            ))

            if includeSidecars {
                let sidecars = LocalMediaSidecarDiscovery.discover(for: url, rootURL: dir, parseNFOContent: false)
                let oldStem = url.deletingPathExtension().lastPathComponent
                for sub in sidecars.subtitles where sub.url.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL {
                    let subStem = sub.url.deletingPathExtension().lastPathComponent
                    if let range = subStem.range(of: oldStem, options: [.caseInsensitive, .anchored]) {
                        let suffix = String(subStem[range.upperBound...])
                        let newSubName = "\(sanitizedStem)\(suffix).\(sub.format)"
                        let newSubURL = dir.appendingPathComponent(newSubName)
                        let subDestKey = newSubURL.standardizedFileURL.path.lowercased()
                        let subConflict = fm.fileExists(atPath: newSubURL.path) || plannedDestinations.contains(subDestKey)
                        plannedDestinations.insert(subDestKey)
                        operations.append(LocalRenameOperation(
                            sourceURL: sub.url,
                            destinationURL: newSubURL,
                            parsed: parsed,
                            hasConflict: subConflict
                        ))
                    }
                }
            }
        }

        return LocalRenamePlan(template: template, operations: operations, skippedCount: skipped)
    }

    /// Executes a rename plan, automatically rolling back partial moves if any step fails.
    public func execute(plan: LocalRenamePlan, skipConflicts: Bool = true) throws -> LocalRenameTransaction {
        let fm = FileManager.default
        var applied: [LocalRenameTransaction.AppliedMove] = []

        do {
            for op in plan.operations {
                if op.hasConflict || fm.fileExists(atPath: op.destinationURL.path) {
                    if skipConflicts { continue }
                    throw NSError(domain: "LocalBatchRenamer", code: 409, userInfo: [
                        NSLocalizedDescriptionKey: "Destination already exists: \(op.destinationURL.lastPathComponent)"
                    ])
                }
                try fm.moveItem(at: op.sourceURL, to: op.destinationURL)
                applied.append(LocalRenameTransaction.AppliedMove(
                    originalURL: op.sourceURL,
                    renamedURL: op.destinationURL
                ))
            }
        } catch {
            // Roll back already-applied moves in reverse order.
            for move in applied.reversed() {
                try? fm.moveItem(at: move.renamedURL, to: move.originalURL)
            }
            throw error
        }

        let tx = LocalRenameTransaction(appliedMoves: applied)
        if !applied.isEmpty {
            history.append(tx)
            if history.count > 20 {
                history.removeFirst()
            }
        }
        return tx
    }

    /// Rolls back a previously executed transaction in reverse order.
    public func rollback(transaction: LocalRenameTransaction) throws {
        let fm = FileManager.default
        for move in transaction.appliedMoves.reversed() {
            if fm.fileExists(atPath: move.renamedURL.path) && !fm.fileExists(atPath: move.originalURL.path) {
                try fm.moveItem(at: move.renamedURL, to: move.originalURL)
            }
        }
        history.removeAll { $0.id == transaction.id }
    }

    /// Returns recorded rename transactions eligible for rollback.
    public func recentTransactions() -> [LocalRenameTransaction] {
        history
    }

    private static func formatStem(parsed: ParsedMediaFilename, template: LocalRenameTemplate) -> String {
        let title = parsed.cleanTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        switch template {
        case .plexStandard:
            if let ep = parsed.episodeCode {
                return "\(title) - \(ep)"
            }
            if let year = parsed.year {
                return "\(title) (\(year))"
            }
            return title

        case .detailedTechnical:
            var base: String
            if let ep = parsed.episodeCode {
                base = "\(title) \(ep)"
            } else if let year = parsed.year {
                base = "\(title) (\(year))"
            } else {
                base = title
            }
            var tags: [String] = []
            if let res = parsed.resolution { tags.append(res.rawValue) }
            if let hdr = parsed.dynamicRange.first { tags.append(hdr.rawValue) }
            if let vc = parsed.videoCodec { tags.append(vc.rawValue) }
            if !tags.isEmpty {
                base += " [\(tags.joined(separator: " "))]"
            }
            return base

        case .dotSeparated:
            let dottedTitle = title.split(whereSeparator: \.isWhitespace).joined(separator: ".")
            if let ep = parsed.episodeCode {
                return "\(dottedTitle).\(ep)"
            }
            if let year = parsed.year {
                return "\(dottedTitle).\(year)"
            }
            return dottedTitle
        }
    }

    private static func sanitizeFilenameComponent(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
        let filtered = raw.unicodeScalars.filter { !forbidden.contains($0) && $0.value >= 0x20 }
        return String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
