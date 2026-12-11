import Foundation
import CoreModels
import MediaTransportCore

/// Supported cloud storage providers for direct OAuth/token streaming.
public enum CloudDriveProvider: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case baiduPan = "baidu_pan"
    case cloud123 = "cloud_123"
    case guangya = "guangya"
    case oneDrive = "onedrive"
    case googleDrive = "google_drive"
    case dropbox = "dropbox"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .baiduPan: return "百度网盘"
        case .cloud123: return "123 云盘"
        case .guangya: return "光鸭云盘"
        case .oneDrive: return "OneDrive"
        case .googleDrive: return "Google Drive"
        case .dropbox: return "Dropbox"
        }
    }

    /// Valid `MediaTransportEndpointIdentity.transportIdentifier` (lowercase letters, digits, `+`, `.`, `-` only).
    public var transportIdentifier: String {
        switch self {
        case .baiduPan: return "cloud-baidu-pan"
        case .cloud123: return "cloud-123"
        case .guangya: return "cloud-guangya"
        case .oneDrive: return "cloud-onedrive"
        case .googleDrive: return "cloud-google-drive"
        case .dropbox: return "cloud-dropbox"
        }
    }

    public var systemImage: String {
        switch self {
        case .baiduPan: return "cloud.fill"
        case .cloud123: return "externaldrive.badge.icloud"
        case .guangya: return "sparkles.rectangle.stack"
        case .oneDrive: return "icloud.fill"
        case .googleDrive: return "triangle.fill"
        case .dropbox: return "shippingbox.fill"
        }
    }

    /// Default OAuth2 authorization endpoint for interactive sign-in.
    public var authorizationEndpoint: URL {
        switch self {
        case .baiduPan:
            return URL(string: "https://openapi.baidu.com/oauth/2.0/authorize")!
        case .cloud123:
            return URL(string: "https://open-api.123pan.com/api/v1/access_token")!
        case .guangya:
            return URL(string: "https://open.guangya.cloud/oauth/authorize")!
        case .oneDrive:
            return URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize")!
        case .googleDrive:
            return URL(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        case .dropbox:
            return URL(string: "https://www.dropbox.com/oauth2/authorize")!
        }
    }

    /// Default OAuth2 token exchange/refresh endpoint.
    public var tokenEndpoint: URL {
        switch self {
        case .baiduPan:
            return URL(string: "https://openapi.baidu.com/oauth/2.0/token")!
        case .cloud123:
            return URL(string: "https://open-api.123pan.com/api/v1/access_token")!
        case .guangya:
            return URL(string: "https://open.guangya.cloud/oauth/token")!
        case .oneDrive:
            return URL(string: "https://login.microsoftonline.com/common/oauth2/v2.0/token")!
        case .googleDrive:
            return URL(string: "https://oauth2.googleapis.com/token")!
        case .dropbox:
            return URL(string: "https://api.dropboxapi.com/oauth2/token")!
        }
    }

    /// Default OAuth scopes requested during sign-in.
    public var defaultScopes: [String] {
        switch self {
        case .baiduPan: return ["basic", "netdisk"]
        case .cloud123: return ["file.read"]
        case .guangya: return ["files.read"]
        case .oneDrive: return ["Files.Read", "offline_access", "User.Read"]
        case .googleDrive: return ["https://www.googleapis.com/auth/drive.readonly"]
        case .dropbox: return ["files.metadata.read", "files.content.read"]
        }
    }
}

/// Non-secret metadata for a connected cloud drive account.
public struct CloudDriveAccount: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let provider: CloudDriveProvider
    public var displayName: String
    public var userName: String?
    public var rootPath: String
    public var customClientID: String?
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        provider: CloudDriveProvider,
        displayName: String,
        userName: String? = nil,
        rootPath: String = "/",
        customClientID: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.provider = provider
        self.displayName = displayName
        self.userName = userName
        self.rootPath = rootPath
        self.customClientID = customClientID
        self.createdAt = createdAt
    }
}

/// Secret token payload stored in Keychain via `CloudDriveCredentialStore`.
public struct CloudDriveTokens: Codable, Hashable, Sendable {
    public let accessToken: String
    public let refreshToken: String?
    public let expiresAt: Date?
    public let clientID: String?
    public let clientSecret: String?
    public let extraHeaders: [String: String]

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        expiresAt: Date? = nil,
        clientID: String? = nil,
        clientSecret: String? = nil,
        extraHeaders: [String: String] = [:]
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.extraHeaders = extraHeaders
    }

    public var isExpired: Bool {
        guard let expiresAt else { return false }
        return Date().addingTimeInterval(60) >= expiresAt
    }
}

/// OAuth app registration configuration read from Info.plist or user overrides.
public struct CloudDriveOAuthConfig: Hashable, Sendable {
    public let provider: CloudDriveProvider
    public let clientID: String
    public let clientSecret: String?
    public let redirectURI: String

    public init(
        provider: CloudDriveProvider,
        clientID: String,
        clientSecret: String? = nil,
        redirectURI: String = "plozz://oauth/callback"
    ) {
        self.provider = provider
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.redirectURI = redirectURI
    }

    public static func fromBundle(provider: CloudDriveProvider, bundle: Bundle = .main) -> CloudDriveOAuthConfig? {
        let keyPrefix: String
        switch provider {
        case .baiduPan: keyPrefix = "BaiduPan"
        case .cloud123: keyPrefix = "Cloud123"
        case .guangya: keyPrefix = "Guangya"
        case .oneDrive: keyPrefix = "OneDrive"
        case .googleDrive: keyPrefix = "GoogleDrive"
        case .dropbox: keyPrefix = "Dropbox"
        }
        guard let clientID = bundle.object(forInfoDictionaryKey: "\(keyPrefix)ClientID") as? String,
              !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let secret = bundle.object(forInfoDictionaryKey: "\(keyPrefix)ClientSecret") as? String
        let redirect = (bundle.object(forInfoDictionaryKey: "\(keyPrefix)RedirectURI") as? String)
            ?? "plozz://oauth/\(provider.rawValue)"
        return CloudDriveOAuthConfig(
            provider: provider,
            clientID: clientID,
            clientSecret: secret?.isEmpty == true ? nil : secret,
            redirectURI: redirect
        )
    }
}

/// Resolved direct download stream descriptor for a cloud file.
public struct CloudDriveDownloadDescriptor: Hashable, Sendable {
    public let url: URL
    public let byteSize: Int64
    public let headers: [String: String]
    public let expiresAt: Date?
    public let etag: String?

    public init(
        url: URL,
        byteSize: Int64,
        headers: [String: String] = [:],
        expiresAt: Date? = nil,
        etag: String? = nil
    ) {
        self.url = url
        self.byteSize = byteSize
        self.headers = headers
        self.expiresAt = expiresAt
        self.etag = etag
    }

    public func isNearExpiry(leadTime: TimeInterval = 30, now: Date = Date()) -> Bool {
        guard let expiresAt else { return false }
        return now.addingTimeInterval(leadTime) >= expiresAt
    }
}

/// Baidu Netdisk VIP / speed-tier classification used to tune Range prefetch & chunk sizing (P01).
public enum BaiduPanVIPTier: Int, Codable, Hashable, Sendable {
    case free = 0
    case vip = 1
    case svip = 2

    public var displayName: String {
        switch self {
        case .free: return "普通用户"
        case .vip: return "普通会员 (VIP)"
        case .svip: return "超级会员 (SVIP)"
        }
    }

    /// Recommended streaming chunk size tuned for the tier's throughput profile.
    public var recommendedChunkBytes: Int {
        switch self {
        case .free: return 512 * 1024
        case .vip: return 2 * 1024 * 1024
        case .svip: return 4 * 1024 * 1024
        }
    }

    /// Recommended maximum parallel prefetch chunks.
    public var recommendedParallelPrefetch: Int {
        switch self {
        case .free: return 1
        case .vip: return 2
        case .svip: return 4
        }
    }

    /// Estimated peak throughput hint in bytes/second.
    public var estimatedMaxThroughputBytesPerSecond: Int64 {
        switch self {
        case .free: return 256 * 1024
        case .vip: return 4 * 1024 * 1024
        case .svip: return 50 * 1024 * 1024
        }
    }
}

/// Quota & VIP speed-tier metadata fetched from Baidu Netdisk Open API (P01).
public struct BaiduPanQuotaInfo: Codable, Hashable, Sendable {
    public let totalBytes: Int64
    public let usedBytes: Int64
    public let freeBytes: Int64
    public let vipTier: BaiduPanVIPTier
    public let isQuotaExpired: Bool
    public let userName: String?

    public init(
        totalBytes: Int64,
        usedBytes: Int64,
        freeBytes: Int64,
        vipTier: BaiduPanVIPTier,
        isQuotaExpired: Bool = false,
        userName: String? = nil
    ) {
        self.totalBytes = max(0, totalBytes)
        self.usedBytes = max(0, usedBytes)
        self.freeBytes = max(0, freeBytes)
        self.vipTier = vipTier
        self.isQuotaExpired = isQuotaExpired
        self.userName = userName
    }

    public var usedRatio: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }
}
