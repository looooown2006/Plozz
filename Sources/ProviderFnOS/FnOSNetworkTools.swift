import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - N033: WakeOnLANClient (UDP Magic Packet Builder & Sender)

/// Errors emitted by `WakeOnLANClient` (N033).
public enum WakeOnLANError: Error, LocalizedError, Equatable, Sendable {
    case invalidMACAddress(String)
    case invalidSecureONPassword
    case invalidBroadcastAddress(String)
    case socketCreationFailed(Int32)
    case socketOptionFailed(Int32)
    case sendFailed(Int32)
    case unsupportedPlatform

    public var errorDescription: String? {
        switch self {
        case .invalidMACAddress(let mac): return "无效的 MAC 地址: \(mac)"
        case .invalidSecureONPassword: return "SecureON 密码必须为 6 字节"
        case .invalidBroadcastAddress(let addr): return "无效的广播地址: \(addr)"
        case .socketCreationFailed(let code): return "无法创建 UDP 套接字 (\(code))"
        case .socketOptionFailed(let code): return "无法启用广播选项 (\(code))"
        case .sendFailed(let code): return "发送唤醒包失败 (\(code))"
        case .unsupportedPlatform: return "当前平台不支持原始 UDP 广播"
        }
    }
}

/// Result of a Wake-on-LAN dispatch operation (N033).
public struct WakeOnLANResult: Hashable, Sendable {
    public let normalizedMAC: String
    public let broadcastAddress: String
    public let port: UInt16
    public let packetsSent: Int
    public let packetByteLength: Int
    public let sentAt: Date

    public init(
        normalizedMAC: String,
        broadcastAddress: String,
        port: UInt16,
        packetsSent: Int,
        packetByteLength: Int,
        sentAt: Date = Date()
    ) {
        self.normalizedMAC = normalizedMAC
        self.broadcastAddress = broadcastAddress
        self.port = port
        self.packetsSent = packetsSent
        self.packetByteLength = packetByteLength
        self.sentAt = sentAt
    }
}

/// Wake-on-LAN UDP magic packet builder and broadcast sender for waking sleeping NAS / fnOS servers (N033).
public struct WakeOnLANClient: Sendable {
    private static let ioQueue = DispatchQueue(
        label: "com.thatcube.plozz.wol-udp",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public init() {}

    /// Parses MAC addresses in `AA:BB:CC:DD:EE:FF`, `AA-BB-CC-DD-EE-FF`, `AABB.CCDD.EEFF`, or `AABBCCDDEEFF` formats.
    public static func parseMACAddress(_ raw: String) throws -> [UInt8] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = trimmed
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: ".", with: "")
        guard stripped.count == 12 else {
            throw WakeOnLANError.invalidMACAddress(raw)
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(6)
        var idx = stripped.startIndex
        for _ in 0..<6 {
            let next = stripped.index(idx, offsetBy: 2)
            let hexPair = stripped[idx..<next]
            guard let byte = UInt8(hexPair, radix: 16) else {
                throw WakeOnLANError.invalidMACAddress(raw)
            }
            bytes.append(byte)
            idx = next
        }
        return bytes
    }

    /// Formats a MAC address into canonical uppercase colon-delimited form (`AA:BB:CC:DD:EE:FF`).
    public static func normalizeMACAddress(_ raw: String) throws -> String {
        let bytes = try parseMACAddress(raw)
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Builds a standard 102-byte Wake-on-LAN magic packet (`6 × 0xFF` + `16 × 6-byte MAC`),
    /// optionally appending a 6-byte SecureON password (108 bytes total).
    public static func buildMagicPacket(macAddress: String, secureONPassword: [UInt8]? = nil) throws -> Data {
        let macBytes = try parseMACAddress(macAddress)
        if let secureONPassword, secureONPassword.count != 6 {
            throw WakeOnLANError.invalidSecureONPassword
        }
        var packet = Data()
        packet.reserveCapacity(102 + (secureONPassword?.count ?? 0))
        packet.append(contentsOf: [UInt8](repeating: 0xFF, count: 6))
        for _ in 0..<16 {
            packet.append(contentsOf: macBytes)
        }
        if let secureONPassword {
            packet.append(contentsOf: secureONPassword)
        }
        return packet
    }

    /// Sends one or more UDP broadcast magic packets without blocking the Swift cooperative thread pool.
    public func wake(
        macAddress: String,
        broadcastAddress: String = "255.255.255.255",
        port: UInt16 = 9,
        repeatCount: Int = 3,
        intervalMilliseconds: Int = 120,
        secureONPassword: [UInt8]? = nil
    ) async throws -> WakeOnLANResult {
        let normalized = try Self.normalizeMACAddress(macAddress)
        let packet = try Self.buildMagicPacket(macAddress: macAddress, secureONPassword: secureONPassword)
        let sendCount = max(1, min(10, repeatCount))
        let delayNs = UInt64(max(0, min(2000, intervalMilliseconds))) * 1_000_000

        for i in 0..<sendCount {
            try Task.checkCancellation()
            try await sendUDPPacket(packet, to: broadcastAddress, port: port)
            if i + 1 < sendCount && delayNs > 0 {
                try await Task.sleep(nanoseconds: delayNs)
            }
        }

        return WakeOnLANResult(
            normalizedMAC: normalized,
            broadcastAddress: broadcastAddress,
            port: port,
            packetsSent: sendCount,
            packetByteLength: packet.count
        )
    }

    private func sendUDPPacket(_ packet: Data, to address: String, port: UInt16) async throws {
        #if canImport(Darwin)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.ioQueue.async {
                var sin = sockaddr_in()
                sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                sin.sin_family = sa_family_t(AF_INET)
                sin.sin_port = port.bigEndian

                let ptonOK = address.withCString { cstr in
                    Darwin.inet_pton(AF_INET, cstr, &sin.sin_addr)
                }
                guard ptonOK == 1 else {
                    continuation.resume(throwing: WakeOnLANError.invalidBroadcastAddress(address))
                    return
                }

                let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
                guard fd >= 0 else {
                    continuation.resume(throwing: WakeOnLANError.socketCreationFailed(errno))
                    return
                }
                defer { Darwin.close(fd) }

                var broadcastEnable: Int32 = 1
                let optRes = Darwin.setsockopt(
                    fd,
                    SOL_SOCKET,
                    SO_BROADCAST,
                    &broadcastEnable,
                    socklen_t(MemoryLayout<Int32>.size)
                )
                guard optRes == 0 else {
                    continuation.resume(throwing: WakeOnLANError.socketOptionFailed(errno))
                    return
                }

                let sentBytes: Int = packet.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.baseAddress else { return -1 }
                    return withUnsafePointer(to: &sin) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            Darwin.sendto(fd, base, packet.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if sentBytes != packet.count {
                    continuation.resume(throwing: WakeOnLANError.sendFailed(errno))
                } else {
                    continuation.resume()
                }
            }
        }
        #else
        throw WakeOnLANError.unsupportedPlatform
        #endif
    }
}

// MARK: - N034: LANServiceURIGenerator (Validated SMB/FTP/WebDAV/fnOS/NFS URI Builder)

/// Supported LAN/NAS service protocol schemes (N034).
public enum LANServiceScheme: String, Codable, CaseIterable, Hashable, Sendable {
    case smb = "smb"
    case ftp = "ftp"
    case ftps = "ftps"
    case sftp = "sftp"
    case webdav = "dav"
    case webdavs = "davs"
    case webdavHTTP = "http"
    case webdavHTTPS = "https"
    case nfs = "nfs"
    case fnosHTTP = "fnos-http"
    case fnosHTTPS = "fnos-https"

    public var uriScheme: String {
        switch self {
        case .fnosHTTP: return "http"
        case .fnosHTTPS: return "https"
        default: return rawValue
        }
    }

    public var defaultPort: Int {
        switch self {
        case .smb: return 445
        case .ftp: return 21
        case .ftps: return 990
        case .sftp: return 22
        case .webdav, .webdavHTTP: return 80
        case .webdavs, .webdavHTTPS: return 443
        case .nfs: return 2049
        case .fnosHTTP: return 5666
        case .fnosHTTPS: return 5667
        }
    }

    public var usesTLS: Bool {
        switch self {
        case .ftps, .sftp, .webdavs, .webdavHTTPS, .fnosHTTPS: return true
        default: return false
        }
    }
}

/// Validation errors returned by `LANServiceURIGenerator` (N034).
public enum LANServiceURIError: Error, LocalizedError, Equatable, Sendable {
    case invalidHost(String)
    case invalidPort(Int)
    case unsafeCharacters
    case invalidPathTraversal
    case unsupportedScheme(String)
    case malformedURI

    public var errorDescription: String? {
        switch self {
        case .invalidHost(let h): return "主机名或 IP 无效: \(h)"
        case .invalidPort(let p): return "端口超出有效范围 (1-65535): \(p)"
        case .unsafeCharacters: return "连接参数包含非法控制字符"
        case .invalidPathTraversal: return "路径不能包含 .. 越界跳转"
        case .unsupportedScheme(let s): return "不支持的协议: \(s)"
        case .malformedURI: return "无法生成有效的连接地址"
        }
    }
}

/// Structured, validated LAN/NAS service endpoint specification (N034).
public struct LANServiceEndpoint: Codable, Hashable, Sendable {
    public let scheme: LANServiceScheme
    public let host: String
    public let port: Int?
    public let username: String?
    public let password: String?
    public let shareOrPath: String?

    public var effectivePort: Int {
        port ?? scheme.defaultPort
    }

    public init(
        scheme: LANServiceScheme,
        host: String,
        port: Int? = nil,
        username: String? = nil,
        password: String? = nil,
        shareOrPath: String? = nil
    ) {
        self.scheme = scheme
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.shareOrPath = shareOrPath
    }
}

/// Validated SMB, FTP, SFTP, WebDAV, NFS, and fnOS connection URI builder, parser, and validator (N034).
public enum LANServiceURIGenerator {
    /// Validates `endpoint` and builds a canonical RFC 3986 URI (including credentials if provided).
    public static func buildURI(for endpoint: LANServiceEndpoint, includeCredentials: Bool = true) throws -> URL {
        let cleanHost = try validateAndNormalizeHost(endpoint.host)
        if let port = endpoint.port, !(1...65535).contains(port) {
            throw LANServiceURIError.invalidPort(port)
        }
        if let user = endpoint.username, containsControlCharacters(user) {
            throw LANServiceURIError.unsafeCharacters
        }
        if let pass = endpoint.password, containsControlCharacters(pass) {
            throw LANServiceURIError.unsafeCharacters
        }

        let normalizedPath = try sanitizePath(endpoint.shareOrPath)

        var comps: URLComponents
        if cleanHost.contains(":") {
            guard let ipv6Comps = URLComponents(string: "\(endpoint.scheme.uriScheme)://[\(cleanHost)]") else {
                throw LANServiceURIError.invalidHost(endpoint.host)
            }
            comps = ipv6Comps
        } else {
            comps = URLComponents()
            comps.scheme = endpoint.scheme.uriScheme
            comps.host = cleanHost
        }
        if let port = endpoint.port, port != endpoint.scheme.defaultPort || endpoint.scheme == .fnosHTTP || endpoint.scheme == .fnosHTTPS {
            comps.port = port
        } else if endpoint.scheme == .fnosHTTP || endpoint.scheme == .fnosHTTPS {
            comps.port = endpoint.scheme.defaultPort
        }
        if includeCredentials, let user = endpoint.username, !user.isEmpty {
            comps.user = user
            if let pass = endpoint.password, !pass.isEmpty {
                comps.password = pass
            }
        }
        if !normalizedPath.isEmpty {
            comps.path = "/" + normalizedPath
        }
        guard let url = comps.url else {
            throw LANServiceURIError.malformedURI
        }
        return url
    }

    /// Builds a secret-redacted display URI safe for logs and UI subtitles.
    public static func redactedURIString(for endpoint: LANServiceEndpoint) throws -> String {
        let url = try buildURI(for: endpoint, includeCredentials: false)
        return url.absoluteString
    }

    /// Parses and validates an existing SMB/FTP/SFTP/WebDAV/NFS/fnOS URI string into `LANServiceEndpoint`.
    public static func parseAndValidate(_ rawURI: String) throws -> LANServiceEndpoint {
        let trimmed = rawURI.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsControlCharacters(trimmed) else {
            throw LANServiceURIError.unsafeCharacters
        }
        guard let comps = URLComponents(string: trimmed),
              let rawScheme = comps.scheme?.lowercased(),
              let rawHost = comps.host, !rawHost.isEmpty else {
            throw LANServiceURIError.malformedURI
        }

        let scheme: LANServiceScheme
        switch rawScheme {
        case "smb": scheme = .smb
        case "ftp": scheme = .ftp
        case "ftps": scheme = .ftps
        case "sftp": scheme = .sftp
        case "dav", "webdav": scheme = .webdav
        case "davs", "webdavs": scheme = .webdavs
        case "nfs": scheme = .nfs
        case "http":
            scheme = (comps.port == 5666) ? .fnosHTTP : .webdavHTTP
        case "https":
            scheme = (comps.port == 5667) ? .fnosHTTPS : .webdavHTTPS
        default:
            throw LANServiceURIError.unsupportedScheme(rawScheme)
        }

        let host = try validateAndNormalizeHost(rawHost)
        if let port = comps.port, !(1...65535).contains(port) {
            throw LANServiceURIError.invalidPort(port)
        }
        let path = try sanitizePath(comps.path)
        return LANServiceEndpoint(
            scheme: scheme,
            host: host,
            port: comps.port,
            username: comps.user,
            password: comps.password,
            shareOrPath: path.isEmpty ? nil : path
        )
    }

    private static func validateAndNormalizeHost(_ rawHost: String) throws -> String {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, !containsControlCharacters(host) else {
            throw LANServiceURIError.invalidHost(rawHost)
        }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty,
              !host.contains("/"),
              !host.contains("\\"),
              !host.contains("@"),
              !host.contains(" "),
              host.count <= 253 else {
            throw LANServiceURIError.invalidHost(rawHost)
        }
        return host
    }

    private static func sanitizePath(_ rawPath: String?) throws -> String {
        guard let rawPath else { return "" }
        guard !containsControlCharacters(rawPath) else {
            throw LANServiceURIError.unsafeCharacters
        }
        let replaced = rawPath.replacingOccurrences(of: "\\", with: "/")
        var segments: [String] = []
        for seg in replaced.split(separator: "/", omittingEmptySubsequences: true) {
            if seg == ".." {
                throw LANServiceURIError.invalidPathTraversal
            }
            if seg == "." { continue }
            segments.append(String(seg))
        }
        return segments.joined(separator: "/")
    }

    private static func containsControlCharacters(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }
}

// MARK: - N035: fnOS Transcode Quality Profile Selector

/// Video transcoding / direct-play quality profile for fnOS playback requests (N035).
public struct FnOSTranscodeProfile: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let displayName: String
    public let isDirectPlay: Bool
    public let maxWidth: Int?
    public let maxHeight: Int?
    public let maxVideoBitrateKbps: Int?
    public let preferredVideoCodec: String?
    public let enableHDRToneMapping: Bool

    public var cacheKey: String {
        if isDirectPlay { return "direct" }
        return "\(id)-\(maxWidth ?? 0)x\(maxHeight ?? 0)-\(maxVideoBitrateKbps ?? 0)-\(preferredVideoCodec ?? "auto")-tm\(enableHDRToneMapping ? 1 : 0)"
    }

    public init(
        id: String,
        displayName: String,
        isDirectPlay: Bool,
        maxWidth: Int? = nil,
        maxHeight: Int? = nil,
        maxVideoBitrateKbps: Int? = nil,
        preferredVideoCodec: String? = nil,
        enableHDRToneMapping: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.isDirectPlay = isDirectPlay
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.maxVideoBitrateKbps = maxVideoBitrateKbps
        self.preferredVideoCodec = preferredVideoCodec
        self.enableHDRToneMapping = enableHDRToneMapping
    }

    public static let directPlay = FnOSTranscodeProfile(
        id: "direct",
        displayName: "原画直连",
        isDirectPlay: true
    )

    public static let uhd4kHigh = FnOSTranscodeProfile(
        id: "4k-high",
        displayName: "4K 高码率 (40 Mbps)",
        isDirectPlay: false,
        maxWidth: 3840,
        maxHeight: 2160,
        maxVideoBitrateKbps: 40_000,
        preferredVideoCodec: "hevc"
    )

    public static let fhd1080pHigh = FnOSTranscodeProfile(
        id: "1080p-high",
        displayName: "1080P 高清 (12 Mbps)",
        isDirectPlay: false,
        maxWidth: 1920,
        maxHeight: 1080,
        maxVideoBitrateKbps: 12_000,
        preferredVideoCodec: "hevc"
    )

    public static let fhd1080pBalanced = FnOSTranscodeProfile(
        id: "1080p-balanced",
        displayName: "1080P 省流 (6 Mbps)",
        isDirectPlay: false,
        maxWidth: 1920,
        maxHeight: 1080,
        maxVideoBitrateKbps: 6_000,
        preferredVideoCodec: "h264",
        enableHDRToneMapping: true
    )

    public static let hd720p = FnOSTranscodeProfile(
        id: "720p",
        displayName: "720P 标清 (3 Mbps)",
        isDirectPlay: false,
        maxWidth: 1280,
        maxHeight: 720,
        maxVideoBitrateKbps: 3_000,
        preferredVideoCodec: "h264",
        enableHDRToneMapping: true
    )

    public static let sd480p = FnOSTranscodeProfile(
        id: "480p",
        displayName: "480P 极速 (1.2 Mbps)",
        isDirectPlay: false,
        maxWidth: 854,
        maxHeight: 480,
        maxVideoBitrateKbps: 1_200,
        preferredVideoCodec: "h264",
        enableHDRToneMapping: true
    )

    public static let presets: [FnOSTranscodeProfile] = [
        .directPlay, .uhd4kHigh, .fhd1080pHigh, .fhd1080pBalanced, .hd720p, .sd480p
    ]

    public func requestParameters() -> [String: Any] {
        guard !isDirectPlay else { return ["transcode": false] }
        var params: [String: Any] = [
            "transcode": true,
            "hdr_tonemap": enableHDRToneMapping
        ]
        if let maxWidth { params["max_width"] = maxWidth }
        if let maxHeight { params["max_height"] = maxHeight }
        if let maxVideoBitrateKbps { params["video_bitrate"] = maxVideoBitrateKbps * 1000 }
        if let preferredVideoCodec { params["video_codec"] = preferredVideoCodec }
        return params
    }

    public func queryItems() -> [URLQueryItem] {
        guard !isDirectPlay else { return [] }
        var items: [URLQueryItem] = [URLQueryItem(name: "transcode", value: "1")]
        if let maxHeight { items.append(URLQueryItem(name: "max_height", value: String(maxHeight))) }
        if let maxVideoBitrateKbps { items.append(URLQueryItem(name: "bitrate", value: String(maxVideoBitrateKbps * 1000))) }
        if let preferredVideoCodec { items.append(URLQueryItem(name: "codec", value: preferredVideoCodec)) }
        if enableHDRToneMapping { items.append(URLQueryItem(name: "tonemap", value: "1")) }
        return items
    }
}

/// Automatically picks an optimal fnOS playback/transcode profile given network bandwidth and client capabilities (N035).
public enum FnOSTranscodeProfileSelector {
    public static func recommend(
        availableBandwidthMbps: Double,
        isLocalLAN: Bool,
        sourceHeight: Int? = nil,
        clientSupportsHDR: Bool = true
    ) -> FnOSTranscodeProfile {
        if isLocalLAN && availableBandwidthMbps >= 50.0 {
            return .directPlay
        }
        if availableBandwidthMbps >= 45.0 && (sourceHeight ?? 2160) >= 2160 && clientSupportsHDR {
            return .uhd4kHigh
        }
        if availableBandwidthMbps >= 15.0 {
            return clientSupportsHDR ? .fhd1080pHigh : .fhd1080pBalanced
        }
        if availableBandwidthMbps >= 7.0 {
            return .fhd1080pBalanced
        }
        if availableBandwidthMbps >= 3.5 {
            return .hd720p
        }
        return .sd480p
    }
}

// MARK: - N036: fnOS Collection & Playlist Manager

/// Represents an fnOS collection or user playlist (N036).
public struct FnOSPlaylist: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public var overview: String?
    public var itemGUIDs: [String]
    public var serverID: String?
    public var updatedAt: Date

    public init(
        id: String,
        title: String,
        overview: String? = nil,
        itemGUIDs: [String] = [],
        serverID: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.overview = overview
        self.itemGUIDs = itemGUIDs
        self.serverID = serverID
        self.updatedAt = updatedAt
    }
}

/// Manages fnOS collections and playlists with local cache synchronization (N036).
public actor FnOSCollectionManager {
    private let client: FnOSClient
    private var cachedByServer: [String: [FnOSPlaylist]] = [:]

    public init(client: FnOSClient = FnOSClient()) {
        self.client = client
    }

    public func listCollections(
        baseURL: URL,
        token: String,
        serverID: String? = nil,
        forceRefresh: Bool = false
    ) async throws -> [FnOSPlaylist] {
        let key = serverID ?? baseURL.absoluteString
        if !forceRefresh, let cached = cachedByServer[key] {
            return cached
        }
        let data = try await client.performAuthorizedDataRequest(
            baseURL: baseURL,
            token: token,
            method: "GET",
            path: "v/api/v1/collection/list",
            allowRetry: true
        )
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let payload = (json["data"] as? [String: Any]) ?? json
        let rawList = (payload["list"] as? [[String: Any]]) ?? []
        let parsed: [FnOSPlaylist] = rawList.compactMap { item in
            guard let id = FnOSClient.parseString(item["guid"] ?? item["id"]),
                  let title = (item["title"] as? String) ?? (item["name"] as? String),
                  !id.isEmpty, !title.isEmpty else {
                return nil
            }
            let guids = (item["item_guids"] as? [String]) ?? (item["items"] as? [String]) ?? []
            return FnOSPlaylist(
                id: id,
                title: title,
                overview: item["overview"] as? String,
                itemGUIDs: guids,
                serverID: serverID
            )
        }
        cachedByServer[key] = parsed
        return parsed
    }

    public func createCollection(
        baseURL: URL,
        token: String,
        title: String,
        overview: String? = nil,
        initialItemGUIDs: [String] = [],
        serverID: String? = nil
    ) async throws -> FnOSPlaylist {
        var body: [String: Any] = [
            "title": title,
            "item_guids": initialItemGUIDs
        ]
        if let overview { body["overview"] = overview }
        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let data = try await client.performAuthorizedDataRequest(
            baseURL: baseURL,
            token: token,
            method: "POST",
            path: "v/api/v1/collection/create",
            bodyData: bodyData,
            allowRetry: false
        )
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let payload = (json["data"] as? [String: Any]) ?? json
        let newID = FnOSClient.parseString(payload["guid"] ?? payload["id"]) ?? UUID().uuidString
        let playlist = FnOSPlaylist(
            id: newID,
            title: title,
            overview: overview,
            itemGUIDs: initialItemGUIDs,
            serverID: serverID
        )
        let key = serverID ?? baseURL.absoluteString
        cachedByServer[key, default: []].append(playlist)
        return playlist
    }

    public func addItems(
        _ itemGUIDs: [String],
        toCollectionID collectionID: String,
        baseURL: URL,
        token: String,
        serverID: String? = nil
    ) async throws {
        guard !itemGUIDs.isEmpty else { return }
        let bodyData = try JSONSerialization.data(withJSONObject: ["collection_guid": collectionID, "item_guids": itemGUIDs])
        _ = try await client.performAuthorizedDataRequest(
            baseURL: baseURL,
            token: token,
            method: "POST",
            path: "v/api/v1/collection/items/add",
            bodyData: bodyData,
            allowRetry: true
        )
        let key = serverID ?? baseURL.absoluteString
        if var list = cachedByServer[key], let idx = list.firstIndex(where: { $0.id == collectionID }) {
            let existing = Set(list[idx].itemGUIDs)
            for g in itemGUIDs where !existing.contains(g) {
                list[idx].itemGUIDs.append(g)
            }
            list[idx].updatedAt = Date()
            cachedByServer[key] = list
        }
    }

    public func removeItems(
        _ itemGUIDs: [String],
        fromCollectionID collectionID: String,
        baseURL: URL,
        token: String,
        serverID: String? = nil
    ) async throws {
        guard !itemGUIDs.isEmpty else { return }
        let bodyData = try JSONSerialization.data(withJSONObject: ["collection_guid": collectionID, "item_guids": itemGUIDs])
        _ = try await client.performAuthorizedDataRequest(
            baseURL: baseURL,
            token: token,
            method: "POST",
            path: "v/api/v1/collection/items/remove",
            bodyData: bodyData,
            allowRetry: true
        )
        let key = serverID ?? baseURL.absoluteString
        let removalSet = Set(itemGUIDs)
        if var list = cachedByServer[key], let idx = list.firstIndex(where: { $0.id == collectionID }) {
            list[idx].itemGUIDs.removeAll { removalSet.contains($0) }
            list[idx].updatedAt = Date()
            cachedByServer[key] = list
        }
    }

    public func deleteCollection(
        collectionID: String,
        baseURL: URL,
        token: String,
        serverID: String? = nil
    ) async throws {
        let bodyData = try JSONSerialization.data(withJSONObject: ["collection_guid": collectionID])
        _ = try await client.performAuthorizedDataRequest(
            baseURL: baseURL,
            token: token,
            method: "POST",
            path: "v/api/v1/collection/delete",
            bodyData: bodyData,
            allowRetry: true
        )
        let key = serverID ?? baseURL.absoluteString
        cachedByServer[key]?.removeAll { $0.id == collectionID }
    }

    public func invalidateCache(serverID: String? = nil) {
        if let serverID {
            cachedByServer.removeValue(forKey: serverID)
        } else {
            cachedByServer.removeAll()
        }
    }
}

// MARK: - N037: Bidirectional Watch-Progress Sync Queue

/// Conflict resolution policy when reconciling local vs remote fnOS watch progress (N037).
public enum FnOSProgressConflictPolicy: String, Codable, Hashable, Sendable {
    case latestTimestamp
    case furthestPosition
    case preferRemote
    case preferLocal
}

/// Pending or reconciled watch-progress record (N037).
public struct FnOSWatchProgressRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: String { "\(serverID)::\(itemGUID)" }
    public let serverID: String
    public let itemGUID: String
    public var positionSeconds: TimeInterval
    public var durationSeconds: TimeInterval
    public var updatedAt: Date
    public var attemptCount: Int

    public init(
        serverID: String,
        itemGUID: String,
        positionSeconds: TimeInterval,
        durationSeconds: TimeInterval,
        updatedAt: Date = Date(),
        attemptCount: Int = 0
    ) {
        self.serverID = serverID
        self.itemGUID = itemGUID
        self.positionSeconds = max(0, positionSeconds.isFinite ? positionSeconds : 0)
        self.durationSeconds = max(0, durationSeconds.isFinite ? durationSeconds : 0)
        self.updatedAt = updatedAt
        self.attemptCount = attemptCount
    }
}

/// Summary emitted after flushing the bidirectional watch-progress sync queue (N037).
public struct FnOSProgressSyncSummary: Hashable, Sendable {
    public let pushedCount: Int
    public let failedCount: Int
    public let remainingCount: Int
    public let reconciledRemoteCount: Int

    public init(pushedCount: Int, failedCount: Int, remainingCount: Int, reconciledRemoteCount: Int) {
        self.pushedCount = pushedCount
        self.failedCount = failedCount
        self.remainingCount = remainingCount
        self.reconciledRemoteCount = reconciledRemoteCount
    }
}

private final class FnOSSyncDefaultsBox: @unchecked Sendable {
    let defaults: UserDefaults
    init(_ defaults: UserDefaults) { self.defaults = defaults }
}

/// Persistent, coalescing bidirectional watch-progress sync queue for fnOS servers (N037).
public actor FnOSWatchProgressSyncQueue {
    public static let shared = FnOSWatchProgressSyncQueue()

    private let defaultsBox: FnOSSyncDefaultsBox
    private let storageKey = "plozz.fnos.progressSyncQueue.v1"
    private let client: FnOSClient
    private let accountStore: FnOSAccountStore
    private var pendingByID: [String: FnOSWatchProgressRecord] = [:]

    public init(
        defaults: UserDefaults = .standard,
        client: FnOSClient = FnOSClient(),
        accountStore: FnOSAccountStore = .shared
    ) {
        self.defaultsBox = FnOSSyncDefaultsBox(defaults)
        self.client = client
        self.accountStore = accountStore
        if let data = defaults.data(forKey: "plozz.fnos.progressSyncQueue.v1"),
           let decoded = try? JSONDecoder().decode([FnOSWatchProgressRecord].self, from: data) {
            var map: [String: FnOSWatchProgressRecord] = [:]
            for rec in decoded { map[rec.id] = rec }
            self.pendingByID = map
        }
    }

    /// Enqueues or coalesces a local playback position update so rapid ticks produce a single latest push.
    public func enqueueLocalProgress(
        serverID: String,
        itemGUID: String,
        positionSeconds: TimeInterval,
        durationSeconds: TimeInterval,
        updatedAt: Date = Date()
    ) {
        let record = FnOSWatchProgressRecord(
            serverID: serverID,
            itemGUID: itemGUID,
            positionSeconds: positionSeconds,
            durationSeconds: durationSeconds,
            updatedAt: updatedAt,
            attemptCount: 0
        )
        pendingByID[record.id] = record
        persist()
    }

    public func pendingRecords() -> [FnOSWatchProgressRecord] {
        pendingByID.values.sorted { $0.updatedAt < $1.updatedAt }
    }

    /// Pushes all queued local updates to their respective fnOS servers, retaining only transient failures for retry.
    public func flushPending(maxRetryAttempts: Int = 5) async -> FnOSProgressSyncSummary {
        let snapshot = pendingRecords()
        var pushed = 0
        var failed = 0

        for var record in snapshot {
            guard let account = await accountStore.account(id: record.serverID),
                  let token = await accountStore.token(for: record.serverID) else {
                // Account removed; drop orphan record.
                pendingByID.removeValue(forKey: record.id)
                continue
            }
            do {
                try await client.reportProgressStrict(
                    baseURL: account.baseURL,
                    token: token,
                    itemGUID: record.itemGUID,
                    positionSeconds: record.positionSeconds,
                    durationSeconds: record.durationSeconds
                )
                // Only remove if no newer local update arrived while pushing.
                if pendingByID[record.id]?.updatedAt == record.updatedAt {
                    pendingByID.removeValue(forKey: record.id)
                }
                pushed += 1
            } catch {
                failed += 1
                record.attemptCount += 1
                // Guard both retry-exhausted removal and write-back by updatedAt so newer progress arriving during await is never deleted (fixes FNOS-02).
                if pendingByID[record.id]?.updatedAt == record.updatedAt {
                    if record.attemptCount >= maxRetryAttempts {
                        pendingByID.removeValue(forKey: record.id)
                    } else {
                        pendingByID[record.id] = record
                    }
                }
            }
        }
        persist()
        return FnOSProgressSyncSummary(
            pushedCount: pushed,
            failedCount: failed,
            remainingCount: pendingByID.count,
            reconciledRemoteCount: 0
        )
    }

    /// Pulls continue-watching progress from fnOS and reconciles with local records according to `policy`.
    public func pullAndReconcile(
        serverID: String,
        localProgressByGUID: [String: FnOSWatchProgressRecord],
        policy: FnOSProgressConflictPolicy = .latestTimestamp
    ) async throws -> [String: FnOSWatchProgressRecord] {
        guard let account = await accountStore.account(id: serverID),
              let token = await accountStore.token(for: serverID) else {
            throw FnOSError.authenticationFailed
        }
        let remoteItems = try await client.fetchContinueWatching(
            baseURL: account.baseURL,
            token: token,
            serverID: serverID
        )
        var resolved = localProgressByGUID
        for item in remoteItems {
            guard let remotePos = item.resumeSeconds else { continue }
            let remoteRec = FnOSWatchProgressRecord(
                serverID: serverID,
                itemGUID: item.id,
                positionSeconds: remotePos,
                durationSeconds: item.durationSeconds ?? 0,
                updatedAt: Date()
            )
            if let localRec = localProgressByGUID[item.id] {
                resolved[item.id] = Self.reconcile(local: localRec, remote: remoteRec, policy: policy)
            } else {
                resolved[item.id] = remoteRec
            }
        }
        return resolved
    }

    /// Deterministic conflict resolver between a local and remote progress record.
    public static func reconcile(
        local: FnOSWatchProgressRecord,
        remote: FnOSWatchProgressRecord,
        policy: FnOSProgressConflictPolicy
    ) -> FnOSWatchProgressRecord {
        switch policy {
        case .preferLocal:
            return local
        case .preferRemote:
            return remote
        case .furthestPosition:
            return local.positionSeconds >= remote.positionSeconds ? local : remote
        case .latestTimestamp:
            return local.updatedAt >= remote.updatedAt ? local : remote
        }
    }

    private func persist() {
        let list = Array(pendingByID.values)
        if let data = try? JSONEncoder().encode(list) {
            defaultsBox.defaults.set(data, forKey: storageKey)
        }
    }
}
