import Foundation
import MediaTransportCore

// MARK: - Mutable Cloud Backend Protocol

/// Optional file-management capability implemented by cloud backends that support remote mutations
/// (folder creation, rename, move, delete).
public protocol CloudDriveMutableBackendClient: CloudDriveBackendClient {
    func createFolder(
        name: String,
        parentRelativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> RemoteFileEntry

    func renameFile(
        relativePath: String,
        newName: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> RemoteFileEntry

    @discardableResult
    func moveFiles(
        relativePaths: [String],
        destinationFolderPath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> String?

    @discardableResult
    func deleteFiles(
        relativePaths: [String],
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> String?
}

// MARK: - Quark Pan Domain Models

/// Quark Pan (夸克网盘) membership / speed-tier classification.
public enum QuarkPanVIPTier: String, Codable, Hashable, Sendable {
    case free = "NORMAL"
    case vip = "VIP"
    case svip = "SVIP"
    case superSvip = "SUPER_SVIP"

    public var displayName: String {
        switch self {
        case .free: return "普通用户"
        case .vip: return "夸克会员 (VIP)"
        case .svip: return "夸克超级会员 (SVIP)"
        case .superSvip: return "夸克尊享会员 (SVIP+)"
        }
    }

    public var recommendedChunkBytes: Int {
        switch self {
        case .free: return 512 * 1024
        case .vip: return 2 * 1024 * 1024
        case .svip, .superSvip: return 4 * 1024 * 1024
        }
    }

    public var recommendedParallelPrefetch: Int {
        switch self {
        case .free: return 1
        case .vip: return 2
        case .svip, .superSvip: return 4
        }
    }
}

/// Account profile, quota, growth capacity, and SVIP status from Quark Pan.
public struct QuarkPanMemberInfo: Codable, Hashable, Sendable {
    public let nickname: String?
    public let avatarURL: URL?
    public let vipTier: QuarkPanVIPTier
    public let totalCapacityBytes: Int64
    public let usedCapacityBytes: Int64
    public let freeCapacityBytes: Int64
    public let growthCapacityBytes: Int64
    public let isVIP: Bool
    public let vipExpiresAt: Date?

    public init(
        nickname: String? = nil,
        avatarURL: URL? = nil,
        vipTier: QuarkPanVIPTier = .free,
        totalCapacityBytes: Int64 = 0,
        usedCapacityBytes: Int64 = 0,
        freeCapacityBytes: Int64? = nil,
        growthCapacityBytes: Int64 = 0,
        isVIP: Bool = false,
        vipExpiresAt: Date? = nil
    ) {
        self.nickname = nickname
        self.avatarURL = avatarURL
        self.vipTier = vipTier
        self.totalCapacityBytes = max(0, totalCapacityBytes)
        self.usedCapacityBytes = max(0, usedCapacityBytes)
        self.freeCapacityBytes = max(0, freeCapacityBytes ?? (totalCapacityBytes - usedCapacityBytes))
        self.growthCapacityBytes = max(0, growthCapacityBytes)
        self.isVIP = isVIP
        self.vipExpiresAt = vipExpiresAt
    }

    public var usedRatio: Double {
        guard totalCapacityBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedCapacityBytes) / Double(totalCapacityBytes)))
    }

    public func toQuotaInfo(accountID: String? = nil) -> CloudDriveQuotaInfo {
        CloudDriveQuotaInfo(
            provider: .quarkPan,
            accountID: accountID,
            totalBytes: totalCapacityBytes,
            usedBytes: usedCapacityBytes,
            freeBytes: freeCapacityBytes,
            vipLabel: vipTier.displayName,
            isExpired: vipExpiresAt.map { $0 < Date() } ?? false,
            userName: nickname
        )
    }
}

/// Item residing in the Quark Pan recycle bin.
public struct QuarkPanRecycleBinEntry: Codable, Hashable, Identifiable, Sendable {
    public let recordID: String
    public let fileID: String
    public let fileName: String
    public let isDirectory: Bool
    public let sizeBytes: Int64
    public let deletedAt: Date?
    public let remainingDays: Int?

    public var id: String { recordID }

    public init(
        recordID: String,
        fileID: String,
        fileName: String,
        isDirectory: Bool,
        sizeBytes: Int64,
        deletedAt: Date? = nil,
        remainingDays: Int? = nil
    ) {
        self.recordID = recordID
        self.fileID = fileID
        self.fileName = fileName
        self.isDirectory = isDirectory
        self.sizeBytes = max(0, sizeBytes)
        self.deletedAt = deletedAt
        self.remainingDays = remainingDays
    }
}

/// Asynchronous Quark Pan background task status returned by `/1/clouddrive/task`.
public struct QuarkPanTaskStatus: Codable, Hashable, Sendable {
    public let taskID: String
    public let statusCode: Int
    public let finished: Bool
    public let message: String?
    public let affectedCount: Int
    public let savedFileIDs: [String]

    public init(
        taskID: String,
        statusCode: Int,
        finished: Bool,
        message: String? = nil,
        affectedCount: Int = 0,
        savedFileIDs: [String] = []
    ) {
        self.taskID = taskID
        self.statusCode = statusCode
        self.finished = finished
        self.message = message
        self.affectedCount = affectedCount
        self.savedFileIDs = savedFileIDs
    }
}

/// Parsed Quark Pan share link payload (`https://pan.quark.cn/s/<pwd_id>` + optional passcode).
public struct QuarkPanParsedShare: Codable, Hashable, Sendable {
    public let pwdID: String
    public let passcode: String?
    public let normalizedURL: URL

    public init(pwdID: String, passcode: String? = nil, normalizedURL: URL) {
        self.pwdID = pwdID
        self.passcode = passcode
        self.normalizedURL = normalizedURL
    }
}

/// Authenticated Quark Pan share session holding the `stoken` needed to browse and save shared files.
public struct QuarkPanShareSession: Codable, Hashable, Sendable {
    public let pwdID: String
    public let stoken: String
    public let title: String?
    public let subscribed: Bool

    public init(pwdID: String, stoken: String, title: String? = nil, subscribed: Bool = false) {
        self.pwdID = pwdID
        self.stoken = stoken
        self.title = title
        self.subscribed = subscribed
    }
}

/// File or folder entry inside a Quark Pan share link.
public struct QuarkPanShareFileItem: Codable, Hashable, Identifiable, Sendable {
    public let fid: String
    public let shareFIDToken: String
    public let fileName: String
    public let isDirectory: Bool
    public let sizeBytes: Int64
    public let updatedAt: Date?

    public var id: String { fid }

    public init(
        fid: String,
        shareFIDToken: String,
        fileName: String,
        isDirectory: Bool,
        sizeBytes: Int64,
        updatedAt: Date? = nil
    ) {
        self.fid = fid
        self.shareFIDToken = shareFIDToken
        self.fileName = fileName
        self.isDirectory = isDirectory
        self.sizeBytes = max(0, sizeBytes)
        self.updatedAt = updatedAt
    }
}

/// Result of saving shared Quark Pan files into the user's cloud drive.
public struct QuarkPanSaveTaskResult: Codable, Hashable, Sendable {
    public let taskID: String?
    public let completed: Bool
    public let savedCount: Int
    public let destinationFolderID: String
    public let savedFileIDs: [String]
    public let message: String?

    public init(
        taskID: String?,
        completed: Bool,
        savedCount: Int,
        destinationFolderID: String,
        savedFileIDs: [String] = [],
        message: String? = nil
    ) {
        self.taskID = taskID
        self.completed = completed
        self.savedCount = savedCount
        self.destinationFolderID = destinationFolderID
        self.savedFileIDs = savedFileIDs
        self.message = message
    }
}

public struct QuarkPanPlayableStream: Hashable, Sendable {
    public let resolution: String
    public let url: URL
    public let format: String
    public let sizeBytes: Int64
    public let headers: [String: String]

    public init(
        resolution: String,
        url: URL,
        format: String,
        sizeBytes: Int64,
        headers: [String: String] = [:]
    ) {
        self.resolution = resolution
        self.url = url
        self.format = format
        self.sizeBytes = sizeBytes
        self.headers = headers
    }
}

/// Active QR-code login session returned by `QuarkPanQRLoginService.createQRSession()`.
public struct QuarkPanQRSession: Codable, Hashable, Sendable {
    public let token: String
    public let requestID: String
    public let qrCodeURL: URL
    public let createdAt: Date
    public let expiresAt: Date

    public init(
        token: String,
        requestID: String,
        qrCodeURL: URL,
        createdAt: Date = Date(),
        expiresAt: Date = Date().addingTimeInterval(300)
    ) {
        self.token = token
        self.requestID = requestID
        self.qrCodeURL = qrCodeURL
        self.createdAt = createdAt
        self.expiresAt = expiresAt
    }

    public var isExpired: Bool {
        Date() >= expiresAt
    }
}

/// Poll result from `QuarkPanQRLoginService.pollStatus(session:)`.
public enum QuarkPanQRStatus: Hashable, Sendable {
    case pending
    case scanned
    case confirmed(CloudDriveTokens)
    case expired
    case failed(String)
}

/// Caches Quark social file download tokens (`drive-social-api.quark.cn/1/clouddrive/chat/conv/file/acquire_dl_token`)
/// per account fingerprint and `fid` with a 60-second safety margin before expiration (`kownload` pattern).
public actor QuarkSocialTokenCache {
    private struct Entry {
        let token: String
        let expiresAt: Date
    }

    private var entries: [String: Entry] = [:]
    private let expiryMarginSeconds: TimeInterval

    public init(expiryMarginSeconds: TimeInterval = 60) {
        self.expiryMarginSeconds = max(0, expiryMarginSeconds)
    }

    public func cachedToken(
        for fid: String,
        tokens: CloudDriveTokens,
        now: Date = Date()
    ) -> String? {
        let key = "\(CloudDriveCredentialFingerprint.make(for: tokens))|\(fid)"
        guard let entry = entries[key] else { return nil }
        if entry.expiresAt.addingTimeInterval(-expiryMarginSeconds) > now {
            return entry.token
        }
        entries.removeValue(forKey: key)
        return nil
    }

    public func store(
        token: String,
        expiresAt: Date,
        for fid: String,
        tokens: CloudDriveTokens
    ) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let key = "\(CloudDriveCredentialFingerprint.make(for: tokens))|\(fid)"
        entries[key] = Entry(token: trimmed, expiresAt: expiresAt)
    }

    public func invalidate(fid: String? = nil) {
        if let fid {
            entries = entries.filter { !$0.key.hasSuffix("|\(fid)") }
        } else {
            entries.removeAll()
        }
    }
}

// MARK: - Quark Pan Client

/// Full Quark Pan (夸克网盘) backend client (`drive-pc.quark.cn/1/clouddrive/*`).
///
/// Features:
/// - Cookie (`__pus`/`__puus`/`ctoken`) + optional token auth with automatic header normalization.
/// - Member profile, avatar, SVIP tier, and storage/growth capacity inspection.
/// - Paginated folder listing backed by an O(depth) `CloudDriveFolderTrieCache` with O(1) prefix invalidation.
/// - High-speed direct download link resolution (`/1/clouddrive/file/download`) preserving `Cookie`, `Referer`, and `User-Agent`.
/// - Full file management: `createFolder`, `renameFile`, `moveFiles`, `deleteFiles`, `listRecycleBin`, `restoreFromRecycleBin`.
public struct QuarkPanClient: CloudDriveMutableBackendClient, Sendable {
    public let provider: CloudDriveProvider = .quarkPan

    public static let defaultBaseURL = URL(string: "https://drive-pc.quark.cn")!
    public static let defaultReferer = "https://pan.quark.cn/"
    public static let defaultOrigin = "https://pan.quark.cn"
    public static let requiredUserAgent =
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.2.7 Chrome/112.0.5615.165 Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch"

    private static let rootFolderID = "0"
    private static let maxPaginationPages = 200
    private static let defaultPageSize = 100

    private let baseURL: URL
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy
    private let folderTrie: CloudDriveFolderTrieCache
    private let listCoalescer = CloudDriveRequestCoalescer<String, [RemoteFileEntry]>()
    private let resolveCoalescer = CloudDriveRequestCoalescer<String, CloudDriveDownloadDescriptor>()
    private let socialTokenCache: QuarkSocialTokenCache

    public init(
        baseURL: URL = QuarkPanClient.defaultBaseURL,
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default,
        folderTrie: CloudDriveFolderTrieCache = CloudDriveFolderTrieCache(),
        socialTokenCache: QuarkSocialTokenCache = QuarkSocialTokenCache()
    ) {
        self.baseURL = baseURL
        self.session = session
        self.retryPolicy = retryPolicy
        self.folderTrie = folderTrie
        self.socialTokenCache = socialTokenCache
    }

    // MARK: - Account, Cookie Validation, Quota & SVIP

    /// Validates that the supplied Quark Pan cookie/token set is syntactically valid and accepted by the server.
    public func validateCookie(tokens: CloudDriveTokens) async -> Bool {
        guard (try? Self.extractCookieHeader(from: tokens)) != nil else { return false }
        do {
            _ = try await fetchMemberInfo(tokens: tokens)
            return true
        } catch {
            return false
        }
    }

    public func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String? {
        let info = try await fetchMemberInfo(tokens: tokens)
        if let nickname = info.nickname, !nickname.isEmpty {
            return nickname
        }
        // Fallback to pan.quark.cn account info if member endpoint omits nickname.
        let url = URL(string: "https://pan.quark.cn/account/info?fr=pc&platform=pc")!
        if let (json, _) = try? await performGET(url: url, tokens: tokens),
           let data = json["data"] as? [String: Any],
           let name = (data["nickname"] as? String) ?? (data["mobilekps"] as? String),
           !name.isEmpty {
            return name
        }
        return nil
    }

    /// Fetches Quark Pan nickname, avatar, SVIP tier, total/used/free storage, and growth capacity in parallel.
    public func fetchMemberInfo(tokens: CloudDriveTokens) async throws -> QuarkPanMemberInfo {
        let memberURL = try buildDriveURL(
            path: "/1/clouddrive/member",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc"),
                URLQueryItem(name: "uc_param_str", value: ""),
                URLQueryItem(name: "fetch_subscribe", value: "true"),
                URLQueryItem(name: "_ch", value: "home"),
                URLQueryItem(name: "fetch_identity", value: "true")
            ]
        )
        let growthURL = try buildDriveURL(
            path: "/1/clouddrive/capacity/growth/info",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc")
            ]
        )

        async let memberDataTask = performGETData(url: memberURL, tokens: tokens)
        async let growthDataTask: Data? = try? await performGETData(url: growthURL, tokens: tokens)

        let memberData = try await memberDataTask
        guard let memberJSON = try? JSONSerialization.jsonObject(with: memberData) as? [String: Any] else {
            throw MediaTransportError.protocolViolation(reason: "invalid JSON from Quark Pan")
        }
        try Self.checkQuarkResponse(memberJSON)
        let growthData = await growthDataTask
        let growthJSON = growthData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }

        let data = (memberJSON["data"] as? [String: Any]) ?? memberJSON
        let nickname = (data["nickname"] as? String)
            ?? ((data["user"] as? [String: Any])?["nickname"] as? String)
        let avatarStr = (data["avatar_uri"] as? String) ?? (data["avatar"] as? String)
        let avatarURL = avatarStr.flatMap { URL(string: $0) }

        let totalCapacity = (data["total_capacity"] as? NSNumber)?.int64Value ?? 0
        let usedCapacity = (data["use_capacity"] as? NSNumber)?.int64Value ?? 0
        let memberTypeRaw = ((data["member_type"] as? String) ?? "NORMAL").uppercased()
        let vipTier = QuarkPanVIPTier(rawValue: memberTypeRaw)
            ?? (memberTypeRaw.contains("SUPER") ? .superSvip : (memberTypeRaw.contains("SVIP") ? .svip : (memberTypeRaw.contains("VIP") ? .vip : .free)))

        let isVIP = vipTier != .free || ((data["is_vip"] as? Bool) == true)
        let expMs = (data["exp_at"] as? NSNumber)?.doubleValue
        let vipExpiresAt: Date? = expMs.flatMap { ms -> Date? in
            guard ms > 0 else { return nil }
            let seconds = ms > 10_000_000_000 ? ms / 1000.0 : ms
            return Date(timeIntervalSince1970: seconds)
        }

        var growthBytes: Int64 = 0
        if let growthJSON,
           let growthData = growthJSON["data"] as? [String: Any] {
            let capComposition = growthData["cap_composition"] as? [String: Any]
            growthBytes = (growthData["total_capacity"] as? NSNumber)?.int64Value
                ?? (capComposition?["sign_reward"] as? NSNumber)?.int64Value
                ?? 0
        }

        return QuarkPanMemberInfo(
            nickname: nickname,
            avatarURL: avatarURL,
            vipTier: vipTier,
            totalCapacityBytes: totalCapacity,
            usedCapacityBytes: usedCapacity,
            freeCapacityBytes: max(0, totalCapacity - usedCapacity),
            growthCapacityBytes: growthBytes,
            isVIP: isVIP,
            vipExpiresAt: vipExpiresAt
        )
    }

    // MARK: - CloudDriveBackendClient (List, Stat, ResolveDownload)

    public func list(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> [RemoteFileEntry] {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        let flightKey = "\(ns)|\(full)"
        return try await listCoalescer.run(key: flightKey) {
            let folderID = try await self.resolveDirectoryID(
                relativePath: relativePath,
                rootPath: rootPath,
                namespace: ns,
                tokens: tokens
            )
            return try await self.listByFolderID(
                folderID,
                baseRelativePath: relativePath,
                parentAbsolutePath: full,
                namespace: ns,
                tokens: tokens
            )
        }
    }

    public func stat(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> RemoteFileEntry {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return try RemoteFileEntry(relativePath: "root", kind: .directory, stableFileID: Self.rootFolderID)
        }
        let parent = parentRelativePath(of: trimmed)
        let siblings = try await list(relativePath: parent, rootPath: rootPath, tokens: tokens)
        if let match = siblings.first(where: { $0.relativePath == trimmed }) {
            return match
        }
        throw MediaTransportError.transport(code: 404)
    }

    public func resolveDownload(
        relativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        let flightKey = "\(ns)|\(full)"
        return try await resolveCoalescer.run(key: flightKey) {
            let entry = try await self.stat(relativePath: relativePath, rootPath: rootPath, tokens: tokens)
            guard entry.kind == .file, let fid = entry.stableFileID, !fid.isEmpty else {
                throw MediaTransportError.transport(code: 404)
            }
            return try await self.resolveDownloadByFID(
                fid: fid,
                fallbackSize: entry.size ?? 0,
                fallbackETag: entry.strongETag,
                tokens: tokens
            )
        }
    }

    /// Resolves a high-speed direct download link directly from a known Quark Pan `fid`.
    public func resolveDownloadByFID(
        fid: String,
        fallbackSize: Int64 = 0,
        fallbackETag: String? = nil,
        tokens: CloudDriveTokens
    ) async throws -> CloudDriveDownloadDescriptor {
        let url = try buildDriveURL(
            path: "/1/clouddrive/file/download",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc")
            ]
        )
        let body: [String: Any] = ["fids": [fid]]
        let (json, response) = try await performPOST(url: url, jsonBody: body, tokens: tokens)
        try Self.checkQuarkResponse(json)
        let refreshedTokens = Self.mergingSetCookies(from: response, into: tokens)

        guard let list = json["data"] as? [[String: Any]],
              let item = list.first,
              let downloadURLStr = item["download_url"] as? String,
              !downloadURLStr.isEmpty else {
            throw MediaTransportError.protocolViolation(reason: "Quark Pan download_url missing")
        }

        let downloadURL = try CloudDriveURLValidator.validateDownloadURL(downloadURLStr, provider: "Quark Pan")
        let size = (item["size"] as? NSNumber)?.int64Value ?? fallbackSize
        let rawMD5 = (item["md5"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        let etag = rawMD5.flatMap { $0.isEmpty ? nil : "\"\($0)\"" } ?? fallbackETag

        let headers = try Self.scopedDownloadHeaders(for: downloadURL, tokens: refreshedTokens)
        let expiresAt = Self.inferDownloadExpiry(from: downloadURL)
        plozzDebugLog("播放", "夸克直链解析成功", meta: ["host": downloadURL.host ?? "", "size": String(max(0, size))])

        return CloudDriveDownloadDescriptor(
            url: downloadURL,
            byteSize: max(0, size),
            headers: headers,
            expiresAt: expiresAt,
            etag: etag,
            sendIfRangeHeader: false
        )
    }

    /// Acquires and caches a Quark social download token (`drive-social-api.quark.cn`) with a 60-second expiry margin.
    public func acquireSocialDownloadToken(
        fid: String,
        tokens: CloudDriveTokens,
        now: Date = Date(),
        forceRefresh: Bool = false
    ) async throws -> String {
        let trimmedFID = fid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFID.isEmpty else {
            throw MediaTransportError.invalidInput(reason: "Quark Pan fid missing")
        }
        if !forceRefresh,
           let cached = await socialTokenCache.cachedToken(for: trimmedFID, tokens: tokens, now: now) {
            return cached
        }

        var comps = URLComponents(string: "https://drive-social-api.quark.cn/1/clouddrive/chat/conv/file/acquire_dl_token")!
        comps.queryItems = [
            URLQueryItem(name: "pr", value: "ucpro"),
            URLQueryItem(name: "fr", value: "pc")
        ]
        guard let url = comps.url else {
            throw MediaTransportError.invalidInput(reason: "invalid Quark social token URL")
        }
        let body: [String: Any] = ["fid": trimmedFID]
        let (json, _) = try await performPOST(url: url, jsonBody: body, tokens: tokens)
        try Self.checkQuarkResponse(json)

        let data = (json["data"] as? [String: Any]) ?? json
        guard let dlToken = ((data["dl_token"] as? String) ?? (data["token"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !dlToken.isEmpty else {
            throw MediaTransportError.protocolViolation(reason: "Quark social dl_token missing")
        }

        let expiresAt: Date
        if let expRaw = (data["expired_at"] as? NSNumber)?.doubleValue {
            let seconds = expRaw > 10_000_000_000 ? expRaw / 1000.0 : expRaw
            expiresAt = Date(timeIntervalSince1970: seconds)
        } else if let ttl = (data["ttl"] as? NSNumber)?.doubleValue, ttl > 0 {
            expiresAt = now.addingTimeInterval(ttl)
        } else {
            expiresAt = now.addingTimeInterval(300)
        }

        await socialTokenCache.store(token: dlToken, expiresAt: expiresAt, for: trimmedFID, tokens: tokens)
        return dlToken
    }

    public func resolveVideoPlayStreams(fid: String, tokens: CloudDriveTokens) async throws -> [QuarkPanPlayableStream] {
        let primaryStreams = try await fetchVideoPlayStreams(
            path: "/1/clouddrive/file/v2/play",
            supports: "fmp4,m3u8",
            resolutions: "normal,low,high,super,2k,4k",
            fid: fid,
            tokens: tokens,
            allowProjectFallbackOnError: true
        ) ?? []
        let bestPrimaryRank = primaryStreams.map { Self.resolutionRank($0.resolution) }.min() ?? 99
        if !primaryStreams.isEmpty, bestPrimaryRank <= 4 {
            plozzDebugLog("播放", "夸克转码流解析完成", meta: ["count": String(primaryStreams.count)])
            return primaryStreams
        }

        // Supplement or fallback via `/file/v2/play/project` (OpenList pattern) when primary is empty
        // or only returned SD/LD (`normal`/`low`), keeping the highest-quality unique entries.
        let projectStreams = (try? await fetchVideoPlayStreams(
            path: "/1/clouddrive/file/v2/play/project",
            supports: "fmp4_av,m3u8,dolby_vision",
            resolutions: "low,normal,high,super,2k,4k",
            fid: fid,
            tokens: tokens,
            allowProjectFallbackOnError: true
        )) ?? []
        var bestByResolution: [String: QuarkPanPlayableStream] = [:]
        for stream in (primaryStreams + projectStreams) {
            let key = stream.resolution.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let existing = bestByResolution[key], existing.sizeBytes >= stream.sizeBytes {
                continue
            }
            bestByResolution[key] = stream
        }
        let merged = bestByResolution.values.sorted { lhs, rhs in
            let lr = Self.resolutionRank(lhs.resolution)
            let rr = Self.resolutionRank(rhs.resolution)
            if lr != rr { return lr < rr }
            return lhs.sizeBytes > rhs.sizeBytes
        }
        plozzDebugLog("播放", "夸克转码流解析完成", meta: [
            "count": String(merged.count),
            "primaryCount": String(primaryStreams.count),
            "projectCount": String(projectStreams.count)
        ])
        return merged
    }

    public static func resolutionRank(_ resolution: String) -> Int {
        switch resolution.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "raw", "original", "原画": return 0
        case "4k", "uhd", "2160p", "2160": return 1
        case "2k", "qhd", "1440p", "1440": return 2
        case "super", "fhd", "1080p", "1080", "超清": return 3
        case "high", "hd", "720p", "720", "高清": return 4
        case "normal", "sd", "480p", "480", "标清": return 5
        case "low", "ld", "360p", "360", "流畅": return 6
        default: return 7
        }
    }

    public static func resolutionDisplayName(_ resolution: String) -> String {
        switch resolution.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "raw", "original", "原画": return "原画"
        case "4k", "uhd", "2160p", "2160": return "4K"
        case "2k", "qhd", "1440p", "1440": return "2K"
        case "super", "fhd", "1080p", "1080", "超清": return "超清 1080P"
        case "high", "hd", "720p", "720", "高清": return "高清 720P"
        case "normal", "sd", "480p", "480", "标清": return "标清 480P"
        case "low", "ld", "360p", "360", "流畅": return "流畅 360P"
        default: return resolution.uppercased()
        }
    }

    private func fetchVideoPlayStreams(
        path: String,
        supports: String,
        resolutions: String,
        fid: String,
        tokens: CloudDriveTokens,
        allowProjectFallbackOnError: Bool
    ) async throws -> [QuarkPanPlayableStream]? {
        let url = try buildDriveURL(path: path, queryItems: [URLQueryItem(name: "pr", value: "ucpro"), URLQueryItem(name: "fr", value: "pc")])
        let body: [String: Any] = ["fid": fid, "resolutions": resolutions, "supports": supports]
        let json: [String: Any]
        let response: HTTPURLResponse
        do {
            (json, response) = try await performPOST(url: url, jsonBody: body, tokens: tokens)
            try Self.checkQuarkResponse(json)
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                throw error
            }
            if let mtError = error as? MediaTransportError, case .authentication = mtError { throw error }
            if allowProjectFallbackOnError {
                return nil
            }
            throw error
        }
        let refreshedTokens = Self.mergingSetCookies(from: response, into: tokens)
        let videoList = (json["data"] as? [String: Any])?["video_list"]
        let list = videoList as? [[String: Any]] ?? []
        if !list.isEmpty {
            let rawSummary = list.map { item -> String in
                let info = item["video_info"] as? [String: Any]
                let res = (item["resolution"] as? String) ?? (info?["resolution"] as? String) ?? "?"
                let hasURL = ((info?["url"] as? String) ?? (item["url"] as? String)).map { !$0.isEmpty } ?? false
                let right = (item["right"] as? String) ?? (info?["right"] as? String) ?? ""
                return right.isEmpty ? "\(res)(url=\(hasURL ? 1 : 0))" : "\(res)(url=\(hasURL ? 1 : 0),r=\(right))"
            }.joined(separator: ",")
            plozzDebugLog("播放", "夸克转码原始响应", meta: ["path": path, "raw": rawSummary])
        }
        let streams = try list.compactMap { (item: [String: Any]) throws -> QuarkPanPlayableStream? in
            let info = item["video_info"] as? [String: Any]
            guard let raw = (info?["url"] as? String) ?? (item["url"] as? String), !raw.isEmpty else { return nil }
            let streamURL = try CloudDriveURLValidator.validateDownloadURL(raw, provider: "Quark Pan", requireHTTPS: true)
            let streamHeaders = (try? Self.scopedDownloadHeaders(for: streamURL, tokens: refreshedTokens)) ?? [:]
            let rawResolution = (item["resolution"] as? String)
                ?? (info?["resolution"] as? String)
                ?? "normal"
            let format = (item["format"] as? String)
                ?? (info?["format"] as? String)
                ?? ""
            let sizeBytes = (item["size"] as? NSNumber)?.int64Value
                ?? (info?["size"] as? NSNumber)?.int64Value
                ?? 0
            return QuarkPanPlayableStream(
                resolution: rawResolution,
                url: streamURL,
                format: format,
                sizeBytes: sizeBytes,
                headers: streamHeaders
            )
        }.sorted { lhs, rhs in
            let lr = Self.resolutionRank(lhs.resolution)
            let rr = Self.resolutionRank(rhs.resolution)
            if lr != rr { return lr < rr }
            return lhs.sizeBytes > rhs.sizeBytes
        }
        if !streams.isEmpty {
            plozzDebugLog("播放", "夸克转码清晰度列表", meta: [
                "path": path,
                "streams": streams.map { "\($0.resolution)(\($0.format),\($0.sizeBytes))" }.joined(separator: ",")
            ])
        }
        return streams
    }

    // MARK: - File Management (Create, Rename, Move, Delete, Recycle Bin)

    public func createFolder(
        name: String,
        parentRelativePath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> RemoteFileEntry {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty, !cleanName.contains("/"), !cleanName.contains("\\"), !cleanName.contains("\0"), cleanName != ".", cleanName != ".." else {
            throw MediaTransportError.invalidInput(reason: "invalid folder name")
        }
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        let parentFID = try await resolveDirectoryID(
            relativePath: parentRelativePath,
            rootPath: rootPath,
            namespace: ns,
            tokens: tokens
        )
        let url = try buildDriveURL(
            path: "/1/clouddrive/file",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc")
            ]
        )
        let body: [String: Any] = [
            "pdir_fid": parentFID,
            "file_name": cleanName,
            "dir_path": "",
            "dir_init_lock": false
        ]
        let json: [String: Any]
        do {
            let result = try await performPOST(url: url, jsonBody: body, tokens: tokens)
            let responseCode = (result.0["code"] as? NSNumber)?.intValue ?? 0
            let responseMessage = (result.0["message"] as? String ?? "").lowercased()
            if responseCode == 23008 || responseMessage.contains("already exist") || responseMessage.contains("已存在") {
                let siblings = try await list(relativePath: parentRelativePath, rootPath: rootPath, tokens: tokens)
                if let existing = siblings.first(where: { $0.name == cleanName && $0.kind == .directory }) { return existing }
                throw MediaTransportError.protocolViolation(reason: "existing Quark Pan folder not found")
            }
            try Self.checkQuarkResponse(result.0)
            json = result.0
        } catch {
            let nsError = error as NSError
            let message = error.localizedDescription.lowercased()
            guard nsError.code == 23008 || message.contains("already exist") || message.contains("已存在") else { throw error }
            let siblings = try await list(relativePath: parentRelativePath, rootPath: rootPath, tokens: tokens)
            if let existing = siblings.first(where: { $0.name == cleanName && $0.kind == .directory }) { return existing }
            throw error
        }

        let data = (json["data"] as? [String: Any]) ?? [:]
        let createdFID = (data["fid"] as? String) ?? ""
        let cleanParent = parentRelativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let newRel = cleanParent.isEmpty ? cleanName : "\(cleanParent)/\(cleanName)"
        let newAbs = normalizedAbsolutePath(rootPath: rootPath, relativePath: newRel)
        if !createdFID.isEmpty {
            await folderTrie.set(folderID: createdFID, namespace: ns, absolutePath: newAbs)
        }
        return try RemoteFileEntry(
            relativePath: newRel,
            kind: .directory,
            modifiedAt: Date(),
            stableFileID: createdFID.isEmpty ? nil : createdFID
        )
    }

    public func renameFile(
        relativePath: String,
        newName: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> RemoteFileEntry {
        let cleanNewName = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanNewName.isEmpty, !cleanNewName.contains("/") else {
            throw MediaTransportError.invalidInput(reason: "invalid new filename")
        }
        let entry = try await stat(relativePath: relativePath, rootPath: rootPath, tokens: tokens)
        guard let fid = entry.stableFileID, !fid.isEmpty else {
            throw MediaTransportError.transport(code: 404)
        }

        let url = try buildDriveURL(
            path: "/1/clouddrive/file/rename",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc")
            ]
        )
        let body: [String: Any] = [
            "fid": fid,
            "file_name": cleanNewName
        ]
        let (json, _) = try await performPOST(url: url, jsonBody: body, tokens: tokens)
        try Self.checkQuarkResponse(json)

        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        let oldAbs = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        await folderTrie.invalidatePrefix(namespace: ns, absolutePath: oldAbs)

        let parent = parentRelativePath(of: entry.relativePath)
        let renamedRel = parent.isEmpty ? cleanNewName : "\(parent)/\(cleanNewName)"
        if entry.kind == .directory {
            let newAbs = normalizedAbsolutePath(rootPath: rootPath, relativePath: renamedRel)
            await folderTrie.set(folderID: fid, namespace: ns, absolutePath: newAbs)
        }
        return try RemoteFileEntry(
            relativePath: renamedRel,
            kind: entry.kind,
            size: entry.size,
            modifiedAt: Date(),
            createdAt: entry.createdAt,
            stableFileID: fid,
            strongETag: entry.strongETag,
            mimeType: entry.mimeType
        )
    }

    @discardableResult
    public func moveFiles(
        relativePaths: [String],
        destinationFolderPath: String,
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> String? {
        guard !relativePaths.isEmpty else { return nil }
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        let targetFID = try await resolveDirectoryID(
            relativePath: destinationFolderPath,
            rootPath: rootPath,
            namespace: ns,
            tokens: tokens
        )
        var fids: [String] = []
        fids.reserveCapacity(relativePaths.count)
        for path in relativePaths {
            let entry = try await stat(relativePath: path, rootPath: rootPath, tokens: tokens)
            if let fid = entry.stableFileID, !fid.isEmpty {
                fids.append(fid)
            }
        }
        guard !fids.isEmpty else {
            throw MediaTransportError.transport(code: 404)
        }

        let url = try buildDriveURL(
            path: "/1/clouddrive/file/move",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc")
            ]
        )
        let body: [String: Any] = [
            "action_type": 1,
            "to_pdir_fid": targetFID,
            "filelist": fids,
            "exclude_fids": []
        ]
        let (json, _) = try await performPOST(url: url, jsonBody: body, tokens: tokens)
        try Self.checkQuarkResponse(json)

        for path in relativePaths {
            let abs = normalizedAbsolutePath(rootPath: rootPath, relativePath: path)
            await folderTrie.invalidatePrefix(namespace: ns, absolutePath: abs)
        }
        let data = json["data"] as? [String: Any]
        return data?["task_id"] as? String
    }

    @discardableResult
    public func deleteFiles(
        relativePaths: [String],
        rootPath: String,
        tokens: CloudDriveTokens
    ) async throws -> String? {
        guard !relativePaths.isEmpty else { return nil }
        var fids: [String] = []
        fids.reserveCapacity(relativePaths.count)
        for path in relativePaths {
            let entry = try await stat(relativePath: path, rootPath: rootPath, tokens: tokens)
            if let fid = entry.stableFileID, !fid.isEmpty {
                fids.append(fid)
            }
        }
        guard !fids.isEmpty else {
            throw MediaTransportError.transport(code: 404)
        }

        let url = try buildDriveURL(
            path: "/1/clouddrive/file/delete",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc")
            ]
        )
        let body: [String: Any] = [
            "action_type": 2,
            "filelist": fids,
            "exclude_fids": []
        ]
        let (json, _) = try await performPOST(url: url, jsonBody: body, tokens: tokens)
        try Self.checkQuarkResponse(json)

        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        for path in relativePaths {
            let abs = normalizedAbsolutePath(rootPath: rootPath, relativePath: path)
            await folderTrie.invalidatePrefix(namespace: ns, absolutePath: abs)
        }
        let data = json["data"] as? [String: Any]
        return data?["task_id"] as? String
    }

    /// Lists items currently in the Quark Pan recycle bin.
    public func listRecycleBin(
        page: Int = 1,
        pageSize: Int = 100,
        tokens: CloudDriveTokens
    ) async throws -> [QuarkPanRecycleBinEntry] {
        let clampedPage = max(1, page)
        let clampedSize = max(1, min(200, pageSize))
        let url = try buildDriveURL(
            path: "/1/clouddrive/file/recycle/list",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc"),
                URLQueryItem(name: "_page", value: String(clampedPage)),
                URLQueryItem(name: "_size", value: String(clampedSize))
            ]
        )
        let (json, _) = try await performGET(url: url, tokens: tokens)
        try Self.checkQuarkResponse(json)

        let data = json["data"] as? [String: Any]
        let list = (data?["list"] as? [[String: Any]]) ?? []
        return list.compactMap { (item: [String: Any]) -> QuarkPanRecycleBinEntry? in
            guard let recordID = (item["record_id"] as? String) ?? (item["record_id"] as? NSNumber).map({ String($0.int64Value) }),
                  let fileName = item["file_name"] as? String else {
                return nil
            }
            let fid = (item["fid"] as? String) ?? recordID
            let isDir = (item["dir"] as? Bool) ?? ((item["file_type"] as? NSNumber)?.intValue == 0)
            let size = (item["size"] as? NSNumber)?.int64Value ?? 0
            let deletedAt = Self.parseQuarkTimestamp(item["deleted_at"] ?? item["updated_at"])
            let remaining = (item["remaining_days"] as? NSNumber)?.intValue
            return QuarkPanRecycleBinEntry(
                recordID: recordID,
                fileID: fid,
                fileName: fileName,
                isDirectory: isDir,
                sizeBytes: size,
                deletedAt: deletedAt,
                remainingDays: remaining
            )
        }
    }

    /// Restores items from the Quark Pan recycle bin using their `record_id` values.
    @discardableResult
    public func restoreFromRecycleBin(
        recordIDs: [String],
        tokens: CloudDriveTokens
    ) async throws -> String? {
        guard !recordIDs.isEmpty else { return nil }
        let url = try buildDriveURL(
            path: "/1/clouddrive/file/recycle/recover",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc")
            ]
        )
        let body: [String: Any] = [
            "select_mode": 2,
            "record_list": recordIDs
        ]
        let (json, _) = try await performPOST(url: url, jsonBody: body, tokens: tokens)
        try Self.checkQuarkResponse(json)
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        await folderTrie.invalidateNamespace(ns)
        return (json["data"] as? [String: Any])?["task_id"] as? String
    }

    /// Polls a Quark Pan asynchronous task (`/1/clouddrive/task`) until completion or timeout.
    public func pollTask(
        taskID: String,
        tokens: CloudDriveTokens,
        maxPolls: Int = 20,
        pollIntervalSeconds: TimeInterval = 0.6
    ) async throws -> QuarkPanTaskStatus {
        let clampedPolls = max(1, min(60, maxPolls))
        let delayNs = UInt64(max(0.1, pollIntervalSeconds) * 1_000_000_000)

        for retryIndex in 0..<clampedPolls {
            try Task.checkCancellation()
            let url = try buildDriveURL(
                path: "/1/clouddrive/task",
                queryItems: [
                    URLQueryItem(name: "pr", value: "ucpro"),
                    URLQueryItem(name: "fr", value: "pc"),
                    URLQueryItem(name: "task_id", value: taskID),
                    URLQueryItem(name: "retry_index", value: String(retryIndex))
                ]
            )
            let json: [String: Any]
            do {
                let response = try await performGET(url: url, tokens: tokens)
                try Self.checkQuarkResponse(response.0)
                json = response.0
            } catch {
                plozzDebugLog("转存", level: "error", "夸克转存任务轮询失败", meta: ["error": error.localizedDescription])
                throw error
            }
            let data = (json["data"] as? [String: Any]) ?? [:]
            let statusCode = (data["status"] as? NSNumber)?.intValue ?? 0
            let affected = (data["affected_file_num"] as? NSNumber)?.intValue ?? 0
            let saveAs = data["save_as"] as? [String: Any]
            let savedIDs = (saveAs?["save_as_top_fids"] as? [String]) ?? []
            let message = data["message"] as? String

            // Quark task status: 0 = pending, 1 = running, 2 = finished, 3 = failed
            if statusCode == 2 {
                return QuarkPanTaskStatus(
                    taskID: taskID,
                    statusCode: statusCode,
                    finished: true,
                    message: message,
                    affectedCount: max(affected, savedIDs.count),
                    savedFileIDs: savedIDs
                )
            }
            if statusCode == 3 {
                plozzDebugLog("转存", level: "error", "夸克转存任务失败", meta: ["status": String(statusCode), "message": message ?? ""])
                throw MediaTransportError.protocolViolation(reason: message ?? "Quark Pan task failed")
            }
            if retryIndex + 1 < clampedPolls {
                try await CloudDriveHTTPExecutor.sleepRespectingCancellation(delayNs)
            }
        }
        plozzDebugLog("转存", level: "error", "夸克转存任务轮询超时", meta: ["polls": String(clampedPolls)])
        return QuarkPanTaskStatus(
            taskID: taskID,
            statusCode: 1,
            finished: false,
            message: "task still running"
        )
    }

    /// Invalidates cached folder IDs at or below `absolutePath`.
    public func invalidateFolderCache(absolutePath: String? = nil, tokens: CloudDriveTokens? = nil) async {
        if let tokens {
            let ns = CloudDriveCredentialFingerprint.make(for: tokens)
            if let absolutePath {
                await folderTrie.invalidatePrefix(namespace: ns, absolutePath: absolutePath)
            } else {
                await folderTrie.invalidateNamespace(ns)
            }
        } else {
            await folderTrie.removeAll()
        }
    }

    // MARK: - Internal Folder Resolution & Listing

    /// Resolves `relativePath` to a Quark `fid` in O(depth) using the folder trie cache.
    public func resolveFolderID(
        relativePath: String,
        rootPath: String = "/",
        tokens: CloudDriveTokens
    ) async throws -> String {
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        return try await resolveDirectoryID(
            relativePath: relativePath,
            rootPath: rootPath,
            namespace: ns,
            tokens: tokens
        )
    }

    /// Resolves `relativePath` to a Quark `fid`, automatically creating any missing intermediate directories.
    public func ensureFolderPath(
        relativePath: String,
        rootPath: String = "/",
        tokens: CloudDriveTokens
    ) async throws -> String {
        guard !relativePath.contains("\0") else { throw MediaTransportError.invalidInput(reason: "invalid folder path") }
        let rawSegments = relativePath.split(separator: "/").map(String.init)
        guard rawSegments.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\\") }) else {
            throw MediaTransportError.invalidInput(reason: "invalid folder path")
        }
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        if full == "/" { return Self.rootFolderID }
        let ns = CloudDriveCredentialFingerprint.make(for: tokens)
        if let directHit = await folderTrie.folderID(namespace: ns, absolutePath: full) {
            return directHit
        }
        let segments = full.split(separator: "/").map(String.init)
        var currentID = Self.rootFolderID
        var absPrefix = ""
        for idx in 0..<segments.count {
            try Task.checkCancellation()
            let segment = segments[idx]
            let parentRel = segments.prefix(idx).joined(separator: "/")
            let nextAbs = absPrefix.isEmpty ? "/\(segment)" : "\(absPrefix)/\(segment)"
            if let cachedID = await folderTrie.folderID(namespace: ns, absolutePath: nextAbs) {
                currentID = cachedID
                absPrefix = nextAbs
                continue
            }
            let children = try await listByFolderID(
                currentID,
                baseRelativePath: parentRel,
                parentAbsolutePath: absPrefix.isEmpty ? "/" : absPrefix,
                namespace: ns,
                tokens: tokens
            )
            if let match = children.first(where: { $0.kind == .directory && $0.name == segment }),
               let nextID = match.stableFileID, !nextID.isEmpty {
                await folderTrie.set(folderID: nextID, namespace: ns, absolutePath: nextAbs)
                currentID = nextID
                absPrefix = nextAbs
            } else {
                let created = try await createFolder(
                    name: segment,
                    parentRelativePath: parentRel,
                    rootPath: "/",
                    tokens: tokens
                )
                if let fid = created.stableFileID, !fid.isEmpty {
                    await folderTrie.set(folderID: fid, namespace: ns, absolutePath: nextAbs)
                    currentID = fid
                    absPrefix = nextAbs
                } else {
                    let resolved = try await resolveDirectoryID(
                        relativePath: segments.prefix(idx + 1).joined(separator: "/"),
                        rootPath: "/",
                        namespace: ns,
                        tokens: tokens
                    )
                    currentID = resolved
                    absPrefix = nextAbs
                }
            }
        }
        return currentID
    }

    private func resolveDirectoryID(
        relativePath: String,
        rootPath: String,
        namespace: String,
        tokens: CloudDriveTokens
    ) async throws -> String {
        let full = normalizedAbsolutePath(rootPath: rootPath, relativePath: relativePath)
        if full == "/" { return Self.rootFolderID }

        if let directHit = await folderTrie.folderID(namespace: namespace, absolutePath: full) {
            return directHit
        }

        let segments = full.split(separator: "/").map(String.init)
        var currentID = Self.rootFolderID
        var startIndex = 0
        var absPrefix = ""

        if let deepest = await folderTrie.deepestCachedPrefix(namespace: namespace, absolutePath: full) {
            startIndex = deepest.matchedCount
            currentID = deepest.folderID
            absPrefix = "/" + segments.prefix(startIndex).joined(separator: "/")
        }

        for idx in startIndex..<segments.count {
            try Task.checkCancellation()
            let segment = segments[idx]
            let parentRel = segments.prefix(idx).joined(separator: "/")
            let children = try await listByFolderID(
                currentID,
                baseRelativePath: parentRel,
                parentAbsolutePath: absPrefix.isEmpty ? "/" : absPrefix,
                namespace: namespace,
                tokens: tokens
            )
            guard let match = children.first(where: { $0.kind == .directory && $0.name == segment }),
                  let nextID = match.stableFileID, !nextID.isEmpty else {
                throw MediaTransportError.transport(code: 404)
            }
            absPrefix = absPrefix.isEmpty ? "/\(segment)" : "\(absPrefix)/\(segment)"
            await folderTrie.set(folderID: nextID, namespace: namespace, absolutePath: absPrefix)
            currentID = nextID
        }
        return currentID
    }

    private func listByFolderID(
        _ folderID: String,
        baseRelativePath: String,
        parentAbsolutePath: String,
        namespace: String,
        tokens: CloudDriveTokens
    ) async throws -> [RemoteFileEntry] {
        let cleanBase = baseRelativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var collected: [RemoteFileEntry] = []
        var discoveredFolders: [(name: String, folderID: String)] = []

        for page in 1...Self.maxPaginationPages {
            try Task.checkCancellation()
            let url = try buildDriveURL(
                path: "/1/clouddrive/file/sort",
                queryItems: [
                    URLQueryItem(name: "pr", value: "ucpro"),
                    URLQueryItem(name: "fr", value: "pc"),
                    URLQueryItem(name: "pdir_fid", value: folderID),
                    URLQueryItem(name: "_page", value: String(page)),
                    URLQueryItem(name: "_size", value: String(Self.defaultPageSize)),
                    URLQueryItem(name: "_fetch_total", value: "1"),
                    URLQueryItem(name: "_fetch_sub_dirs", value: "0"),
                    URLQueryItem(name: "_sort", value: "file_type:asc,updated_at:desc")
                ]
            )

            let (json, _) = try await performGET(url: url, tokens: tokens)
            try Self.checkQuarkResponse(json)

            let data = json["data"] as? [String: Any]
            let list = (data?["list"] as? [[String: Any]]) ?? []
            let metadata = json["metadata"] as? [String: Any]
            let total = (metadata?["_total"] as? NSNumber)?.intValue

            for item in list {
                guard let rawName = item["file_name"] as? String, !rawName.isEmpty else { continue }
                let name = Self.unescapeHTMLEntities(rawName)
                let fid = (item["fid"] as? String) ?? (item["fid"] as? NSNumber).map { String($0.int64Value) }
                let isDir = (item["dir"] as? Bool) ?? ((item["file_type"] as? NSNumber)?.intValue == 0)
                let rel = cleanBase.isEmpty ? name : "\(cleanBase)/\(name)"
                let size = isDir ? nil : (item["size"] as? NSNumber)?.int64Value
                let mtime = Self.parseQuarkTimestamp(item["updated_at"] ?? item["l_updated_at"])
                let ctime = Self.parseQuarkTimestamp(item["created_at"] ?? item["l_created_at"])
                let rawMD5 = (item["md5"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                let etag = rawMD5.flatMap { $0.isEmpty ? nil : "\"\($0)\"" }
                let mime = item["format_type"] as? String

                if isDir, let fid, !fid.isEmpty {
                    discoveredFolders.append((name: name, folderID: fid))
                }

                if let entry = try? RemoteFileEntry(
                    relativePath: rel,
                    kind: isDir ? .directory : .file,
                    size: size,
                    modifiedAt: mtime,
                    createdAt: ctime,
                    stableFileID: fid,
                    strongETag: etag,
                    mimeType: mime
                ) {
                    collected.append(entry)
                }
            }

            if list.count < Self.defaultPageSize {
                break
            }
            if let total, collected.count >= total {
                break
            }
        }

        if !discoveredFolders.isEmpty {
            await folderTrie.populateChildren(
                namespace: namespace,
                parentAbsolutePath: parentAbsolutePath,
                children: discoveredFolders
            )
        }
        return collected
    }

    // MARK: - HTTP & Protocol Helpers

    private func buildDriveURL(path: String, queryItems: [URLQueryItem]) throws -> URL {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw MediaTransportError.invalidInput(reason: "invalid Quark Pan base URL")
        }
        comps.path = path
        comps.queryItems = queryItems
        guard let url = comps.url else {
            throw MediaTransportError.invalidInput(reason: "invalid Quark Pan endpoint URL")
        }
        return url
    }

    private func performGETData(url: URL, tokens: CloudDriveTokens) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        try Self.applyQuarkHeaders(tokens: tokens, to: &request)
        let (data, _) = try await CloudDriveHTTPExecutor.performData(
            request: request,
            session: session,
            providerName: "Quark Pan",
            retryPolicy: retryPolicy
        )
        return data
    }

    private func performGET(url: URL, tokens: CloudDriveTokens) async throws -> ([String: Any], HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        try Self.applyQuarkHeaders(tokens: tokens, to: &request)
        return try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "Quark Pan",
            retryPolicy: retryPolicy
        )
    }

    private func performPOST(
        url: URL,
        jsonBody: [String: Any],
        tokens: CloudDriveTokens
    ) async throws -> ([String: Any], HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        try Self.applyQuarkHeaders(tokens: tokens, to: &request)
        request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        return try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "Quark Pan",
            retryPolicy: retryPolicy
        )
    }

    /// Merges any `Set-Cookie` headers (such as rotated `__puus` / `__pus`) from `response` into a copy of `tokens`.
    public static func mergingSetCookies(from response: HTTPURLResponse, into tokens: CloudDriveTokens) -> CloudDriveTokens {
        let updated = extractRotatedAuthCookies(from: response)
        guard !updated.isEmpty else { return tokens }
        let existing = (try? extractCookieHeader(from: tokens)) ?? ""
        let mergedHeader = mergeCookieHeader(existing, updated: updated)
        guard !mergedHeader.isEmpty, mergedHeader != existing else { return tokens }
        return CloudDriveCookieAuthHelper.buildCookieTokens(
            provider: .quarkPan,
            cookieString: mergedHeader,
            expiresAt: tokens.expiresAt,
            additionalHeaders: tokens.extraHeaders
        )
    }

    /// Extracts rotated Quark auth cookies (`__puus`, `__pus`, `ctoken`, `b-user-id`) from any API or CDN response.
    public static func extractRotatedAuthCookies(from response: HTTPURLResponse) -> [String: String] {
        let parsed = QuarkPanQRLoginService.extractCookies(from: response)
        let authKeys: Set<String> = ["__puus", "__pus", "ctoken", "b-user-id"]
        var filtered: [String: String] = [:]
        for (key, value) in parsed where authKeys.contains(key.lowercased()) && !value.isEmpty {
            filtered[key] = value
        }
        return filtered
    }

    /// Merges rotated cookie key-value pairs into an existing `Cookie` header string.
    public static func mergeCookieHeader(_ existing: String, updated: [String: String]) -> String {
        guard !updated.isEmpty else { return existing }
        var merged = CloudDriveCookieAuthHelper.parseCookieDictionary(existing)
        var changed = false
        for (key, value) in updated where !value.isEmpty {
            if merged[key] != value {
                merged[key] = value
                changed = true
            }
        }
        guard changed else { return existing }
        return QuarkPanQRLoginService.formatCookieHeader(merged)
    }

    /// Persists rotated `__puus`/`__pus` cookies back into `CloudDriveAccountStore` atomically (only for Quark accounts).
    public static func persistRotatedCookies(
        _ rotated: [String: String],
        accountID: String,
        store: CloudDriveAccountStore = .shared
    ) async {
        guard !rotated.isEmpty, !accountID.isEmpty else { return }
        _ = await store.mergeCookieUpdates(rotated, forAccountID: accountID, requiredProvider: .quarkPan)
    }

    /// Decodes HTML entities commonly returned in Quark file listings (`&amp;`, `&lt;`, `&#39;`, etc.).
    public static func unescapeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = text
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
        if let regex = try? NSRegularExpression(pattern: #"&#(x?[0-9A-Fa-f]+);"#) {
            let ns = out as NSString
            let matches = regex.matches(in: out, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                guard match.numberOfRanges >= 2 else { continue }
                let token = ns.substring(with: match.range(at: 1))
                let scalarVal: UInt32? = token.hasPrefix("x") || token.hasPrefix("X")
                    ? UInt32(token.dropFirst(), radix: 16)
                    : UInt32(token, radix: 10)
                if let val = scalarVal, let scalar = UnicodeScalar(val) {
                    out = (out as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }
        return out.replacingOccurrences(of: "&amp;", with: "&")
    }

    /// Builds destination-scoped headers for Quark CDN downloads and HLS transcode playback.
    /// Avoids leaking `Cookie` off Quark domains and omits `Origin` on CDN `GET` requests.
    public static func scopedDownloadHeaders(for url: URL, tokens: CloudDriveTokens) throws -> [String: String] {
        var headers = try downloadHeaders(for: tokens)
        headers.removeValue(forKey: "Origin")
        headers.removeValue(forKey: "origin")
        let host = url.host?.lowercased() ?? ""
        let isQuarkHost = ["quark.cn", "uc.cn", "myquark.cn"].contains { host == $0 || host.hasSuffix(".\($0)") }
        if !isQuarkHost {
            headers = headers.filter { key, _ in
                key.caseInsensitiveCompare("User-Agent") == .orderedSame || key.caseInsensitiveCompare("Referer") == .orderedSame
            }
        }
        return headers
    }

    /// Builds required headers (`Cookie`, `Referer`, `User-Agent`, `Origin`) for Quark Pan CDN downloads.
    public static func downloadHeaders(for tokens: CloudDriveTokens) throws -> [String: String] {
        let cookie = try extractCookieHeader(from: tokens)
        var headers = tokens.extraHeaders
        headers["Cookie"] = cookie
        if headers["Referer"]?.isEmpty != false {
            headers["Referer"] = defaultReferer
        }
        if headers["User-Agent"]?.isEmpty != false {
            headers["User-Agent"] = requiredUserAgent
        }
        return headers
    }

    static func extractCookieHeader(from tokens: CloudDriveTokens) throws -> String {
        if let cookie = tokens.cookieHeaderValue, !cookie.isEmpty {
            return cookie
        }
        let fallback = tokens.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fallback.isEmpty else {
            throw MediaTransportError.authentication(reason: "Quark Pan cookie credentials missing")
        }
        return fallback
    }

    static func applyQuarkHeaders(tokens: CloudDriveTokens, to request: inout URLRequest) throws {
        let cookie = try extractCookieHeader(from: tokens)
        for (key, value) in tokens.extraHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        if request.value(forHTTPHeaderField: "User-Agent")?.isEmpty != false {
            request.setValue(requiredUserAgent, forHTTPHeaderField: "User-Agent")
        }
        if request.value(forHTTPHeaderField: "Referer")?.isEmpty != false {
            request.setValue(defaultReferer, forHTTPHeaderField: "Referer")
        }
        if request.value(forHTTPHeaderField: "Origin")?.isEmpty != false {
            request.setValue(defaultOrigin, forHTTPHeaderField: "Origin")
        }
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
    }

    static func checkQuarkResponse(_ json: [String: Any]) throws {
        let code = (json["code"] as? NSNumber)?.intValue ?? 0
        let status = (json["status"] as? NSNumber)?.intValue ?? 200
        if code == 0 && (status == 200 || status == 0) {
            return
        }
        let message = (json["message"] as? String) ?? "Quark Pan error (status=\(status), code=\(code))"
        if status == 401 || status == 403 || code == 31001 || code == 31002 || code == 40100 || code == 41001 {
            throw MediaTransportError.authentication(reason: message)
        }
        if status == 404 || code == 41002 || code == 41003 || code == 40400 {
            throw MediaTransportError.transport(code: 404)
        }
        if status == 429 || code == 41008 || code == 42900 {
            throw MediaTransportError.resourceBusy
        }
        throw MediaTransportError.transport(code: code != 0 ? code : status)
    }

    static func parseQuarkTimestamp(_ raw: Any?) -> Date? {
        guard let num = (raw as? NSNumber)?.doubleValue, num > 0 else { return nil }
        let seconds = num > 10_000_000_000 ? num / 1000.0 : num
        return Date(timeIntervalSince1970: seconds)
    }

    static func inferDownloadExpiry(from url: URL, now: Date = Date()) -> Date {
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
            for item in items {
                let lower = item.name.lowercased()
                if (lower == "expires" || lower == "expire" || lower == "e"),
                   let value = item.value,
                   let ts = TimeInterval(value),
                   ts > 1_000_000_000 {
                    return Date(timeIntervalSince1970: ts - 60)
                }
            }
        }
        return now.addingTimeInterval(15 * 60)
    }
}

// MARK: - Quark Pan Share Service (N002)

/// Parses Quark Pan share links (`pan.quark.cn/s/<pwd_id>`), fetches share `stoken`,
/// lists shared files, and performs one-tap save into the user's Quark Pan.
public struct QuarkPanShareService: Sendable {
    private let client: QuarkPanClient
    private let baseURL: URL
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy

    public init(
        client: QuarkPanClient = QuarkPanClient(),
        baseURL: URL = QuarkPanClient.defaultBaseURL,
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default
    ) {
        self.client = client
        self.baseURL = baseURL
        self.session = session
        self.retryPolicy = retryPolicy
    }

    /// Parses a Quark Pan share link or Chinese clipboard message containing `pan.quark.cn/s/<pwd_id>`.
    public static func parseShareLink(_ input: String) -> QuarkPanParsedShare? {
        guard let parsed = ShareLinkImportParser.parse(input),
              parsed.provider == .quarkPan,
              let pwdID = parsed.shareID, !pwdID.isEmpty else {
            return nil
        }
        return QuarkPanParsedShare(
            pwdID: pwdID,
            passcode: parsed.extractionCode,
            normalizedURL: parsed.normalizedURL
        )
    }

    /// Obtains a share `stoken` required to browse or save files in a Quark Pan share.
    public func fetchShareToken(
        pwdID: String,
        passcode: String? = nil,
        tokens: CloudDriveTokens
    ) async throws -> QuarkPanShareSession {
        let url = try buildURL(
            path: "/1/clouddrive/share/sharepage/token",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc")
            ]
        )
        let body: [String: Any] = [
            "pwd_id": pwdID,
            "passcode": passcode ?? ""
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        try QuarkPanClient.applyQuarkHeaders(tokens: tokens, to: &request)
        request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        var attempt = 0
        while true {
            try Task.checkCancellation()
            let data: Data
            let rawResponse: URLResponse
            do {
                (data, rawResponse) = try await session.data(for: request)
            } catch {
                let mapped = CloudDriveHTTPExecutor.mapTransportError(error)
                if retryPolicy.shouldRetry(mapped), attempt < retryPolicy.maxAttempts {
                    attempt += 1
                    try await CloudDriveHTTPExecutor.sleepRespectingCancellation(retryPolicy.delayNanoseconds(forAttempt: attempt))
                    continue
                }
                throw mapped
            }
            guard let http = rawResponse as? HTTPURLResponse else {
                throw MediaTransportError.protocolViolation(reason: "non-HTTP Quark Pan Share response")
            }
            if http.statusCode == 408 || http.statusCode == 429 || (500...599).contains(http.statusCode),
               attempt < retryPolicy.maxAttempts {
                attempt += 1
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After")
                try await CloudDriveHTTPExecutor.sleepRespectingCancellation(
                    retryPolicy.delayNanoseconds(forAttempt: attempt, retryAfterHeader: retryAfter)
                )
                continue
            }
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if !(200...299).contains(http.statusCode) {
                    let code = (json["code"] as? NSNumber)?.intValue ?? http.statusCode
                    let message = (json["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let message, !message.isEmpty {
                        if http.statusCode == 401 || http.statusCode == 403 || code == 31001 || code == 31002 {
                            throw MediaTransportError.authentication(reason: message)
                        }
                        throw MediaTransportError.protocolViolation(reason: message)
                    }
                    throw MediaTransportError.transport(code: http.statusCode)
                }
                try QuarkPanClient.checkQuarkResponse(json)
                guard let dataObj = json["data"] as? [String: Any],
                      let stoken = dataObj["stoken"] as? String, !stoken.isEmpty else {
                    throw MediaTransportError.protocolViolation(reason: "Quark Pan share stoken missing")
                }
                let title = dataObj["title"] as? String
                let subscribed = (dataObj["subscribed"] as? Bool) ?? false
                return QuarkPanShareSession(pwdID: pwdID, stoken: stoken, title: title, subscribed: subscribed)
            }
            throw MediaTransportError.transport(code: http.statusCode)
        }
    }

    /// Lists files inside a Quark Pan share folder using `pwd_id` and `stoken`.
    public func listSharedFiles(
        pwdID: String,
        stoken: String,
        parentFID: String = "0",
        page: Int = 1,
        pageSize: Int = 100,
        tokens: CloudDriveTokens
    ) async throws -> [QuarkPanShareFileItem] {
        let url = try buildURL(
            path: "/1/clouddrive/share/sharepage/detail",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc"),
                URLQueryItem(name: "pwd_id", value: pwdID),
                URLQueryItem(name: "stoken", value: stoken),
                URLQueryItem(name: "pdir_fid", value: parentFID),
                URLQueryItem(name: "force", value: "0"),
                URLQueryItem(name: "_page", value: String(max(1, page))),
                URLQueryItem(name: "_size", value: String(max(1, min(200, pageSize)))),
                URLQueryItem(name: "_fetch_banner", value: "0"),
                URLQueryItem(name: "_fetch_share", value: "0"),
                URLQueryItem(name: "_fetch_total", value: "1"),
                URLQueryItem(name: "_sort", value: "file_type:asc,updated_at:desc")
            ]
        )
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        try QuarkPanClient.applyQuarkHeaders(tokens: tokens, to: &request)

        let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "Quark Pan Share",
            retryPolicy: retryPolicy
        )
        try QuarkPanClient.checkQuarkResponse(json)

        let data = json["data"] as? [String: Any]
        let list = (data?["list"] as? [[String: Any]]) ?? []
        let result = list.compactMap { (item: [String: Any]) -> QuarkPanShareFileItem? in
            guard let fid = (item["fid"] as? String) ?? (item["fid"] as? NSNumber).map({ String($0.int64Value) }),
                  let shareToken = item["share_fid_token"] as? String,
                  let rawName = item["file_name"] as? String else {
                return nil
            }
            let name = QuarkPanClient.unescapeHTMLEntities(rawName)
            let isDir = (item["dir"] as? Bool) ?? ((item["file_type"] as? NSNumber)?.intValue == 0)
            let size = (item["size"] as? NSNumber)?.int64Value ?? 0
            let updatedAt = QuarkPanClient.parseQuarkTimestamp(item["updated_at"])
            return QuarkPanShareFileItem(
                fid: fid,
                shareFIDToken: shareToken,
                fileName: name,
                isDirectory: isDir,
                sizeBytes: size,
                updatedAt: updatedAt
            )
        }
        plozzDebugLog("转存", "夸克分享文件列表已加载", meta: ["count": String(result.count)])
        return result
    }

    /// Saves selected shared items into the user's Quark Pan folder and optionally polls until task completion.
    public func saveSharedFiles(
        pwdID: String,
        stoken: String,
        items: [QuarkPanShareFileItem],
        toParentFID: String = "0",
        tokens: CloudDriveTokens,
        pollUntilComplete: Bool = true
    ) async throws -> QuarkPanSaveTaskResult {
        guard !items.isEmpty else {
            return QuarkPanSaveTaskResult(
                taskID: nil,
                completed: true,
                savedCount: 0,
                destinationFolderID: toParentFID,
                message: "no items selected"
            )
        }
        let url = try buildURL(
            path: "/1/clouddrive/share/sharepage/save",
            queryItems: [
                URLQueryItem(name: "pr", value: "ucpro"),
                URLQueryItem(name: "fr", value: "pc")
            ]
        )
        let body: [String: Any] = [
            "fid_list": items.map(\.fid),
            "fid_token_list": items.map(\.shareFIDToken),
            "to_pdir_fid": toParentFID,
            "pwd_id": pwdID,
            "stoken": stoken,
            "pdir_fid": "0",
            "scene": "link"
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        try QuarkPanClient.applyQuarkHeaders(tokens: tokens, to: &request)
        request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "Quark Pan Share Save",
            retryPolicy: retryPolicy
        )
        try QuarkPanClient.checkQuarkResponse(json)

        let data = json["data"] as? [String: Any]
        let taskID = data?["task_id"] as? String
        if let taskID, !taskID.isEmpty, pollUntilComplete {
            let status = try await client.pollTask(taskID: taskID, tokens: tokens)
            await client.invalidateFolderCache(tokens: tokens)
            let resolvedSavedCount = status.finished
                ? (status.affectedCount > 0 ? status.affectedCount : status.savedFileIDs.count)
                : status.affectedCount
            return QuarkPanSaveTaskResult(
                taskID: taskID,
                completed: status.finished,
                savedCount: resolvedSavedCount,
                destinationFolderID: toParentFID,
                savedFileIDs: status.savedFileIDs,
                message: status.message
            )
        }
        await client.invalidateFolderCache(tokens: tokens)
        return QuarkPanSaveTaskResult(
            taskID: taskID,
            completed: taskID == nil,
            savedCount: items.count,
            destinationFolderID: toParentFID
        )
    }

    /// One-tap share-save helper: parses link + passcode, resolves destination folder, lists share root, saves, and polls.
    public func oneTapSave(
        shareInput: String,
        toRelativePath: String = "",
        rootPath: String = "/",
        tokens: CloudDriveTokens
    ) async throws -> QuarkPanSaveTaskResult {
        guard let parsed = Self.parseShareLink(shareInput) else {
            throw MediaTransportError.invalidInput(reason: "unrecognized Quark Pan share link")
        }
        let shareSession = try await fetchShareToken(
            pwdID: parsed.pwdID,
            passcode: parsed.passcode,
            tokens: tokens
        )
        // Paginate through all share root pages so shares with >100 items never silently drop trailing files (fixes CD-06).
        let pageSize = 100
        let maxPages = 100
        var allItems: [QuarkPanShareFileItem] = []
        var seenFIDs: Set<String> = []
        for page in 1...maxPages {
            let batch = try await listSharedFiles(
                pwdID: parsed.pwdID,
                stoken: shareSession.stoken,
                page: page,
                pageSize: pageSize,
                tokens: tokens
            )
            var added = 0
            for item in batch where seenFIDs.insert(item.fid).inserted {
                allItems.append(item)
                added += 1
            }
            if batch.count < pageSize || added == 0 {
                break
            }
        }
        let destinationFID = try await client.resolveFolderID(
            relativePath: toRelativePath,
            rootPath: rootPath,
            tokens: tokens
        )
        return try await saveSharedFiles(
            pwdID: parsed.pwdID,
            stoken: shareSession.stoken,
            items: allItems,
            toParentFID: destinationFID,
            tokens: tokens,
            pollUntilComplete: true
        )
    }

    private func buildURL(path: String, queryItems: [URLQueryItem]) throws -> URL {
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw MediaTransportError.invalidInput(reason: "invalid Quark Pan base URL")
        }
        comps.path = path
        comps.queryItems = queryItems
        guard let url = comps.url else {
            throw MediaTransportError.invalidInput(reason: "invalid Quark Pan share URL")
        }
        return url
    }
}

// MARK: - Quark Pan QR-Code Login Service (N001)

/// Manages Quark Pan mobile-app QR-code sign-in sessions and extracts authenticated session cookies
/// (`__pus`, `__puus`, `ctoken`, etc.) cleanly into `CloudDriveTokens`.
public struct QuarkPanQRLoginService: Sendable {
    private let session: URLSession
    private let retryPolicy: CloudDriveRetryPolicy

    public init(
        session: URLSession = CloudDriveHTTPPool.shared.apiSession,
        retryPolicy: CloudDriveRetryPolicy = .default
    ) {
        self.session = session
        self.retryPolicy = retryPolicy
    }

    /// Requests a fresh QR-code login token and scannable authorization URL from Quark CAS.
    public func createQRSession() async throws -> QuarkPanQRSession {
        let requestID = UUID().uuidString.lowercased()
        var comps = URLComponents(string: "https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: "532"),
            URLQueryItem(name: "v", value: "1.2"),
            URLQueryItem(name: "request_id", value: requestID)
        ]
        var request = URLRequest(url: comps.url!)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue(QuarkPanClient.requiredUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(QuarkPanClient.defaultReferer, forHTTPHeaderField: "Referer")

        let (json, _) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: session,
            providerName: "Quark QR Login",
            retryPolicy: retryPolicy
        )
        let data = json["data"] as? [String: Any]
        let members = data?["members"] as? [String: Any]
        guard let token = (members?["token"] as? String) ?? (data?["token"] as? String),
              !token.isEmpty else {
            throw MediaTransportError.protocolViolation(reason: "Quark QR login token missing")
        }

        var qrComps = URLComponents(string: "https://su.quark.cn/4_eMHBJ")!
        qrComps.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "client_id", value: "532"),
            URLQueryItem(name: "ssb", value: "weblogin"),
            URLQueryItem(name: "uc_param_str", value: ""),
            URLQueryItem(name: "uc_biz_str", value: "S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0")
        ]
        guard let qrURL = qrComps.url else {
            throw MediaTransportError.invalidInput(reason: "unable to compose Quark QR URL")
        }
        return QuarkPanQRSession(
            token: token,
            requestID: requestID,
            qrCodeURL: qrURL
        )
    }

    /// Polls Quark CAS for the user's QR scan status and exchanges confirmed service tickets for session cookies.
    public func pollStatus(session qrSession: QuarkPanQRSession) async throws -> QuarkPanQRStatus {
        if qrSession.isExpired {
            return .expired
        }
        var comps = URLComponents(string: "https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: "532"),
            URLQueryItem(name: "v", value: "1.2"),
            URLQueryItem(name: "token", value: qrSession.token),
            URLQueryItem(name: "request_id", value: qrSession.requestID)
        ]
        var request = URLRequest(url: comps.url!)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue(QuarkPanClient.requiredUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(QuarkPanClient.defaultReferer, forHTTPHeaderField: "Referer")

        let (json, http) = try await CloudDriveHTTPExecutor.performJSON(
            request: request,
            session: self.session,
            providerName: "Quark QR Poll",
            retryPolicy: retryPolicy
        )
        let status = (json["status"] as? NSNumber)?.intValue ?? 0
        // Quark CAS status codes: 2000000 = confirmed, 50004001 = pending, 50004002 = expired, 50004003 = scanned
        switch status {
        case 2000000, 200:
            let data = json["data"] as? [String: Any]
            let members = data?["members"] as? [String: Any]
            let serviceTicket = (members?["service_ticket"] as? String) ?? (data?["service_ticket"] as? String)
            var collectedCookies = Self.extractCookies(from: http)
            if let serviceTicket, !serviceTicket.isEmpty {
                let exchanged = try await exchangeServiceTicketForCookies(serviceTicket)
                for (k, v) in exchanged {
                    collectedCookies[k] = v
                }
            }
            let cookieString = Self.formatCookieHeader(collectedCookies)
            guard !cookieString.isEmpty else {
                return .failed("Quark login succeeded but no session cookies were returned")
            }
            let tokens = CloudDriveCookieAuthHelper.buildCookieTokens(
                provider: .quarkPan,
                cookieString: cookieString
            )
            return .confirmed(tokens)
        case 50004001:
            return .pending
        case 50004003:
            return .scanned
        case 50004002:
            return .expired
        default:
            let msg = (json["message"] as? String) ?? "Quark QR status \(status)"
            return .failed(msg)
        }
    }

    private func exchangeServiceTicketForCookies(_ serviceTicket: String) async throws -> [String: String] {
        var comps = URLComponents(string: "https://pan.quark.cn/account/info")!
        comps.queryItems = [
            URLQueryItem(name: "st", value: serviceTicket),
            URLQueryItem(name: "lw", value: "scan")
        ]
        var request = URLRequest(url: comps.url!)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue(QuarkPanClient.requiredUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(QuarkPanClient.defaultReferer, forHTTPHeaderField: "Referer")

        let (_, http) = try await CloudDriveHTTPExecutor.performData(
            request: request,
            session: session,
            providerName: "Quark Account Cookie Exchange",
            retryPolicy: retryPolicy
        )
        return Self.extractCookies(from: http)
    }

    static func extractCookies(from response: HTTPURLResponse) -> [String: String] {
        guard let url = response.url else { return [:] }
        var fields: [String: String] = [:]
        for (k, v) in response.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                fields[ks] = vs
            }
        }
        let parsed = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        var result: [String: String] = [:]
        for cookie in parsed where !cookie.name.isEmpty {
            result[cookie.name] = cookie.value
        }
        return result
    }

    static func formatCookieHeader(_ cookies: [String: String]) -> String {
        cookies.keys.sorted().map { "\($0)=\(cookies[$0] ?? "")" }.joined(separator: "; ")
    }
}
