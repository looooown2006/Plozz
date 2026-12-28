import Foundation
import CryptoKit
import MediaTransportCore

// MARK: - Cloud Resource Kind

/// Normalized cloud-drive / link kind returned by PanSou, PanHub, PanSeek, Telegram channels, and custom search APIs.
public enum PanResourceCloudKind: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case quark = "quark"
    case baidu = "baidu"
    case cloud123 = "123"
    case aliyun = "aliyun"
    case uc = "uc"
    case xunlei = "xunlei"
    case tianyi = "tianyi"
    case mobile = "mobile"
    case p115 = "115"
    case pikpak = "pikpak"
    case googleDrive = "google_drive"
    case oneDrive = "onedrive"
    case dropbox = "dropbox"
    case magnet = "magnet"
    case ed2k = "ed2k"
    case other = "others"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .quark: return "夸克网盘"
        case .baidu: return "百度网盘"
        case .cloud123: return "123 云盘"
        case .aliyun: return "阿里云盘"
        case .uc: return "UC 网盘"
        case .xunlei: return "迅雷云盘"
        case .tianyi: return "天翼云盘"
        case .mobile: return "移动云盘"
        case .p115: return "115 网盘"
        case .pikpak: return "PikPak"
        case .googleDrive: return "Google Drive"
        case .oneDrive: return "OneDrive"
        case .dropbox: return "Dropbox"
        case .magnet: return "磁力链接"
        case .ed2k: return "电驴链接"
        case .other: return "其他网盘"
        }
    }

    public var shortLabel: String {
        switch self {
        case .quark: return "夸克"
        case .baidu: return "百度"
        case .cloud123: return "123"
        case .aliyun: return "阿里"
        case .uc: return "UC"
        case .xunlei: return "迅雷"
        case .tianyi: return "天翼"
        case .mobile: return "移动"
        case .p115: return "115"
        case .pikpak: return "PikPak"
        case .googleDrive: return "GDrive"
        case .oneDrive: return "OneDrive"
        case .dropbox: return "Dropbox"
        case .magnet: return "磁力"
        case .ed2k: return "电驴"
        case .other: return "其他"
        }
    }

    public var systemImage: String {
        switch self {
        case .quark: return "cloud.bolt.fill"
        case .baidu: return "cloud.fill"
        case .cloud123: return "externaldrive.badge.icloud"
        case .aliyun: return "icloud.and.arrow.down.fill"
        case .uc: return "globe"
        case .xunlei: return "bolt.fill"
        case .tianyi: return "cloud.sun.fill"
        case .mobile: return "antenna.radiowaves.left.and.right"
        case .p115: return "tray.full.fill"
        case .pikpak: return "sparkles"
        case .googleDrive: return "triangle.fill"
        case .oneDrive: return "icloud.fill"
        case .dropbox: return "shippingbox.fill"
        case .magnet: return "link"
        case .ed2k: return "arrow.down.doc.fill"
        case .other: return "link.circle.fill"
        }
    }

    /// Corresponding Plozz direct-streaming `CloudDriveProvider`, if connected cloud playback is natively supported.
    public var plozzProvider: CloudDriveProvider? {
        switch self {
        case .quark: return .quarkPan
        case .baidu: return .baiduPan
        case .cloud123: return .cloud123
        case .googleDrive: return .googleDrive
        case .oneDrive: return .oneDrive
        case .dropbox: return .dropbox
        default: return nil
        }
    }

    /// Indicates whether Plozz can perform native in-app share transfer + direct streaming without leaving the app.
    public var supportsInAppTransferAndPlay: Bool {
        self == .quark || self == .baidu
    }

    /// Maps a PanSou `cloud_types` key or raw provider string to a `PanResourceCloudKind`.
    public static func fromPanSouKey(_ raw: String) -> PanResourceCloudKind {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "quark", "quark_pan", "夸克", "夸克网盘": return .quark
        case "baidu", "baidu_pan", "百度", "百度网盘": return .baidu
        case "123", "123pan", "cloud_123", "123云盘": return .cloud123
        case "aliyun", "alipan", "ali", "阿里", "阿里云盘": return .aliyun
        case "uc", "uc网盘": return .uc
        case "xunlei", "迅雷", "迅雷云盘": return .xunlei
        case "tianyi", "cloud189", "189", "天翼", "天翼云盘": return .tianyi
        case "mobile", "139", "移动", "移动云盘": return .mobile
        case "115", "115pan", "115网盘": return .p115
        case "pikpak": return .pikpak
        case "google_drive", "gdrive", "google": return .googleDrive
        case "onedrive": return .oneDrive
        case "dropbox": return .dropbox
        case "magnet", "磁力": return .magnet
        case "ed2k", "电驴": return .ed2k
        default: return .other
        }
    }

    /// Infers cloud kind from a share URL host or scheme.
    public static func infer(from url: URL) -> PanResourceCloudKind {
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "magnet" { return .magnet }
        if scheme == "ed2k" { return .ed2k }
        let host = (url.host ?? "").lowercased()
        if host.contains("quark.cn") { return .quark }
        if host.contains("baidu.com") { return .baidu }
        if host.contains("123pan.") || host.contains("123684.") || host.contains("123865.") || host.contains("123912.") {
            return .cloud123
        }
        if host.contains("alipan.com") || host.contains("aliyundrive.com") { return .aliyun }
        if host.contains("drive.uc.cn") || host.contains("uc.cn") { return .uc }
        if host.contains("pan.xunlei.com") || host.contains("xunlei.com") { return .xunlei }
        if host.contains("cloud.189.cn") { return .tianyi }
        if host.contains("caiyun.139.com") || host.contains("yun.139.com") { return .mobile }
        if host.contains("115.com") || host.contains("115cdn.com") || host.contains("anxia.com") { return .p115 }
        if host.contains("mypikpak.com") || host.contains("pikpak") { return .pikpak }
        if host.contains("drive.google.com") { return .googleDrive }
        if host.contains("1drv.ms") || host.contains("onedrive.live.com") || host.contains("sharepoint.com") {
            return .oneDrive
        }
        if host.contains("dropbox.com") { return .dropbox }
        return .other
    }
}

// MARK: - Search Sources & Config

/// Supported backend source protocols inside Plozz's built-in resource search.
public enum PanSearchSourceKind: String, Codable, CaseIterable, Hashable, Identifiable, Sendable {
    case panSouAPI = "pansou_api"
    case telegramChannel = "telegram_channel"
    case customJSONTemplate = "custom_json"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .panSouAPI: return "PanSou / PanHub 接口"
        case .telegramChannel: return "Telegram 公开频道直搜"
        case .customJSONTemplate: return "自定义搜盘模板"
        }
    }
}

/// Configurable search source entry persisted in `PanSearchConfigStore`.
public struct PanSearchSourceConfig: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public var name: String
    public var kind: PanSearchSourceKind
    /// Base URL for PanSou (e.g. `https://pansou.example.com`), channel handle for Telegram (e.g. `Quark_Movies`),
    /// or URL template with `{query}` for custom JSON/HTML search endpoints.
    public var endpoint: String
    public var authToken: String?
    public var isEnabled: Bool
    public var priorityWeight: Int

    public init(
        id: String = UUID().uuidString,
        name: String,
        kind: PanSearchSourceKind,
        endpoint: String,
        authToken: String? = nil,
        isEnabled: Bool = true,
        priorityWeight: Int = 50
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.endpoint = endpoint
        self.authToken = authToken
        self.isEnabled = isEnabled
        self.priorityWeight = priorityWeight
    }
}

/// User-configurable search sources, per-cloud default save folders, and quick-play preferences.
public struct PanSearchPreferences: Codable, Hashable, Sendable {
    public var sources: [PanSearchSourceConfig]
    /// Per-provider (`CloudDriveProvider.rawValue`) default relative save folder path.
    public var defaultSaveFolders: [String: String]
    /// Temporary / instant-play folder path used by "一键转存并直接看".
    public var instantPlayFolderPath: String
    /// Favorite destination folder paths shown as quick chips in the folder picker.
    public var favoriteFolderPaths: [String]
    /// Prefer results matching currently signed-in cloud drives during smart ranking.
    public var boostLoggedInProviders: Bool
    /// Recent search history keywords (most recent first).
    public var recentKeywords: [String]

    public init(
        sources: [PanSearchSourceConfig] = PanSearchPreferences.defaultSources,
        defaultSaveFolders: [String: String] = PanSearchPreferences.defaultProviderSaveFolders,
        instantPlayFolderPath: String = "Plozz/搜盘即看",
        favoriteFolderPaths: [String] = ["Plozz/搜盘转存", "Plozz/电影", "Plozz/剧集", "Plozz/动漫"],
        boostLoggedInProviders: Bool = true,
        recentKeywords: [String] = []
    ) {
        self.sources = sources
        self.defaultSaveFolders = defaultSaveFolders
        self.instantPlayFolderPath = instantPlayFolderPath
        self.favoriteFolderPaths = favoriteFolderPaths
        self.boostLoggedInProviders = boostLoggedInProviders
        self.recentKeywords = recentKeywords
    }

    public func defaultSavePath(for provider: CloudDriveProvider) -> String {
        let configured = defaultSaveFolders[provider.rawValue]?
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        if let configured, !configured.isEmpty {
            return configured
        }
        return "Plozz/搜盘转存"
    }

    public static let defaultProviderSaveFolders: [String: String] = [
        CloudDriveProvider.quarkPan.rawValue: "Plozz/搜盘转存",
        CloudDriveProvider.baiduPan.rawValue: "Plozz/搜盘转存",
        CloudDriveProvider.cloud123.rawValue: "Plozz/搜盘转存"
    ]

    /// Legacy broken v1 channel IDs replaced during automatic migration.
    public static let deprecatedV1SourceIDs: Set<String> = [
        "tg-quark-4k", "tg-baidu-share", "tg-pan123-share", "tg-yyets-share"
    ]

    public static let defaultSources: [PanSearchSourceConfig] = [
        PanSearchSourceConfig(
            id: "web-quark4k-flarum", name: "直连 · 夸克 4K 社区（免代理）",
            kind: .customJSONTemplate,
            endpoint: "https://quark4k.com/api/discussions?filter[q]={query}&include=firstPost&page[limit]=20",
            priorityWeight: 98
        ),
        PanSearchSourceConfig(
            id: "web-squark-api", name: "直连 · 热门夸克接口（免代理）",
            kind: .customJSONTemplate,
            endpoint: "https://squark.cc.cd/api/search?kw={query}", priorityWeight: 92
        ),
        PanSearchSourceConfig(id: "tg-tg654tg", name: "TG · TG654TG",
                              kind: .telegramChannel, endpoint: "TG654TG", priorityWeight: 90),
        PanSearchSourceConfig(id: "tg-tgbokee", name: "TG · tgbokee",
                              kind: .telegramChannel, endpoint: "tgbokee", priorityWeight: 89),
        PanSearchSourceConfig(id: "tg-leoziyuan", name: "TG · leoziyuan",
                              kind: .telegramChannel, endpoint: "leoziyuan", priorityWeight: 88),
        PanSearchSourceConfig(id: "tg-wppindao", name: "TG · WPpindao",
                              kind: .telegramChannel, endpoint: "WPpindao", priorityWeight: 87),
        PanSearchSourceConfig(id: "tg-kduanju", name: "TG · kduanju",
                              kind: .telegramChannel, endpoint: "kduanju", priorityWeight: 86),
        PanSearchSourceConfig(id: "tg-kuyupan", name: "TG · kuyupan",
                              kind: .telegramChannel, endpoint: "kuyupan", priorityWeight: 85),
        PanSearchSourceConfig(id: "tg-aliyun-4k-movies", name: "TG · Aliyun_4K_Movies",
                              kind: .telegramChannel, endpoint: "Aliyun_4K_Movies", priorityWeight: 84),
        PanSearchSourceConfig(id: "tg-ucquark", name: "TG · ucquark",
                              kind: .telegramChannel, endpoint: "ucquark", priorityWeight: 83),
        PanSearchSourceConfig(id: "tg-netdisk_movies", name: "TG · Netdisk_Movies",
                              kind: .telegramChannel, endpoint: "Netdisk_Movies", priorityWeight: 82),
        PanSearchSourceConfig(id: "tg-vip115hot", name: "TG · vip115hot",
                              kind: .telegramChannel, endpoint: "vip115hot", priorityWeight: 81),
        PanSearchSourceConfig(id: "tg-yydf_hzl", name: "TG · yydf_hzl",
                              kind: .telegramChannel, endpoint: "yydf_hzl", priorityWeight: 80),
        PanSearchSourceConfig(id: "tg-phzvip", name: "TG · phzvip",
                              kind: .telegramChannel, endpoint: "phzvip", priorityWeight: 79),
        PanSearchSourceConfig(id: "tg-yunpanx", name: "TG · yunpanx",
                              kind: .telegramChannel, endpoint: "yunpanx", priorityWeight: 78),
        PanSearchSourceConfig(id: "tg-xiangxiunbb", name: "TG · XiangxiuNBB",
                              kind: .telegramChannel, endpoint: "XiangxiuNBB", priorityWeight: 77),
        PanSearchSourceConfig(id: "tg-wpan8", name: "TG · wpan8",
                              kind: .telegramChannel, endpoint: "wpan8", priorityWeight: 76),
        PanSearchSourceConfig(id: "tg-gokuapan", name: "TG · gokuapan",
                              kind: .telegramChannel, endpoint: "gokuapan", priorityWeight: 75),
        PanSearchSourceConfig(id: "tg-bdwpzhpd", name: "TG · bdwpzhpd",
                              kind: .telegramChannel, endpoint: "bdwpzhpd", priorityWeight: 74),
        PanSearchSourceConfig(id: "tg-wp123zy", name: "TG · wp123zy",
                              kind: .telegramChannel, endpoint: "wp123zy", priorityWeight: 73),
        PanSearchSourceConfig(id: "tg-sharealiyun", name: "TG · shareAliyun",
                              kind: .telegramChannel, endpoint: "shareAliyun", priorityWeight: 72),
        PanSearchSourceConfig(id: "tg-dianying4k", name: "TG · dianying4k",
                              kind: .telegramChannel, endpoint: "dianying4k", priorityWeight: 71),
        PanSearchSourceConfig(id: "tg-tgsearchers7", name: "TG · tgsearchers7",
                              kind: .telegramChannel, endpoint: "tgsearchers7", priorityWeight: 70),
        PanSearchSourceConfig(id: "tg-panzi88com", name: "TG · Panzi88com",
                              kind: .telegramChannel, endpoint: "Panzi88com", priorityWeight: 69),
        PanSearchSourceConfig(id: "tg-youxigs", name: "TG · youxigs",
                              kind: .telegramChannel, endpoint: "youxigs", priorityWeight: 68),
        PanSearchSourceConfig(id: "tg-quark-movies", name: "TG · Quark_Movies",
                              kind: .telegramChannel, endpoint: "Quark_Movies", priorityWeight: 67),
        PanSearchSourceConfig(id: "tg-q66share", name: "TG · Q66Share",
                              kind: .telegramChannel, endpoint: "Q66Share", priorityWeight: 66),
        PanSearchSourceConfig(id: "tg-quarkfree", name: "TG · QuarkFree",
                              kind: .telegramChannel, endpoint: "QuarkFree", priorityWeight: 65),
        // Additional high-hit channels synced from pansou/panhub (115/123/Xunlei/189/139/UC/Quark/Baidu/Aliyun/4K)
        PanSearchSourceConfig(id: "tg-lsp115", name: "TG · Lsp115",
                              kind: .telegramChannel, endpoint: "Lsp115", priorityWeight: 64),
        PanSearchSourceConfig(id: "tg-channel_shares_115", name: "TG · Channel_Shares_115",
                              kind: .telegramChannel, endpoint: "Channel_Shares_115", priorityWeight: 63),
        PanSearchSourceConfig(id: "tg-regeng115", name: "TG · regeng115",
                              kind: .telegramChannel, endpoint: "regeng115", priorityWeight: 62),
        PanSearchSourceConfig(id: "tg-gimy115iso", name: "TG · gimy115iso",
                              kind: .telegramChannel, endpoint: "gimy115iso", priorityWeight: 61),
        PanSearchSourceConfig(id: "tg-yp123pan", name: "TG · yp123pan",
                              kind: .telegramChannel, endpoint: "yp123pan", priorityWeight: 60),
        PanSearchSourceConfig(id: "tg-xx123pan", name: "TG · xx123pan",
                              kind: .telegramChannel, endpoint: "xx123pan", priorityWeight: 59),
        PanSearchSourceConfig(id: "tg-jzmm_123pan", name: "TG · jzmm_123pan",
                              kind: .telegramChannel, endpoint: "jzmm_123pan", priorityWeight: 58),
        PanSearchSourceConfig(id: "tg-regeng123", name: "TG · regeng123",
                              kind: .telegramChannel, endpoint: "regeng123", priorityWeight: 57),
        PanSearchSourceConfig(id: "tg-yunpanxunlei", name: "TG · yunpanxunlei",
                              kind: .telegramChannel, endpoint: "yunpanxunlei", priorityWeight: 56),
        PanSearchSourceConfig(id: "tg-pxyunpanxunlei", name: "TG · pxyunpanxunlei",
                              kind: .telegramChannel, endpoint: "pxyunpanxunlei", priorityWeight: 55),
        PanSearchSourceConfig(id: "tg-xunleipindao", name: "TG · XunLeiPinDao",
                              kind: .telegramChannel, endpoint: "XunLeiPinDao", priorityWeight: 54),
        PanSearchSourceConfig(id: "tg-tianyifc", name: "TG · tianyifc",
                              kind: .telegramChannel, endpoint: "tianyifc", priorityWeight: 53),
        PanSearchSourceConfig(id: "tg-yunpan189", name: "TG · yunpan189",
                              kind: .telegramChannel, endpoint: "yunpan189", priorityWeight: 52),
        PanSearchSourceConfig(id: "tg-yunpan139", name: "TG · yunpan139",
                              kind: .telegramChannel, endpoint: "yunpan139", priorityWeight: 51),
        PanSearchSourceConfig(id: "tg-ucwpzy", name: "TG · ucwpzy",
                              kind: .telegramChannel, endpoint: "ucwpzy", priorityWeight: 50),
        PanSearchSourceConfig(id: "tg-yunpanuc", name: "TG · yunpanuc",
                              kind: .telegramChannel, endpoint: "yunpanuc", priorityWeight: 49),
        PanSearchSourceConfig(id: "tg-ucshare", name: "TG · ucshare",
                              kind: .telegramChannel, endpoint: "ucshare", priorityWeight: 48),
        PanSearchSourceConfig(id: "tg-yunpanquark", name: "TG · yunpanquark",
                              kind: .telegramChannel, endpoint: "yunpanquark", priorityWeight: 47),
        PanSearchSourceConfig(id: "tg-quark_res", name: "TG · quark_res",
                              kind: .telegramChannel, endpoint: "quark_res", priorityWeight: 46),
        PanSearchSourceConfig(id: "tg-yoyokuakeduanju", name: "TG · yoyokuakeduanju",
                              kind: .telegramChannel, endpoint: "yoyokuakeduanju", priorityWeight: 45),
        PanSearchSourceConfig(id: "tg-kuakedongman", name: "TG · kuakedongman",
                              kind: .telegramChannel, endpoint: "kuakedongman", priorityWeight: 44),
        PanSearchSourceConfig(id: "tg-qukanmovie", name: "TG · QukanMovie",
                              kind: .telegramChannel, endpoint: "QukanMovie", priorityWeight: 43),
        PanSearchSourceConfig(id: "tg-douerpan", name: "TG · douerpan",
                              kind: .telegramChannel, endpoint: "douerpan", priorityWeight: 42),
        PanSearchSourceConfig(id: "tg-baidu_netdisk", name: "TG · Baidu_netdisk",
                              kind: .telegramChannel, endpoint: "Baidu_netdisk", priorityWeight: 41),
        PanSearchSourceConfig(id: "tg-baidyunpan", name: "TG · baidyunpan",
                              kind: .telegramChannel, endpoint: "baidyunpan", priorityWeight: 40),
        PanSearchSourceConfig(id: "tg-baicaozy", name: "TG · baicaoZY",
                              kind: .telegramChannel, endpoint: "baicaoZY", priorityWeight: 39),
        PanSearchSourceConfig(id: "tg-panjclub", name: "TG · PanjClub",
                              kind: .telegramChannel, endpoint: "PanjClub", priorityWeight: 38),
        PanSearchSourceConfig(id: "tg-gotopan", name: "TG · gotopan",
                              kind: .telegramChannel, endpoint: "gotopan", priorityWeight: 37),
        PanSearchSourceConfig(id: "tg-peccxinpd", name: "TG · peccxinpd",
                              kind: .telegramChannel, endpoint: "peccxinpd", priorityWeight: 36),
        PanSearchSourceConfig(id: "tg-alyp_17362", name: "TG · alyp_17362",
                              kind: .telegramChannel, endpoint: "alyp_17362", priorityWeight: 35),
        PanSearchSourceConfig(id: "tg-seedhub_pro", name: "TG · seedhub_pro",
                              kind: .telegramChannel, endpoint: "seedhub_pro", priorityWeight: 34),
        PanSearchSourceConfig(id: "tg-booksrealm", name: "TG · BooksRealm",
                              kind: .telegramChannel, endpoint: "BooksRealm", priorityWeight: 33),
        PanSearchSourceConfig(id: "tg-sharepanfilms", name: "TG · SharePanFilms",
                              kind: .telegramChannel, endpoint: "SharePanFilms", priorityWeight: 32),
        PanSearchSourceConfig(id: "tg-flmdongtianfudi", name: "TG · FLMdongtianfudi",
                              kind: .telegramChannel, endpoint: "FLMdongtianfudi", priorityWeight: 31),
        // Remaining pansou/panhub public channels for full coverage
        PanSearchSourceConfig(id: "tg-mcph02", name: "TG · MCPH02",
                              kind: .telegramChannel, endpoint: "MCPH02", priorityWeight: 30),
        PanSearchSourceConfig(id: "tg-mcph03", name: "TG · MCPH03",
                              kind: .telegramChannel, endpoint: "MCPH03", priorityWeight: 30),
        PanSearchSourceConfig(id: "tg-yingshifenxiang123", name: "TG · yingshifenxiang123",
                              kind: .telegramChannel, endpoint: "yingshifenxiang123", priorityWeight: 30),
        PanSearchSourceConfig(id: "tg-zyfb123", name: "TG · zyfb123",
                              kind: .telegramChannel, endpoint: "zyfb123", priorityWeight: 30),
        PanSearchSourceConfig(id: "tg-taoxgzy", name: "TG · taoxgzy",
                              kind: .telegramChannel, endpoint: "taoxgzy", priorityWeight: 29),
        PanSearchSourceConfig(id: "tg-yeqingjie_gjg666", name: "TG · yeqingjie_GJG666",
                              kind: .telegramChannel, endpoint: "yeqingjie_GJG666", priorityWeight: 29),
        PanSearchSourceConfig(id: "tg-movielover8888_film3", name: "TG · movielover8888_film3",
                              kind: .telegramChannel, endpoint: "movielover8888_film3", priorityWeight: 29),
        PanSearchSourceConfig(id: "tg-d_wusun", name: "TG · D_wusun",
                              kind: .telegramChannel, endpoint: "D_wusun", priorityWeight: 28),
        PanSearchSourceConfig(id: "tg-kaipanshare", name: "TG · KaiPanshare",
                              kind: .telegramChannel, endpoint: "KaiPanshare", priorityWeight: 28),
        PanSearchSourceConfig(id: "tg-rjyxfx", name: "TG · rjyxfx",
                              kind: .telegramChannel, endpoint: "rjyxfx", priorityWeight: 28),
        PanSearchSourceConfig(id: "tg-pikpak_share_channel", name: "TG · PikPak_Share_Channel",
                              kind: .telegramChannel, endpoint: "PikPak_Share_Channel", priorityWeight: 27),
        PanSearchSourceConfig(id: "tg-newproductsourcing", name: "TG · newproductsourcing",
                              kind: .telegramChannel, endpoint: "newproductsourcing", priorityWeight: 27),
        PanSearchSourceConfig(id: "tg-yunpannb", name: "TG · yunpanNB",
                              kind: .telegramChannel, endpoint: "yunpanNB", priorityWeight: 27),
        PanSearchSourceConfig(id: "tg-kkdj001", name: "TG · kkdj001",
                              kind: .telegramChannel, endpoint: "kkdj001", priorityWeight: 26),
        PanSearchSourceConfig(id: "tg-xxzlzn", name: "TG · xxzlzn",
                              kind: .telegramChannel, endpoint: "xxzlzn", priorityWeight: 26),
        PanSearchSourceConfig(id: "tg-jxwpzy", name: "TG · jxwpzy",
                              kind: .telegramChannel, endpoint: "jxwpzy", priorityWeight: 26),
        PanSearchSourceConfig(id: "tg-xiangnikanj", name: "TG · xiangnikanj",
                              kind: .telegramChannel, endpoint: "xiangnikanj", priorityWeight: 25),
        PanSearchSourceConfig(id: "tg-guoman4k", name: "TG · guoman4K",
                              kind: .telegramChannel, endpoint: "guoman4K", priorityWeight: 25),
        PanSearchSourceConfig(id: "tg-zdqxm", name: "TG · zdqxm",
                              kind: .telegramChannel, endpoint: "zdqxm", priorityWeight: 25),
        PanSearchSourceConfig(id: "tg-cilidianying", name: "TG · cilidianying",
                              kind: .telegramChannel, endpoint: "cilidianying", priorityWeight: 24),
        PanSearchSourceConfig(id: "tg-cbduanju", name: "TG · CBduanju",
                              kind: .telegramChannel, endpoint: "CBduanju", priorityWeight: 24),
        PanSearchSourceConfig(id: "tg-dzsgx", name: "TG · dzsgx",
                              kind: .telegramChannel, endpoint: "dzsgx", priorityWeight: 24),
        PanSearchSourceConfig(id: "tg-ciliziyuanku", name: "TG · ciliziyuanku",
                              kind: .telegramChannel, endpoint: "ciliziyuanku", priorityWeight: 23),
        PanSearchSourceConfig(id: "tg-mqte5", name: "TG · mqte5",
                              kind: .telegramChannel, endpoint: "mqte5", priorityWeight: 23),
        PanSearchSourceConfig(id: "tg-regengguangya", name: "TG · regengguangya",
                              kind: .telegramChannel, endpoint: "regengguangya", priorityWeight: 23),
        PanSearchSourceConfig(id: "tg-yy80986098", name: "TG · yy80986098",
                              kind: .telegramChannel, endpoint: "yy80986098", priorityWeight: 22),
        PanSearchSourceConfig(id: "tg-pan_guangya", name: "TG · pan_guangya",
                              kind: .telegramChannel, endpoint: "pan_guangya", priorityWeight: 22),
        PanSearchSourceConfig(id: "tg-guangyapan_episode", name: "TG · guangyapan_episode",
                              kind: .telegramChannel, endpoint: "guangyapan_episode", priorityWeight: 22),
        PanSearchSourceConfig(id: "tg-guangya_hdhive", name: "TG · guangya_hdhive",
                              kind: .telegramChannel, endpoint: "guangya_hdhive", priorityWeight: 21),
        PanSearchSourceConfig(id: "tg-guangyapindao", name: "TG · guangyapindao",
                              kind: .telegramChannel, endpoint: "guangyapindao", priorityWeight: 21),
        PanSearchSourceConfig(id: "tg-domgmingapk", name: "TG · domgmingapk",
                              kind: .telegramChannel, endpoint: "domgmingapk", priorityWeight: 21),
        PanSearchSourceConfig(id: "tg-wfysfx03", name: "TG · WFYSFX03",
                              kind: .telegramChannel, endpoint: "WFYSFX03", priorityWeight: 20),
        PanSearchSourceConfig(id: "tg-gimy100", name: "TG · gimy100",
                              kind: .telegramChannel, endpoint: "gimy100", priorityWeight: 20),
        PanSearchSourceConfig(id: "tg-xuexiziliaobaibaoku", name: "TG · xuexiziliaobaibaoku",
                              kind: .telegramChannel, endpoint: "xuexiziliaobaibaoku", priorityWeight: 20),
        PanSearchSourceConfig(id: "tg-zhoulanziyuan", name: "TG · zhoulanziyuan",
                              kind: .telegramChannel, endpoint: "zhoulanziyuan", priorityWeight: 19),
        PanSearchSourceConfig(id: "tg-jnjy_5", name: "TG · jnjy_5",
                              kind: .telegramChannel, endpoint: "jnjy_5", priorityWeight: 19),
        PanSearchSourceConfig(id: "tg-xxziliao", name: "TG · xxziliao",
                              kind: .telegramChannel, endpoint: "xxziliao", priorityWeight: 19),
        PanSearchSourceConfig(id: "tg-wpzyk", name: "TG · wpzyk",
                              kind: .telegramChannel, endpoint: "wpzyk", priorityWeight: 18),
        PanSearchSourceConfig(id: "tg-ruanjianfenxiang77", name: "TG · ruanjianfenxiang77",
                              kind: .telegramChannel, endpoint: "ruanjianfenxiang77", priorityWeight: 18),
        PanSearchSourceConfig(id: "tg-jpnd5", name: "TG · jpnd5",
                              kind: .telegramChannel, endpoint: "jpnd5", priorityWeight: 18),
        PanSearchSourceConfig(id: "tg-a123fxme", name: "TG · a123fxme",
                              kind: .telegramChannel, endpoint: "a123fxme", priorityWeight: 17),
        PanSearchSourceConfig(id: "tg-djya5", name: "TG · djya5",
                              kind: .telegramChannel, endpoint: "djya5", priorityWeight: 17),
        PanSearchSourceConfig(id: "tg-zh_vip", name: "TG · zh_vip",
                              kind: .telegramChannel, endpoint: "zh_vip", priorityWeight: 17),
        PanSearchSourceConfig(id: "tg-gdsharing", name: "TG · gdsharing",
                              kind: .telegramChannel, endpoint: "gdsharing", priorityWeight: 16),
        PanSearchSourceConfig(id: "tg-guangyaya2026", name: "TG · guangyaya2026",
                              kind: .telegramChannel, endpoint: "guangyaya2026", priorityWeight: 16),
        PanSearchSourceConfig(id: "tg-yunpans", name: "TG · yunpans",
                              kind: .telegramChannel, endpoint: "yunpans", priorityWeight: 16),
        PanSearchSourceConfig(id: "tg-rbzhwpzy", name: "TG · rbzhwpzy",
                              kind: .telegramChannel, endpoint: "rbzhwpzy", priorityWeight: 15)
    ]
}

/// Persistent actor store for `PanSearchPreferences`.
public actor PanSearchConfigStore {
    public static let shared = PanSearchConfigStore()

    private let defaultsKey = "com.thatcube.plozz.panSearchPreferences.v3"
    private let offeredDirectIDsKey = "com.thatcube.plozz.panSearchPreferences.v3.offeredDirectIDs"
    private let legacyV2Key = "com.thatcube.plozz.panSearchPreferences.v2"
    private let legacyV1Key = "com.thatcube.plozz.panSearchPreferences.v1"
    private let suiteName: String?
    private var cached: PanSearchPreferences?

    public init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private func defaults() -> UserDefaults {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            return suite
        }
        return .standard
    }

    public func load() -> PanSearchPreferences {
        if let cached { return cached }
        let store = defaults()
        if let data = store.data(forKey: defaultsKey),
           var decoded = try? JSONDecoder().decode(PanSearchPreferences.self, from: data) {
            // A3: Idempotently offer newly added non-TG default direct sources once without
            // restoring sources the user removed, altering ordering, or auto-enabling new TG channels.
            var offeredDirectIDs = Set(store.stringArray(forKey: offeredDirectIDsKey) ?? [])
            var existingIDs = Set(decoded.sources.map(\.id))
            var existingEndpoints = Set(decoded.sources.map { $0.endpoint.lowercased() })
            let newDirectDefaults = PanSearchPreferences.defaultSources.filter { source in
                source.kind != .telegramChannel
                    && !offeredDirectIDs.contains(source.id)
                    && !existingIDs.contains(source.id)
                    && !existingEndpoints.contains(source.endpoint.lowercased())
            }
            let allDirectDefaultIDs = Set(PanSearchPreferences.defaultSources.filter { $0.kind != .telegramChannel }.map(\.id))
            if !newDirectDefaults.isEmpty {
                for src in newDirectDefaults {
                    existingIDs.insert(src.id)
                    existingEndpoints.insert(src.endpoint.lowercased())
                }
                decoded.sources.append(contentsOf: newDirectDefaults)
                save(decoded)
            }
            if !allDirectDefaultIDs.isSubset(of: offeredDirectIDs) {
                offeredDirectIDs.formUnion(allDirectDefaultIDs)
                store.set(Array(offeredDirectIDs).sorted(), forKey: offeredDirectIDsKey)
            }
            cached = decoded
            return decoded
        }
        for legacyKey in [legacyV2Key, legacyV1Key] {
            guard let data = store.data(forKey: legacyKey),
                  var migrated = try? JSONDecoder().decode(PanSearchPreferences.self, from: data) else { continue }
            let defaultIDs = Set(PanSearchPreferences.defaultSources.map(\.id))
            var seenIDs: Set<String> = []
            var seenEndpoints: Set<String> = []
            // Preserve user sources and enabled choices, including equivalent sources under custom IDs.
            let retained = migrated.sources.filter { source in
                guard !PanSearchPreferences.deprecatedV1SourceIDs.contains(source.id),
                      !defaultIDs.contains(source.id) else { return false }
                return seenIDs.insert(source.id).inserted
                    && seenEndpoints.insert(source.endpoint.lowercased()).inserted
            }
            let defaults = PanSearchPreferences.defaultSources.compactMap { source -> PanSearchSourceConfig? in
                guard seenEndpoints.insert(source.endpoint.lowercased()).inserted else { return nil }
                var updated = source
                if let previous = migrated.sources.first(where: { $0.id == source.id }) {
                    updated.isEnabled = previous.isEnabled
                }
                return updated
            }
            migrated.sources = retained + defaults
            save(migrated)
            return migrated
        }
        let initial = PanSearchPreferences()
        cached = initial
        return initial
    }

    public func resetToVerifiedDefaults() -> PanSearchPreferences {
        var current = load()
        current.sources = PanSearchPreferences.defaultSources
        save(current)
        return current
    }

    public func save(_ prefs: PanSearchPreferences) {
        cached = prefs
        if let data = try? JSONEncoder().encode(prefs) {
            defaults().set(data, forKey: defaultsKey)
        }
    }

    public func recordRecentKeyword(_ keyword: String) {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var prefs = load()
        prefs.recentKeywords.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        prefs.recentKeywords.insert(trimmed, at: 0)
        if prefs.recentKeywords.count > 16 {
            prefs.recentKeywords = Array(prefs.recentKeywords.prefix(16))
        }
        save(prefs)
    }

    public func addFavoriteFolder(_ path: String) {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !clean.isEmpty else { return }
        var prefs = load()
        if !prefs.favoriteFolderPaths.contains(clean) {
            prefs.favoriteFolderPaths.insert(clean, at: 0)
            if prefs.favoriteFolderPaths.count > 12 {
                prefs.favoriteFolderPaths = Array(prefs.favoriteFolderPaths.prefix(12))
            }
            save(prefs)
        }
    }

    public func setDefaultSaveFolder(_ path: String, for provider: CloudDriveProvider) {
        let clean = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        var prefs = load()
        prefs.defaultSaveFolders[provider.rawValue] = clean.isEmpty ? "Plozz/搜盘转存" : clean
        save(prefs)
    }
}

// MARK: - Search Result Models

/// Link verification state for a cloud-drive share result.
public enum PanResourceLiveness: Hashable, Sendable {
    case unknown
    case checking
    case alive(itemCount: Int?, resolvedTitle: String?)
    case needsExtractionCode
    case expired
    case failed(String)

    public var badgeText: String? {
        switch self {
        case .unknown: return nil
        case .checking: return "检测中…"
        case .alive(let count, _):
            if let count, count > 0 { return "有效 · \(count)项" }
            return "链接有效"
        case .needsExtractionCode: return "需要提取码"
        case .expired: return "已失效"
        case .failed: return "待验证"
        }
    }
}

/// Sort options for aggregated search results.
public enum PanSearchSortMode: String, CaseIterable, Identifiable, Sendable {
    case smart = "智能排序"
    case newest = "最新优先"
    case quality = "画质优先"

    public var id: String { rawValue }
}

/// Single deduplicated cloud-drive search hit ready for display, saving, or instant play.
public struct PanSearchResultItem: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let title: String
    public let shareURL: URL
    public let extractionCode: String?
    public let cloudKind: PanResourceCloudKind
    public let sourceName: String
    public let publishedAt: Date?
    public let qualityTags: [String]
    public let images: [URL]
    public let relevanceScore: Double

    public var provider: CloudDriveProvider? { cloudKind.plozzProvider }

    /// Full share input text combining URL and extraction code for parsers / clipboard.
    public var shareInputWithCode: String {
        if let code = extractionCode, !code.isEmpty {
            return "\(shareURL.absoluteString) 提取码: \(code)"
        }
        return shareURL.absoluteString
    }

    public init(
        id: String,
        title: String,
        shareURL: URL,
        extractionCode: String? = nil,
        cloudKind: PanResourceCloudKind,
        sourceName: String,
        publishedAt: Date? = nil,
        qualityTags: [String] = [],
        images: [URL] = [],
        relevanceScore: Double = 0
    ) {
        self.id = id
        self.title = title
        self.shareURL = shareURL
        self.extractionCode = extractionCode
        self.cloudKind = cloudKind
        self.sourceName = sourceName
        self.publishedAt = publishedAt
        self.qualityTags = qualityTags
        self.images = images
        self.relevanceScore = relevanceScore
    }
}

/// Per-source execution status returned alongside aggregated results.
public struct PanSearchSourceStatus: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let sourceName: String
    public let kind: PanSearchSourceKind
    public let resultCount: Int
    public let elapsedMs: Int
    public let errorMessage: String?

    public var succeeded: Bool { errorMessage == nil }

    public init(
        id: String,
        sourceName: String,
        kind: PanSearchSourceKind,
        resultCount: Int,
        elapsedMs: Int,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.sourceName = sourceName
        self.kind = kind
        self.resultCount = resultCount
        self.elapsedMs = elapsedMs
        self.errorMessage = errorMessage
    }
}

/// Complete aggregated search response across all enabled sources.
public struct PanAggregatedSearchResponse: Codable, Sendable {
    public let query: String
    public let items: [PanSearchResultItem]
    public let sourceStatuses: [PanSearchSourceStatus]
    public let elapsedMs: Int

    public init(
        query: String,
        items: [PanSearchResultItem],
        sourceStatuses: [PanSearchSourceStatus],
        elapsedMs: Int
    ) {
        self.query = query
        self.items = items
        self.sourceStatuses = sourceStatuses
        self.elapsedMs = elapsedMs
    }
}

// MARK: - Regex Helper

private final class PanRegexBox: @unchecked Sendable {
    let regex: NSRegularExpression?
    init(_ pattern: String, options: NSRegularExpression.Options = [.caseInsensitive]) {
        self.regex = try? NSRegularExpression(pattern: pattern, options: options)
    }
}

// MARK: - Aggregated Search Engine

/// Concurrent multi-source cloud-drive resource search engine supporting:
/// 1. `fish2018/pansou` (`/api/search` POST + GET) & PanHub / PanSeek JSON adapters
/// 2. Zero-server public Telegram Web Channel search (`https://t.me/s/<channel>?q=<kw>`)
/// 3. Custom `{query}` JSON/HTML template endpoints
/// 4. Direct clipboard/text share extraction when user pastes share links directly into the search bar
public struct PanResourceSearchService: Sendable {
    private let session: URLSession
    private let perSourceTimeoutSeconds: TimeInterval
    private let cache: PanSearchResultCache
    private let healthTracker: PanSourceHealthTracker

    private static let broadLinkRegex = PanRegexBox(
        #"(?:https?://(?:pan\.quark\.cn|drive\.quark\.cn|pan\.baidu\.com|yun\.baidu\.com|(?:www\.)?(?:123pan|123684|123865|123912)\.[a-z]+|(?:www\.)?(?:alipan|aliyundrive)\.com|drive\.uc\.cn|pan\.xunlei\.com|cloud\.189\.cn|(?:caiyun|yun)\.139\.com|(?:115|115cdn|anxia)\.com|mypikpak\.com|drive\.google\.com|1drv\.ms|onedrive\.live\.com|(?:www\.)?dropbox\.com)/[^\s<>\"'\u3000\uFF0C\u3002\uFF1B]+|magnet:\?xt=urn:btih:[A-Za-z0-9]+[^\s<>\"']*)"#
    )
    private static let extractionCodeRegex = PanRegexBox(
        #"(?:提取码|密码|访问码|口令|提取|pwd|code)\s*[:：=]?\s*([A-Za-z0-9]{4,8})"#
    )
    private static let htmlTagRegex = PanRegexBox(#"<[^>]+>"#)
    private static let htmlAnchorRegex = PanRegexBox(#"<a\b[^>]*\bhref\s*=\s*["'](https?://[^"']+)["'][^>]*>([\s\S]*?)</a>"#)
    private static let tgMessageSplitMarker = "tgme_widget_message_wrap"
    private static let tgDateRegex = PanRegexBox(#"datetime=\"([^\"]+)\""#)
    private static let trailingPunctuation: Set<Character> = [
        ")", "]", "}", ",", ".", ";", "，", "。", "！", "」", "】", "）", "》", "”", "’", "\"", "'"
    ]

    public init(
        session: URLSession = PanResourceSearchService.searchSession,
        perSourceTimeoutSeconds: TimeInterval = 6,
        cache: PanSearchResultCache = .shared,
        healthTracker: PanSourceHealthTracker = .shared
    ) {
        self.session = session
        self.perSourceTimeoutSeconds = max(0.01, perSourceTimeoutSeconds)
        self.cache = cache
        self.healthTracker = healthTracker
    }

    /// Runs a concurrent search across all enabled sources, deduplicates links, tags quality, and ranks results.
    public func search(
        query: String,
        sources: [PanSearchSourceConfig],
        cloudFilter: Set<PanResourceCloudKind> = [],
        loggedInProviders: Set<CloudDriveProvider> = [],
        boostLoggedInProviders: Bool = true
    ) async -> PanAggregatedSearchResponse {
        var response = PanAggregatedSearchResponse(query: Self.normalizeQuery(query), items: [], sourceStatuses: [], elapsedMs: 0)
        for await update in searchStream(
            query: query, sources: sources, cloudFilter: cloudFilter,
            loggedInProviders: loggedInProviders, boostLoggedInProviders: boostLoggedInProviders
        ) {
            response = PanAggregatedSearchResponse(
                query: update.query, items: update.items,
                sourceStatuses: update.sourceStatuses, elapsedMs: update.elapsedMs
            )
        }
        return response
    }

    public static let searchSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 16
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 8
        return URLSession(configuration: configuration)
    }()

    public static func normalizeQuery(_ query: String) -> String {
        query.precomposedStringWithCompatibilityMapping
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    public static func coreTitleQuery(_ query: String) -> String? {
        let normalized = normalizeQuery(query)
        let pattern = #"\s*(?:第[一二三四五六七八九十百0-9]+[季集部]|[Ss][0-9]{1,2}(?:[Ee][0-9]+)?|[Ee][0-9]+|(?:19|20)[0-9]{2})(?:\s|[0-9]|$).*"#
        let stripped = normalized.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        let title = stripped.split(separator: " ").first.map(String.init) ?? ""
        return title.isEmpty || title == normalized ? nil : title
    }

    public func searchStream(
        query: String,
        sources: [PanSearchSourceConfig],
        cloudFilter: Set<PanResourceCloudKind> = [],
        loggedInProviders: Set<CloudDriveProvider> = [],
        boostLoggedInProviders: Bool = true,
        forceRefresh: Bool = false
    ) -> AsyncStream<PanProgressiveSearchUpdate> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let task = Task {
                await runSearchStream(
                    query: query, sources: sources, cloudFilter: cloudFilter,
                    loggedInProviders: loggedInProviders, boostLoggedInProviders: boostLoggedInProviders,
                    forceRefresh: forceRefresh, continuation: continuation
                )
                continuation.finish()
            }
            continuation.onTermination = { @Sendable _ in task.cancel() }
        }
    }

    private func cacheKey(query: String, sources: [PanSearchSourceConfig], cloudFilter: Set<PanResourceCloudKind>) -> String {
        // Source configuration and authorization changes must never reuse another configuration's results.
        struct Identity: Encodable {
            let query: String
            let sources: [PanSearchSourceConfig]
            let clouds: [String]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let identity = Identity(query: query.lowercased(), sources: sources.sorted { $0.id < $1.id },
                                clouds: cloudFilter.map(\.rawValue).sorted())
        let data = (try? encoder.encode(identity)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func scheduledSources(_ sources: [PanSearchSourceConfig], forceRefresh: Bool) async -> [PanSearchSourceConfig] {
        var candidates: [(PanSearchSourceConfig, PanSourceHealthSnapshot)] = []
        for source in sources where source.isEnabled {
            candidates.append((source, await healthTracker.snapshot(for: source.id)))
        }
        let available = candidates.filter { $0.1.cooldownUntil == nil }
        let selected = forceRefresh || available.isEmpty ? candidates : available
        return selected.sorted { lhs, rhs in
            let leftTier = lhs.0.kind == .telegramChannel ? 1 : 0
            let rightTier = rhs.0.kind == .telegramChannel ? 1 : 0
            if leftTier != rightTier { return leftTier < rightTier }
            if lhs.1.consecutiveFailures != rhs.1.consecutiveFailures {
                return lhs.1.consecutiveFailures < rhs.1.consecutiveFailures
            }
            let leftScore = Self.scheduleScore(source: lhs.0, health: lhs.1)
            let rightScore = Self.scheduleScore(source: rhs.0, health: rhs.1)
            if leftScore != rightScore { return leftScore > rightScore }
            return lhs.0.priorityWeight > rhs.0.priorityWeight
        }.map { $0.0 }
    }

    /// Combines configured weight, capped average hit yield, failure penalty, and EWMA latency
    /// so high-yield sources surface first when scaling to 100+ channels.
    private static func scheduleScore(source: PanSearchSourceConfig, health: PanSourceHealthSnapshot) -> Double {
        let samples = health.successCount + health.failureCount
        let avgHits = health.successCount > 0 ? Double(health.totalHits) / Double(health.successCount) : 0
        let hitBonus = samples > 0 ? min(avgHits, 20.0) * 1.5 : 0
        let latencyMs = health.ewmaLatencyMs == 0 ? 2000.0 : min(health.ewmaLatencyMs, 8000.0)
        let latencyPenalty = latencyMs / 400.0
        let failurePenalty = Double(health.consecutiveFailures) * 40.0
        return Double(source.priorityWeight) + hitBonus - latencyPenalty - failurePenalty
    }

    private func runSearchStream(
        query: String, sources: [PanSearchSourceConfig], cloudFilter: Set<PanResourceCloudKind>,
        loggedInProviders: Set<CloudDriveProvider>, boostLoggedInProviders: Bool,
        forceRefresh: Bool, continuation: AsyncStream<PanProgressiveSearchUpdate>.Continuation
    ) async {
        let query = Self.normalizeQuery(query)
        plozzDebugLog("搜盘", "开始搜索", meta: ["query": query, "enabledSources": String(sources.filter(\.isEnabled).count)])
        let clock = ContinuousClock()
        let start = clock.now
        let active = sources.filter(\.isEnabled)
        let key = cacheKey(query: query, sources: active, cloudFilter: cloudFilter)
        func emit(_ items: [PanSearchResultItem], _ statuses: [PanSearchSourceStatus],
                  total: Int, cached: Bool = false, finished: Bool = false) {
            let milliseconds = start.duration(to: clock.now).components
            let elapsed = Int(milliseconds.seconds * 1000 + milliseconds.attoseconds / 1_000_000_000_000_000)
            let ranked = Self.mergeAndRank(items, query: query, loggedInProviders: loggedInProviders,
                                           boostLoggedIn: boostLoggedInProviders)
            continuation.yield(PanProgressiveSearchUpdate(
                query: query, items: ranked, sourceStatuses: statuses, completedCount: statuses.count,
                totalCount: total, elapsedMs: elapsed, fromCache: cached, isFinished: finished
            ))
        }
        guard !query.isEmpty else { emit([], [], total: 0, finished: true); return }
        var cachedResponse: PanAggregatedSearchResponse?
        if !forceRefresh, let hit = await cache.lookup(key: key) {
            guard !Task.isCancelled else { return }
            emit(hit.response.items, hit.response.sourceStatuses,
                 total: hit.response.sourceStatuses.count, cached: true, finished: hit.isFresh)
            if hit.isFresh { return }
            cachedResponse = hit.response
        }
        guard !Task.isCancelled else { return }
        let scheduled = await scheduledSources(active, forceRefresh: forceRefresh)
        var collected = Self.extractResultsFromPlainText(query, sourceName: "直接识别链接", query: query, priorityWeight: 100)
            .filter { cloudFilter.isEmpty || cloudFilter.contains($0.cloudKind) }
        var statuses: [PanSearchSourceStatus] = []
        if !collected.isEmpty {
            statuses.append(PanSearchSourceStatus(id: "direct-paste", sourceName: "链接识别",
                kind: .customJSONTemplate, resultCount: collected.count, elapsedMs: 0))
        }
        var total = scheduled.count + statuses.count
        if cachedResponse == nil || !collected.isEmpty { emit(collected, statuses, total: total) }
        // Each completion produces at most one snapshot. A one-element buffer coalesces slow UI consumers.
        for pass in 0..<2 {
            let searchQuery: String
            let passSources: [PanSearchSourceConfig]
            if pass == 0 {
                searchQuery = query
                passSources = scheduled
            } else {
                guard collected.isEmpty, let core = Self.coreTitleQuery(query) else { break }
                searchQuery = core
                passSources = Array((await scheduledSources(active, forceRefresh: forceRefresh)).prefix(8))
                total += passSources.count
            }
            await withTaskGroup(of: ([PanSearchResultItem], PanSearchSourceStatus).self) { group in
                var next = 0
                var inFlightTG = 0
                let maxConcurrentTG = 4
                var tgSucceededCount = 0
                var tgConsecutiveTimeoutOrFailure = 0
                var skipRemainingTG = false
                let tgCircuitBreakThreshold = 4
                func scheduleNextIfPossible() {
                    while next < passSources.count {
                        let source = passSources[next]
                        if source.kind == .telegramChannel {
                            if skipRemainingTG {
                                next += 1
                                statuses.append(PanSearchSourceStatus(
                                    id: source.id,
                                    sourceName: source.name,
                                    kind: source.kind,
                                    resultCount: 0,
                                    elapsedMs: 0,
                                    errorMessage: "TG 不可达已跳过"
                                ))
                                continue
                            }
                            if inFlightTG >= maxConcurrentTG {
                                return
                            }
                            inFlightTG += 1
                        }
                        next += 1
                        group.addTask { await querySingleSource(source: source, query: searchQuery, cloudFilter: cloudFilter) }
                        return
                    }
                }
                while next < min(12, passSources.count) {
                    let prevNext = next
                    scheduleNextIfPossible()
                    if next == prevNext { break }
                }
                for await (items, status) in group {
                    guard !Task.isCancelled else { group.cancelAll(); return }
                    await healthTracker.record(status)
                    if status.kind == .telegramChannel {
                        inFlightTG = max(0, inFlightTG - 1)
                        if status.succeeded {
                            tgSucceededCount += 1
                            tgConsecutiveTimeoutOrFailure = 0
                        } else if tgSucceededCount == 0 {
                            tgConsecutiveTimeoutOrFailure += 1
                            if !skipRemainingTG && tgConsecutiveTimeoutOrFailure >= tgCircuitBreakThreshold {
                                skipRemainingTG = true
                                plozzDebugLog("搜盘", "TG 直连不可达，本次搜索跳过其余频道", meta: ["failedCount": String(tgConsecutiveTimeoutOrFailure)])
                            }
                        }
                    }
                    plozzDebugLog("搜盘", level: status.succeeded ? "info" : "error", "来源检索完成", meta: ["source": status.sourceName, "hits": String(status.resultCount), "elapsedMs": String(status.elapsedMs), "error": status.errorMessage ?? ""])
                    let filtered = items.filter { cloudFilter.isEmpty || cloudFilter.contains($0.cloudKind) }
                    collected = Self.mergeItems(collected + filtered)
                    let reported = pass == 0 ? status : PanSearchSourceStatus(
                        id: status.id + "-recall", sourceName: status.sourceName + " · 扩展检索",
                        kind: status.kind, resultCount: status.resultCount,
                        elapsedMs: status.elapsedMs, errorMessage: status.errorMessage
                    )
                    statuses.append(reported)
                    emit(collected, statuses, total: total)
                    scheduleNextIfPossible()
                }
            }
            guard !Task.isCancelled else { return }
        }
        guard !Task.isCancelled else { return }
        let duration = start.duration(to: clock.now).components
        let elapsed = Int(duration.seconds * 1000 + duration.attoseconds / 1_000_000_000_000_000)
        if !collected.isEmpty {
            await cache.store(key: key, response: PanAggregatedSearchResponse(
                query: query, items: collected, sourceStatuses: statuses, elapsedMs: elapsed
            ))
        }
        guard !Task.isCancelled else { return }
        if collected.isEmpty, let cachedResponse {
            emit(cachedResponse.items, statuses, total: total, cached: true, finished: true)
        } else {
            emit(collected, statuses, total: total, finished: true)
        }
        plozzDebugLog("搜盘", "搜索完成", meta: ["results": String(collected.count), "sources": String(statuses.count), "elapsedMs": String(elapsed)])
    }

    /// Tests connectivity to a PanSou / custom / TG search endpoint and returns a concise human-readable diagnostic.
    public func testSource(_ source: PanSearchSourceConfig, query: String = "三体") async -> PanSearchSourceStatus {
        let (_, status) = await querySingleSource(source: source, query: query, cloudFilter: [])
        if !Task.isCancelled { await healthTracker.record(status) }
        return status
    }

    /// Concurrently tests ALL configured sources against `query` and returns per-source reachability, latency, and hit counts.
    public func testAllSources(
        _ sources: [PanSearchSourceConfig],
        query: String = "三体"
    ) async -> [PanSearchSourceStatus] {
        var results: [PanSearchSourceStatus] = []
        await withTaskGroup(of: PanSearchSourceStatus.self) { group in
            var next = 0
            for source in sources.prefix(12) {
                group.addTask { await self.testSource(source, query: query) }
                next += 1
            }
            for await status in group {
                guard !Task.isCancelled else { group.cancelAll(); break }
                results.append(status)
                if next < sources.count {
                    let source = sources[next]
                    group.addTask { await self.testSource(source, query: query) }
                    next += 1
                }
            }
        }
        return results.sorted { lhs, rhs in
            if lhs.succeeded != rhs.succeeded { return lhs.succeeded }
            if lhs.resultCount != rhs.resultCount { return lhs.resultCount > rhs.resultCount }
            return lhs.elapsedMs < rhs.elapsedMs
        }
    }

    /// Probes whether a share link is still alive (uses Quark native share-token check when Quark account is connected).
    public func checkLiveness(
        for item: PanSearchResultItem,
        quarkTokens: CloudDriveTokens? = nil
    ) async -> PanResourceLiveness {
        switch item.cloudKind {
        case .quark:
            if let parsed = QuarkPanShareService.parseShareLink(item.shareInputWithCode),
               let tokens = quarkTokens {
                let service = QuarkPanShareService(session: session)
                do {
                    let shareSession = try await service.fetchShareToken(
                        pwdID: parsed.pwdID,
                        passcode: parsed.passcode ?? item.extractionCode,
                        tokens: tokens
                    )
                    let files = try? await service.listSharedFiles(
                        pwdID: parsed.pwdID,
                        stoken: shareSession.stoken,
                        page: 1,
                        pageSize: 50,
                        tokens: tokens
                    )
                    return .alive(itemCount: files?.count, resolvedTitle: shareSession.title)
                } catch let error as MediaTransportError {
                    let msg = error.localizedDescription.lowercased()
                    if msg.contains("41008") || msg.contains("passcode") || msg.contains("密码") || msg.contains("提取码") {
                        return .needsExtractionCode
                    }
                    if msg.contains("41004") || msg.contains("41010") || msg.contains("404") || msg.contains("失效") || msg.contains("取消") {
                        return .expired
                    }
                    return .failed(error.localizedDescription)
                } catch {
                    return .failed(error.localizedDescription)
                }
            }
            return await probeHTTPPageLiveness(url: item.shareURL, deadMarkers: ["分享已失效", "不存在", "已取消", "违规"])

        case .baidu:
            return await probeHTTPPageLiveness(
                url: item.shareURL,
                deadMarkers: ["分享的文件已经被取消", "此链接分享内容可能因为涉及侵权", "页面不存在", "已过期", "share-error"]
            )

        case .magnet, .ed2k:
            return .alive(itemCount: nil, resolvedTitle: nil)

        default:
            return await probeHTTPPageLiveness(url: item.shareURL, deadMarkers: ["已失效", "不存在", "已取消", "404"])
        }
    }

    // MARK: - Single Source Execution

    private func querySingleSource(
        source: PanSearchSourceConfig, query: String, cloudFilter: Set<PanResourceCloudKind>
    ) async -> ([PanSearchResultItem], PanSearchSourceStatus) {
        await withTaskGroup(of: ([PanSearchResultItem], PanSearchSourceStatus).self) { group in
            group.addTask { await executeSource(source: source, query: query, cloudFilter: cloudFilter) }
            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(perSourceTimeoutSeconds))
                } catch {
                    return ([], PanSearchSourceStatus(
                        id: source.id, sourceName: source.name, kind: source.kind,
                        resultCount: 0, elapsedMs: 0, errorMessage: "已取消"
                    ))
                }
                return ([], PanSearchSourceStatus(
                    id: source.id, sourceName: source.name, kind: source.kind, resultCount: 0,
                    elapsedMs: Int(perSourceTimeoutSeconds * 1000), errorMessage: "请求超时"
                ))
            }
            let first = await group.next()
            group.cancelAll()
            return first ?? ([], PanSearchSourceStatus(
                id: source.id, sourceName: source.name, kind: source.kind,
                resultCount: 0, elapsedMs: 0, errorMessage: "已取消"
            ))
        }
    }

    private func executeSource(
        source: PanSearchSourceConfig,
        query: String,
        cloudFilter: Set<PanResourceCloudKind>
    ) async -> ([PanSearchResultItem], PanSearchSourceStatus) {
        let start = Date()
        do {
            let items: [PanSearchResultItem]
            switch source.kind {
            case .panSouAPI:
                items = try await queryPanSouAPI(source: source, query: query, cloudFilter: cloudFilter)
            case .telegramChannel:
                items = try await queryTelegramChannel(source: source, query: query)
            case .customJSONTemplate:
                items = try await queryCustomTemplate(source: source, query: query)
            }
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            return (items, PanSearchSourceStatus(
                id: source.id,
                sourceName: source.name,
                kind: source.kind,
                resultCount: items.count,
                elapsedMs: elapsed
            ))
        } catch {
            let elapsed = Int(Date().timeIntervalSince(start) * 1000)
            return ([], PanSearchSourceStatus(
                id: source.id,
                sourceName: source.name,
                kind: source.kind,
                resultCount: 0,
                elapsedMs: elapsed,
                errorMessage: error.localizedDescription
            ))
        }
    }

    private func queryPanSouAPI(
        source: PanSearchSourceConfig,
        query: String,
        cloudFilter: Set<PanResourceCloudKind>
    ) async throws -> [PanSearchResultItem] {
        let cleanBase = source.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanBase.isEmpty else {
            throw MediaTransportError.invalidInput(reason: "PanSou 地址为空")
        }
        let endpointString: String
        if cleanBase.lowercased().hasSuffix("/api/search") {
            endpointString = cleanBase
        } else {
            endpointString = cleanBase + "/api/search"
        }
        guard let url = URL(string: endpointString) else {
            throw MediaTransportError.invalidInput(reason: "无效的 PanSou 地址")
        }

        // Standard fish2018/pansou POST /api/search request.
        var payload: [String: Any] = [
            "kw": query,
            "res": "merge"
        ]
        if !cloudFilter.isEmpty {
            payload["cloud_types"] = cloudFilter.map(\.rawValue)
        }
        var postReq = URLRequest(url: url)
        postReq.httpMethod = "POST"
        postReq.timeoutInterval = perSourceTimeoutSeconds
        postReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        postReq.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = source.authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            postReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            postReq.setValue(token, forHTTPHeaderField: "X-API-Key")
        }
        postReq.httpBody = try JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, resp) = try await session.data(for: postReq)
            if let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
               (try? JSONSerialization.jsonObject(with: data)) != nil {
                return Self.parsePanSouJSON(data: data, sourceName: source.name, query: query, priorityWeight: source.priorityWeight)
            }
        } catch {
            try Task.checkCancellation()
            // Fall through to GET fallback for PanSou / PanHub deployments exposing GET only.
        }

        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw MediaTransportError.invalidInput(reason: "无法构造 PanSou 查询地址")
        }
        var items = [
            URLQueryItem(name: "kw", value: query),
            URLQueryItem(name: "res", value: "merge")
        ]
        if !cloudFilter.isEmpty {
            items.append(URLQueryItem(name: "cloud_types", value: cloudFilter.map(\.rawValue).joined(separator: ",")))
        }
        comps.queryItems = items
        guard let getURL = comps.url else {
            throw MediaTransportError.invalidInput(reason: "无法构造 PanSou GET URL")
        }
        var getReq = URLRequest(url: getURL)
        getReq.httpMethod = "GET"
        getReq.timeoutInterval = perSourceTimeoutSeconds
        getReq.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = source.authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            getReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            getReq.setValue(token, forHTTPHeaderField: "X-API-Key")
        }
        let (data, resp) = try await session.data(for: getReq)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw MediaTransportError.transport(code: http.statusCode)
        }
        return Self.parsePanSouJSON(data: data, sourceName: source.name, query: query, priorityWeight: source.priorityWeight)
    }

    private func queryTelegramChannel(
        source: PanSearchSourceConfig,
        query: String
    ) async throws -> [PanSearchResultItem] {
        var handle = source.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if handle.hasPrefix("@") { handle.removeFirst() }
        if let range = handle.range(of: "t.me/s/") {
            handle = String(handle[range.upperBound...])
        } else if let range = handle.range(of: "t.me/") {
            handle = String(handle[range.upperBound...])
        }
        handle = handle.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !handle.isEmpty else {
            throw MediaTransportError.invalidInput(reason: "Telegram 频道名为空")
        }

        guard var comps = URLComponents(string: "https://t.me/s/\(handle)") else {
            throw MediaTransportError.invalidInput(reason: "无效的 Telegram 频道 URL")
        }
        comps.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps.url else {
            throw MediaTransportError.invalidInput(reason: "无效的 Telegram 频道 URL")
        }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = perSourceTimeoutSeconds
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")

        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw MediaTransportError.transport(code: http.statusCode)
        }
        guard let html = String(data: data, encoding: .utf8) else {
            return []
        }
        return Self.parseTelegramWebHTML(
            html,
            sourceName: source.name,
            query: query,
            priorityWeight: source.priorityWeight
        )
    }

    private func queryCustomTemplate(
        source: PanSearchSourceConfig,
        query: String
    ) async throws -> [PanSearchResultItem] {
        let template = source.endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !template.isEmpty else {
            throw MediaTransportError.invalidInput(reason: "自定义源地址为空")
        }
        let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+#?"))
        let encodedQuery = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        let finalURLString: String
        if template.contains("{query}") {
            finalURLString = template.replacingOccurrences(of: "{query}", with: encodedQuery)
        } else if template.contains("?") {
            finalURLString = "\(template)&kw=\(encodedQuery)"
        } else {
            finalURLString = "\(template)?kw=\(encodedQuery)"
        }
        guard let url = URL(string: finalURLString) else {
            throw MediaTransportError.invalidInput(reason: "无效的自定义源 URL")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = perSourceTimeoutSeconds
        req.setValue("application/json, text/html;q=0.9", forHTTPHeaderField: "Accept")
        if let token = source.authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw MediaTransportError.transport(code: http.statusCode)
        }
        let jsonResults = Self.parsePanSouJSON(
            data: data,
            sourceName: source.name,
            query: query,
            priorityWeight: source.priorityWeight
        )
        if !jsonResults.isEmpty {
            return jsonResults
        }
        if let rawText = String(data: data, encoding: .utf8) {
            return Self.extractResultsFromPlainText(
                Self.stripHTML(rawText),
                sourceName: source.name,
                query: query,
                priorityWeight: source.priorityWeight
            )
        }
        return []
    }

    private func probeHTTPPageLiveness(url: URL, deadMarkers: [String]) async -> PanResourceLiveness {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 8
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse {
                if http.statusCode == 404 || http.statusCode == 410 {
                    return .expired
                }
                let text = String(decoding: data.prefix(65_536), as: UTF8.self)
                for marker in deadMarkers where text.contains(marker) {
                    return .expired
                }
                if (200...399).contains(http.statusCode) {
                    return .alive(itemCount: nil, resolvedTitle: nil)
                }
                return .failed("HTTP \(http.statusCode)")
            }
            return .unknown
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                return .failed("已取消")
            }
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Parsers (Pure & Unit-Testable)

    /// Parses PanSou (`fish2018/pansou`), PanHub, PanSeek, and generic JSON list payloads into `PanSearchResultItem`s.
    public static func parsePanSouJSON(
        data: Data,
        sourceName: String,
        query: String,
        priorityWeight: Int = 60
    ) -> [PanSearchResultItem] {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var out: [PanSearchResultItem] = []

        if let dict = root as? [String: Any] {
            let dataObj = (dict["data"] as? [String: Any]) ?? dict

            // 1. Standard fish2018/pansou `merged_by_type` dictionary.
            if let merged = dataObj["merged_by_type"] as? [String: Any] {
                for (cloudKey, rawEntries) in merged {
                    let kindFromKey = PanResourceCloudKind.fromPanSouKey(cloudKey)
                    guard let entries = rawEntries as? [[String: Any]] else { continue }
                    for entry in entries {
                        if let item = buildItemFromJSONObject(
                            entry,
                            hintKind: kindFromKey,
                            defaultSource: sourceName,
                            query: query,
                            priorityWeight: priorityWeight
                        ) {
                            out.append(item)
                        }
                    }
                }
            }

            // 2. Flat list schemas (`results`, `list`, `items`, `data` array).
            let listKeys = ["results", "list", "items", "records"]
            for key in listKeys {
                if let array = dataObj[key] as? [[String: Any]] {
                    for entry in array {
                        if let item = buildItemFromJSONObject(
                            entry,
                            hintKind: nil,
                            defaultSource: sourceName,
                            query: query,
                            priorityWeight: priorityWeight
                        ) {
                            out.append(item)
                        }
                    }
                }
            }

            if let dataArray = dict["data"] as? [[String: Any]] {
                // 3. Flarum JSON:API (`data[].type == "discussions"` + `included[].type == "posts"`).
                if let included = dict["included"] as? [[String: Any]] {
                    let flarumItems = parseFlarumDiscussions(
                        discussions: dataArray,
                        included: included,
                        sourceName: sourceName,
                        query: query,
                        priorityWeight: priorityWeight
                    )
                    if !flarumItems.isEmpty {
                        out.append(contentsOf: flarumItems)
                    }
                }
                for entry in dataArray {
                    if let item = buildItemFromJSONObject(
                        entry,
                        hintKind: nil,
                        defaultSource: sourceName,
                        query: query,
                        priorityWeight: priorityWeight
                    ) {
                        out.append(item)
                    } else {
                        // 4. Nested `links` array or embedded share URLs inside `content` (e.g. squark / PanSou v2).
                        out.append(contentsOf: extractNestedOrContentItems(
                            from: entry,
                            sourceName: sourceName,
                            query: query,
                            priorityWeight: priorityWeight
                        ))
                    }
                }
            }
        } else if let topArray = root as? [[String: Any]] {
            for entry in topArray {
                if let item = buildItemFromJSONObject(
                    entry,
                    hintKind: nil,
                    defaultSource: sourceName,
                    query: query,
                    priorityWeight: priorityWeight
                ) {
                    out.append(item)
                }
            }
        }

        return out
    }

    private static func buildItemFromJSONObject(
        _ entry: [String: Any],
        hintKind: PanResourceCloudKind?,
        defaultSource: String,
        query: String,
        priorityWeight: Int
    ) -> PanSearchResultItem? {
        let rawURLStr = (entry["url"] as? String)
            ?? (entry["link"] as? String)
            ?? (entry["share_url"] as? String)
            ?? (entry["href"] as? String)
        guard let urlStr = rawURLStr?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: urlStr) else {
            return nil
        }

        let explicitKind = (entry["type"] as? String) ?? (entry["cloud_type"] as? String) ?? (entry["disk_type"] as? String)
        let inferred = PanResourceCloudKind.infer(from: url)
        let cloudKind: PanResourceCloudKind
        if inferred != .other {
            cloudKind = inferred
        } else if let explicitKind {
            cloudKind = PanResourceCloudKind.fromPanSouKey(explicitKind)
        } else {
            cloudKind = hintKind ?? .other
        }

        let rawTitle = (entry["note"] as? String)
            ?? (entry["title"] as? String)
            ?? (entry["name"] as? String)
            ?? (entry["content"] as? String)
            ?? url.lastPathComponent
        let cleanTitle = normalizeTitle(rawTitle, fallback: "\(cloudKind.displayName) 资源")

        let rawCode = (entry["password"] as? String)
            ?? (entry["pwd"] as? String)
            ?? (entry["code"] as? String)
            ?? (entry["passcode"] as? String)
            ?? extractExtractionCode(from: rawTitle)
        let code = rawCode?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalCode = (code?.isEmpty == false) ? code : nil

        let entrySource = (entry["source"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSource = (entrySource?.isEmpty == false) ? "\(defaultSource) · \(entrySource!)" : defaultSource

        let publishedAt = parseFlexibleDate(entry["datetime"] ?? entry["time"] ?? entry["created_at"] ?? entry["updated_at"])
        let rawImages = (entry["images"] as? [String]) ?? []
        let imageURLs = rawImages.compactMap { URL(string: $0) }
        let tags = extractQualityTags(from: cleanTitle)
        let score = computeScore(
            title: cleanTitle,
            query: query,
            tags: tags,
            publishedAt: publishedAt,
            priorityWeight: priorityWeight
        )

        return PanSearchResultItem(
            id: canonicalURLKey(for: url),
            title: cleanTitle,
            shareURL: url,
            extractionCode: finalCode,
            cloudKind: cloudKind,
            sourceName: resolvedSource,
            publishedAt: publishedAt,
            qualityTags: tags,
            images: imageURLs,
            relevanceScore: score
        )
    }

    private static func parseFlarumDiscussions(
        discussions: [[String: Any]],
        included: [[String: Any]],
        sourceName: String,
        query: String,
        priorityWeight: Int
    ) -> [PanSearchResultItem] {
        var postsByID: [String: [String: Any]] = [:]
        for item in included {
            guard (item["type"] as? String) == "posts",
                  let id = item["id"] as? String else { continue }
            postsByID[id] = item
        }
        guard !postsByID.isEmpty else { return [] }

        var out: [PanSearchResultItem] = []
        for disc in discussions {
            guard (disc["type"] as? String) == "discussions",
                  let attrs = disc["attributes"] as? [String: Any],
                  let title = attrs["title"] as? String,
                  let rels = disc["relationships"] as? [String: Any],
                  let firstPost = rels["firstPost"] as? [String: Any],
                  let fpData = firstPost["data"] as? [String: Any],
                  let postID = fpData["id"] as? String,
                  let post = postsByID[postID],
                  let postAttrs = post["attributes"] as? [String: Any],
                  let html = (postAttrs["contentHtml"] as? String) ?? (postAttrs["content"] as? String) else {
                continue
            }
            let publishedAt = parseFlexibleDate(attrs["createdAt"] ?? postAttrs["createdAt"])
            let plain = title + "\n" + stripHTML(html)
            let hits = extractResultsFromPlainText(
                plain,
                sourceName: sourceName,
                query: query,
                publishedAt: publishedAt,
                priorityWeight: priorityWeight
            )
            out.append(contentsOf: hits)
        }
        return out
    }

    private static func extractNestedOrContentItems(
        from entry: [String: Any],
        sourceName: String,
        query: String,
        priorityWeight: Int
    ) -> [PanSearchResultItem] {
        let title = (entry["title"] as? String) ?? (entry["name"] as? String) ?? query
        let publishedAt = parseFlexibleDate(entry["datetime"] ?? entry["time"] ?? entry["created_at"] ?? entry["updated_at"])
        var out: [PanSearchResultItem] = []

        if let links = entry["links"] as? [[String: Any]] {
            for linkObj in links {
                var merged = linkObj
                if merged["title"] == nil && merged["note"] == nil {
                    merged["title"] = title
                }
                if merged["datetime"] == nil, let dt = entry["datetime"] ?? entry["created_at"] {
                    merged["datetime"] = dt
                }
                if let item = buildItemFromJSONObject(
                    merged,
                    hintKind: nil,
                    defaultSource: sourceName,
                    query: query,
                    priorityWeight: priorityWeight
                ) {
                    out.append(item)
                }
            }
        }
        if out.isEmpty, let content = entry["content"] as? String, !content.isEmpty {
            let plain = title + "\n" + stripHTML(content)
            out.append(contentsOf: extractResultsFromPlainText(
                plain,
                sourceName: sourceName,
                query: query,
                publishedAt: publishedAt,
                priorityWeight: priorityWeight
            ))
        }
        return out
    }

    /// Parses public Telegram Web channel HTML (`https://t.me/s/<channel>?q=<kw>`) into structured cloud-drive items.
    public static func parseTelegramWebHTML(
        _ html: String,
        sourceName: String,
        query: String,
        priorityWeight: Int = 75
    ) -> [PanSearchResultItem] {
        guard html.contains(tgMessageSplitMarker) else { return [] }
        let blocks = html.components(separatedBy: tgMessageSplitMarker).dropFirst()
        var results: [PanSearchResultItem] = []

        for block in blocks {
            let publishedAt = extractTelegramTimestamp(from: block)
            let body: String
            if let bodyStart = block.range(of: "tgme_widget_message_text"),
               let tagEnd = block[bodyStart.lowerBound...].firstIndex(of: ">") {
                let contentStart = block.index(after: tagEnd)
                let remainder = block[contentStart...]
                // Slice up to the message footer/info block so nested <div> tags inside the message never truncate links.
                let footerBoundary = remainder.range(of: "tgme_widget_message_footer")?.lowerBound
                    ?? remainder.range(of: "tgme_widget_message_reactions")?.lowerBound
                    ?? remainder.range(of: "tgme_widget_message_info")?.lowerBound
                    ?? remainder.endIndex
                body = String(remainder[..<footerBoundary])
            } else {
                body = block
            }
            let expanded = expandAnchorHrefs(in: body)
            let plain = stripHTML(expanded)
            guard !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let blockItems = extractResultsFromPlainText(
                plain,
                sourceName: sourceName,
                query: query,
                publishedAt: publishedAt,
                priorityWeight: priorityWeight
            )
            results.append(contentsOf: blockItems)
        }
        return results
    }

    /// Expands `<a href="URL">label</a>` inline so extraction codes adjacent to the link stay paired.
    private static func expandAnchorHrefs(in html: String) -> String {
        guard let regex = htmlAnchorRegex.regex else { return html }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        return regex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: "$2 $1 ")
    }

    /// Extracts all recognized cloud-drive / magnet share links & extraction codes from plain text.
    public static func extractResultsFromPlainText(
        _ text: String,
        sourceName: String,
        query: String,
        publishedAt: Date? = nil,
        priorityWeight: Int = 70
    ) -> [PanSearchResultItem] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let nsRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let matches = (broadLinkRegex.regex?.matches(in: trimmed, options: [], range: nsRange) ?? [])
        guard !matches.isEmpty else { return [] }

        let headline = inferHeadline(from: trimmed, fallback: query)
        let globalCode = extractExtractionCode(from: trimmed)
        var items: [PanSearchResultItem] = []

        for (index, match) in matches.enumerated() {
            guard let swiftRange = Range(match.range, in: trimmed) else { continue }
            var rawURL = String(trimmed[swiftRange])
            while let last = rawURL.last, trailingPunctuation.contains(last) {
                rawURL.removeLast()
            }
            guard let url = URL(string: rawURL) else { continue }
            let cloudKind = PanResourceCloudKind.infer(from: url)

            // Look for extraction code in the URL query or strictly before the next link (up to 48 chars).
            let urlCode = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name.lowercased() == "pwd" || $0.name.lowercased() == "code" })?.value
            let tailStart = swiftRange.upperBound
            let maxTailEnd = trimmed.index(
                tailStart,
                offsetBy: min(48, trimmed.distance(from: tailStart, to: trimmed.endIndex))
            )
            let tailEnd: String.Index
            if index + 1 < matches.count,
               let nextRange = Range(matches[index + 1].range, in: trimmed),
               nextRange.lowerBound >= tailStart, nextRange.lowerBound < maxTailEnd {
                tailEnd = nextRange.lowerBound
            } else {
                tailEnd = maxTailEnd
            }
            let fallbackGlobal = matches.count == 1 ? globalCode : nil
            let localCode = urlCode ?? extractExtractionCode(from: String(trimmed[tailStart..<tailEnd])) ?? fallbackGlobal
            let cleanCode = localCode?.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalCode = (cleanCode?.isEmpty == false) ? cleanCode : nil

            let tags = extractQualityTags(from: headline + " " + trimmed.prefix(240))
            let score = computeScore(
                title: headline,
                query: query,
                tags: tags,
                publishedAt: publishedAt,
                priorityWeight: priorityWeight
            )

            items.append(PanSearchResultItem(
                id: canonicalURLKey(for: url),
                title: headline,
                shareURL: url,
                extractionCode: finalCode,
                cloudKind: cloudKind,
                sourceName: sourceName,
                publishedAt: publishedAt,
                qualityTags: tags,
                images: [],
                relevanceScore: score
            ))
        }
        return items
    }

    /// Deduplicates by canonical URL, merges missing extraction codes / tags, applies logged-in boost, and sorts.
    public static func mergeAndRank(
        _ items: [PanSearchResultItem],
        query: String,
        loggedInProviders: Set<CloudDriveProvider> = [],
        boostLoggedIn: Bool = true
    ) -> [PanSearchResultItem] {
        let deduplicated = mergeItems(items)

        let scored: [PanSearchResultItem] = deduplicated.map { item in
            var bonus = 0.0
            if boostLoggedIn, let provider = item.provider, loggedInProviders.contains(provider) {
                bonus += 25.0
            }
            if item.cloudKind.supportsInAppTransferAndPlay {
                bonus += 8.0
            }
            guard bonus > 0 else { return item }
            return PanSearchResultItem(
                id: item.id,
                title: item.title,
                shareURL: item.shareURL,
                extractionCode: item.extractionCode,
                cloudKind: item.cloudKind,
                sourceName: item.sourceName,
                publishedAt: item.publishedAt,
                qualityTags: item.qualityTags,
                images: item.images,
                relevanceScore: item.relevanceScore + bonus
            )
        }

        return scored.sorted { lhs, rhs in
            if lhs.relevanceScore != rhs.relevanceScore {
                return lhs.relevanceScore > rhs.relevanceScore
            }
            let lTime = lhs.publishedAt?.timeIntervalSince1970 ?? 0
            let rTime = rhs.publishedAt?.timeIntervalSince1970 ?? 0
            return lTime > rTime
        }
    }

    private static func mergeItems(_ items: [PanSearchResultItem]) -> [PanSearchResultItem] {
        var byKey: [String: PanSearchResultItem] = [:]
        var seenSources: [String: Set<String>] = [:]
        var crossSourceBonus: [String: Double] = [:]
        for item in items {
            let key = item.id
            if let existing = byKey[key] {
                let mergedCode = existing.extractionCode ?? item.extractionCode
                let mergedDate: Date?
                switch (existing.publishedAt, item.publishedAt) {
                case let (a?, b?): mergedDate = max(a, b)
                case let (a?, nil): mergedDate = a
                case let (nil, b?): mergedDate = b
                case (nil, nil): mergedDate = nil
                }
                let mergedTags = Array(Set(existing.qualityTags + item.qualityTags)).sorted()
                let bestTitle = existing.title.count >= item.title.count ? existing.title : item.title
                // Award cross-source corroboration only for distinct sources and cap total bonus
                // so widely reposted old links do not drown out exclusive 4K releases.
                var sources = seenSources[key] ?? [existing.sourceName]
                let isNewSource = sources.insert(item.sourceName).inserted
                seenSources[key] = sources
                let previousBonus = crossSourceBonus[key] ?? 0
                let bonus: Double
                if isNewSource, previousBonus < 12.0 {
                    bonus = min(12.0, previousBonus + 2.0)
                    crossSourceBonus[key] = bonus
                } else {
                    bonus = previousBonus
                }
                let baseScore = max(existing.relevanceScore - previousBonus, item.relevanceScore)
                let bestScore = baseScore + bonus
                byKey[key] = PanSearchResultItem(
                    id: key,
                    title: bestTitle,
                    shareURL: existing.shareURL,
                    extractionCode: mergedCode,
                    cloudKind: existing.cloudKind != .other ? existing.cloudKind : item.cloudKind,
                    sourceName: existing.sourceName,
                    publishedAt: mergedDate,
                    qualityTags: mergedTags,
                    images: existing.images.isEmpty ? item.images : existing.images,
                    relevanceScore: bestScore
                )
            } else {
                byKey[key] = item
                seenSources[key] = [item.sourceName]
                crossSourceBonus[key] = 0
            }
        }

        return Array(byKey.values)
    }

    /// Extracts standard media quality / edition badges from a resource title or snippet.
    public static func extractQualityTags(from text: String) -> [String] {
        let upper = text.uppercased()
        var tags: [String] = []
        if upper.contains("4K") || upper.contains("2160P") || upper.contains("UHD") { tags.append("4K") }
        else if upper.contains("1080P") || upper.contains("FHD") { tags.append("1080P") }
        if upper.contains("REMUX") { tags.append("REMUX") }
        if upper.contains("杜比") || upper.contains("DV") || upper.contains("DOLBY") { tags.append("杜比视界") }
        if upper.contains("HDR") { tags.append("HDR") }
        if upper.contains("60FPS") || upper.contains("60帧") || upper.contains("高帧") { tags.append("60FPS") }
        if upper.contains("高码") || upper.contains("蓝光") || upper.contains("BLURAY") { tags.append("高码") }
        if text.contains("国粤") || text.contains("双语") || text.contains("国语") { tags.append("国语/双语") }
        if text.contains("中字") || text.contains("特效字幕") || text.contains("内封") { tags.append("中字") }
        if text.contains("全集") || text.contains("合集") || text.contains("完结") { tags.append("全集") }
        return tags
    }

    /// Canonical deduplication key stripping tracking query params while preserving share identity.
    public static func canonicalURLKey(for url: URL) -> String {
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "magnet" {
            if let range = url.absoluteString.range(of: "btih:", options: .caseInsensitive) {
                let hash = url.absoluteString[range.upperBound...].prefix(40).lowercased()
                return "magnet:\(hash)"
            }
            return url.absoluteString.lowercased()
        }
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = comps.host?.lowercased() else {
            return url.absoluteString.lowercased()
        }
        let cleanPath = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let surl = comps.queryItems?.first(where: { $0.name.lowercased() == "surl" })?.value, !surl.isEmpty {
            return "\(host)/s/\(surl)"
        }
        return "\(host)/\(cleanPath)"
    }

    // MARK: - Text & Date Helpers

    private static func extractExtractionCode(from text: String) -> String? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = extractionCodeRegex.regex?.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let codeRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[codeRange])
    }

    private static func extractTelegramTimestamp(from block: String) -> Date? {
        let range = NSRange(block.startIndex..<block.endIndex, in: block)
        guard let match = tgDateRegex.regex?.firstMatch(in: block, options: [], range: range),
              match.numberOfRanges > 1,
              let dateRange = Range(match.range(at: 1), in: block) else {
            return nil
        }
        return parseFlexibleDate(String(block[dateRange]))
    }

    private static func parseFlexibleDate(_ raw: Any?) -> Date? {
        if let num = raw as? NSNumber {
            let val = num.doubleValue
            if val > 1_000_000_000_000 { return Date(timeIntervalSince1970: val / 1000.0) }
            if val > 1_000_000_000 { return Date(timeIntervalSince1970: val) }
            return nil
        }
        guard let str = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty else {
            return nil
        }
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = isoFrac.date(from: str) { return d }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: str) { return d }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            df.dateFormat = fmt
            if let d = df.date(from: str) { return d }
        }
        return nil
    }

    private static func stripHTML(_ html: String) -> String {
        var source = html
        if !source.hasPrefix("<"), let orphanEnd = source.firstIndex(of: ">"), source[..<orphanEnd].contains("\"") {
            source = String(source[source.index(after: orphanEnd)...])
        }
        let withNewlines = source
            .replacingOccurrences(of: "<br>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<br/>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "<br />", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "</p>", with: "\n", options: .caseInsensitive)
            .replacingOccurrences(of: "</div>", with: "\n", options: .caseInsensitive)
        let range = NSRange(withNewlines.startIndex..<withNewlines.endIndex, in: withNewlines)
        let stripped = htmlTagRegex.regex?.stringByReplacingMatches(in: withNewlines, options: [], range: range, withTemplate: " ") ?? withNewlines
        return stripped
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    private static func inferHeadline(from plainText: String, fallback: String) -> String {
        let lines = plainText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                !line.isEmpty
                    && !line.lowercased().hasPrefix("http://")
                    && !line.lowercased().hasPrefix("https://")
                    && !line.lowercased().hasPrefix("magnet:")
                    && !line.hasPrefix("链接")
                    && !line.hasPrefix("提取码")
            }
        if let first = lines.first {
            return normalizeTitle(first, fallback: fallback)
        }
        return normalizeTitle(fallback, fallback: "网盘资源")
    }

    private static func normalizeTitle(_ raw: String, fallback: String) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return fallback }
        if collapsed.count > 96 {
            return String(collapsed.prefix(96)) + "…"
        }
        return collapsed
    }

    private static func computeScore(
        title: String,
        query: String,
        tags: [String],
        publishedAt: Date?,
        priorityWeight: Int
    ) -> Double {
        var score = Double(priorityWeight) * 0.4
        let lowerTitle = title.lowercased()
        let lowerQuery = query.lowercased()
        if lowerTitle.contains(lowerQuery) {
            score += 40.0
        } else {
            let tokens = lowerQuery.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            let matched = tokens.filter { !$0.isEmpty && lowerTitle.contains($0) }.count
            if !tokens.isEmpty {
                score += 28.0 * (Double(matched) / Double(tokens.count))
            }
        }
        if tags.contains("4K") { score += 12.0 }
        else if tags.contains("1080P") { score += 6.0 }
        if tags.contains("杜比视界") || tags.contains("HDR") { score += 5.0 }
        if tags.contains("REMUX") || tags.contains("高码") { score += 4.0 }
        if tags.contains("全集") { score += 4.0 }

        if let publishedAt {
            let ageDays = max(0, Date().timeIntervalSince(publishedAt) / 86_400.0)
            if ageDays <= 7 { score += 14.0 }
            else if ageDays <= 30 { score += 9.0 }
            else if ageDays <= 180 { score += 4.0 }
        }
        return score
    }
}
