import Foundation

/// Classified storage / share link family produced by `ShareLinkImportParser` (N03, P017).
public enum ShareLinkKind: String, Codable, Hashable, Sendable {
    case cloudShare
    case quarkPanShare
    case webDAV
    case cloudDeepLink
}

/// Structured import configuration extracted from a pasted share message, WebDAV URL, or deep link (N03).
public struct ParsedShareLinkConfig: Codable, Hashable, Sendable {
    public let kind: ShareLinkKind
    public let provider: CloudDriveProvider?
    public let originalInput: String
    public let normalizedURL: URL
    public let shareID: String?
    public let extractionCode: String?
    public let host: String?
    public let port: Int?
    public let path: String
    public let username: String?
    public let password: String?
    public let useTLS: Bool
    public let suggestedDisplayName: String

    public init(
        kind: ShareLinkKind,
        provider: CloudDriveProvider? = nil,
        originalInput: String,
        normalizedURL: URL,
        shareID: String? = nil,
        extractionCode: String? = nil,
        host: String? = nil,
        port: Int? = nil,
        path: String = "/",
        username: String? = nil,
        password: String? = nil,
        useTLS: Bool = true,
        suggestedDisplayName: String
    ) {
        self.kind = kind
        self.provider = provider
        self.originalInput = originalInput
        self.normalizedURL = normalizedURL
        self.shareID = shareID
        self.extractionCode = extractionCode
        self.host = host
        self.port = port
        self.path = path
        self.username = username
        self.password = password
        self.useTLS = useTLS
        self.suggestedDisplayName = suggestedDisplayName
    }
}

private final class ShareLinkRegexBox: @unchecked Sendable {
    let regex: NSRegularExpression
    init(_ pattern: String, options: NSRegularExpression.Options = [.caseInsensitive]) {
        self.regex = try! NSRegularExpression(pattern: pattern, options: options)
    }
}

/// Parses Quark Pan (`pan.quark.cn/s/...`), Baidu Pan (`pan.baidu.com/s/...`),
/// 123 Pan / Google Drive / OneDrive / Dropbox / Guangya share links + extraction codes,
/// WebDAV URLs with credentials, and `plozz://` cloud deep links into structured import configurations.
public enum ShareLinkImportParser {
    private static let urlRegex = ShareLinkRegexBox(
        #"(?:https?|davs?|webdavs?|plozz)://[^\s<>\"'\u3000\uFF0C\u3002\uFF1B]+"#
    )
    private static let extractionCodeRegex = ShareLinkRegexBox(
        #"(?:提取码|密码|访问码|口令|pwd|code)\s*[:：=]?\s*([A-Za-z0-9]{4,8})"#
    )
    private static let trailingPunctuation: Set<Character> = [
        ")", "]", "}", ",", ".", ";", "，", "。", "！", "」", "】", "）", "》", "”", "’"
    ]

    /// Parses the first valid share link, WebDAV URL, or cloud deep link found in `rawInput`.
    public static func parse(_ rawInput: String) -> ParsedShareLinkConfig? {
        parseAll(in: rawInput).first
    }

    /// Parses every recognized link inside a multi-line pasted clipboard block.
    public static func parseAll(in text: String) -> [ParsedShareLinkConfig] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let fullRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let matches = urlRegex.regex.matches(in: trimmed, options: [], range: fullRange)
        let globalCode = extractCodeFromText(trimmed)

        var results: [ParsedShareLinkConfig] = []
        var seenURLs: Set<String> = []

        for match in matches {
            guard let swiftRange = Range(match.range, in: trimmed) else { continue }
            var rawURL = String(trimmed[swiftRange])
            // Trim trailing ASCII & CJK closing punctuation commonly attached in clipboard messages (fixes B029).
            while let last = rawURL.last, trailingPunctuation.contains(last) {
                rawURL.removeLast()
            }
            guard let url = URL(string: rawURL), seenURLs.insert(url.absoluteString).inserted else {
                continue
            }
            // Restrict code lookup to text before next link. This prevents one link's code
            // from leaking across adjacent links while still accepting inline `URL 提取码: xxxx`.
            let tailStart = swiftRange.upperBound
            let nextLinkStart = matches.drop(while: { $0.range.location != match.range.location }).dropFirst().first?.range.location
            let tailEnd: String.Index
            if let nextLinkStart, let nextRange = Range(NSRange(location: nextLinkStart, length: 0), in: trimmed) {
                tailEnd = nextRange.lowerBound
            } else {
                tailEnd = trimmed.endIndex
            }
            let localCode = extractCodeFromText(String(trimmed[tailStart..<tailEnd])) ?? (matches.count == 1 ? globalCode : nil)

            if let parsed = classify(url: url, originalInput: trimmed, fallbackExtractionCode: localCode) {
                results.append(parsed)
            }
        }
        return results
    }

    private static func classify(
        url: URL,
        originalInput: String,
        fallbackExtractionCode: String?
    ) -> ParsedShareLinkConfig? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = comps.scheme?.lowercased(),
              let host = comps.host?.lowercased(), !host.isEmpty else {
            return nil
        }

        // 1. Plozz cloud deep links (`plozz://cloud/<provider>?...` or `plozz://import?...`)
        if scheme == "plozz" {
            return parseDeepLink(comps: comps, url: url, originalInput: originalInput, fallbackCode: fallbackExtractionCode)
        }

        // 2. Explicit WebDAV schemes (`dav://`, `davs://`, `webdav://`, `webdavs://`)
        if scheme == "dav" || scheme == "davs" || scheme == "webdav" || scheme == "webdavs" {
            return buildWebDAVConfig(comps: comps, originalInput: originalInput, useTLS: scheme.hasSuffix("s"))
        }

        // 3. Quark Pan share URLs (`pan.quark.cn/s/<pwd_id>`, `pan.quark.cn/g/<id>`)
        if host == "pan.quark.cn" || host.hasSuffix(".quark.cn") {
            return parseQuarkPanShare(comps: comps, url: url, originalInput: originalInput, fallbackCode: fallbackExtractionCode)
        }

        // 4. Baidu Pan share URLs (`pan.baidu.com/s/1xxx`, `yun.baidu.com/s/...`, `pan.baidu.com/share/init?surl=...`)
        if host == "pan.baidu.com" || host == "yun.baidu.com" {
            return parseBaiduPanShare(comps: comps, url: url, originalInput: originalInput, fallbackCode: fallbackExtractionCode)
        }

        // 5. 123 Pan share URLs (`123pan.com/s/...`, `123684.com/s/...`, `123865.com/s/...`, `123pan.cn/s/...`)
        if hostMatches(host, baseDomains: ["123pan.com", "123pan.cn", "123684.com", "123865.com", "123912.com"]) {
            let shareID = extractSegmentAfter("/s/", in: comps.path)
            let code = queryValue("pwd", in: comps) ?? queryValue("code", in: comps) ?? fallbackExtractionCode
            return ParsedShareLinkConfig(
                kind: .cloudShare,
                provider: .cloud123,
                originalInput: originalInput,
                normalizedURL: url,
                shareID: shareID,
                extractionCode: code,
                host: host,
                port: comps.port,
                path: comps.path.isEmpty ? "/" : comps.path,
                useTLS: scheme == "https",
                suggestedDisplayName: "123 云盘分享\(shareID.map { " (\($0))" } ?? "")"
            )
        }

        // 6. Guangya Cloud share URLs
        if hostMatches(host, baseDomains: ["guangya.cloud", "guangyapan.com"]) {
            let shareID = extractSegmentAfter("/s/", in: comps.path) ?? comps.path.split(separator: "/").last.map(String.init)
            let code = queryValue("pwd", in: comps) ?? queryValue("code", in: comps) ?? fallbackExtractionCode
            return ParsedShareLinkConfig(
                kind: .cloudShare,
                provider: .guangya,
                originalInput: originalInput,
                normalizedURL: url,
                shareID: shareID,
                extractionCode: code,
                host: host,
                port: comps.port,
                path: comps.path.isEmpty ? "/" : comps.path,
                useTLS: scheme == "https",
                suggestedDisplayName: "光鸭云盘分享"
            )
        }

        // 7. Google Drive share URLs (`/file/d/<id>`, `/drive/folders/<id>`, `?id=<id>`)
        if host == "drive.google.com" {
            let shareID = extractSegmentAfter("/d/", in: comps.path)
                ?? extractSegmentAfter("/folders/", in: comps.path)
                ?? queryValue("id", in: comps)
            return ParsedShareLinkConfig(
                kind: .cloudShare,
                provider: .googleDrive,
                originalInput: originalInput,
                normalizedURL: url,
                shareID: shareID,
                host: host,
                port: comps.port,
                path: comps.path.isEmpty ? "/" : comps.path,
                useTLS: true,
                suggestedDisplayName: "Google Drive 分享"
            )
        }

        // 8. OneDrive share URLs (`1drv.ms`, `onedrive.live.com`, `*.sharepoint.com`)
        if hostMatches(host, baseDomains: ["1drv.ms", "onedrive.live.com", "sharepoint.com"]) {
            let shareID = comps.path.split(separator: "/").last.map(String.init) ?? queryValue("resid", in: comps)
            return ParsedShareLinkConfig(
                kind: .cloudShare,
                provider: .oneDrive,
                originalInput: originalInput,
                normalizedURL: url,
                shareID: shareID,
                host: host,
                port: comps.port,
                path: comps.path.isEmpty ? "/" : comps.path,
                useTLS: true,
                suggestedDisplayName: "OneDrive 分享"
            )
        }

        // 9. Dropbox share URLs (`dropbox.com/s/...`, `dropbox.com/scl/fi/...`)
        if hostMatches(host, baseDomains: ["dropbox.com"]) {
            let shareID = extractSegmentAfter("/s/", in: comps.path)
                ?? extractSegmentAfter("/fi/", in: comps.path)
                ?? extractSegmentAfter("/fo/", in: comps.path)
            return ParsedShareLinkConfig(
                kind: .cloudShare,
                provider: .dropbox,
                originalInput: originalInput,
                normalizedURL: url,
                shareID: shareID,
                host: host,
                port: comps.port,
                path: comps.path.isEmpty ? "/" : comps.path,
                useTLS: true,
                suggestedDisplayName: "Dropbox 分享"
            )
        }

        // 10. HTTP/HTTPS WebDAV URLs (identified by embedded userinfo or `/dav` / `/webdav` path)
        if scheme == "http" || scheme == "https" {
            let lowerPath = comps.path.lowercased()
            if comps.user != nil || lowerPath.contains("/dav") || lowerPath.contains("/webdav") {
                return buildWebDAVConfig(comps: comps, originalInput: originalInput, useTLS: scheme == "https")
            }
        }

        return nil
    }

    private static func parseQuarkPanShare(
        comps: URLComponents,
        url: URL,
        originalInput: String,
        fallbackCode: String?
    ) -> ParsedShareLinkConfig? {
        let shareID = extractSegmentAfter("/s/", in: comps.path)
            ?? extractSegmentAfter("/g/", in: comps.path)
            ?? queryValue("pwd_id", in: comps)
        guard let shareID, !shareID.isEmpty else { return nil }
        let code = queryValue("pwd", in: comps) ?? queryValue("passcode", in: comps) ?? fallbackCode

        var normalized = URLComponents()
        normalized.scheme = "https"
        normalized.host = "pan.quark.cn"
        normalized.path = "/s/\(shareID)"
        if let code, !code.isEmpty {
            normalized.queryItems = [URLQueryItem(name: "pwd", value: code)]
        }

        return ParsedShareLinkConfig(
            kind: .quarkPanShare,
            provider: .quarkPan,
            originalInput: originalInput,
            normalizedURL: normalized.url ?? url,
            shareID: shareID,
            extractionCode: code,
            host: "pan.quark.cn",
            port: nil,
            path: normalized.path,
            useTLS: true,
            suggestedDisplayName: "夸克网盘分享 (\(shareID.prefix(8)))"
        )
    }

    private static func parseBaiduPanShare(
        comps: URLComponents,
        url: URL,
        originalInput: String,
        fallbackCode: String?
    ) -> ParsedShareLinkConfig {
        var shareID = extractSegmentAfter("/s/", in: comps.path)
        if shareID == nil, let surl = queryValue("surl", in: comps), !surl.isEmpty {
            shareID = surl.hasPrefix("1") ? surl : "1\(surl)"
        }
        let code = queryValue("pwd", in: comps) ?? fallbackCode

        var normalized = URLComponents()
        normalized.scheme = "https"
        normalized.host = "pan.baidu.com"
        if let shareID {
            normalized.path = "/s/\(shareID)"
        } else {
            normalized.path = comps.path.isEmpty ? "/" : comps.path
        }
        if let code, !code.isEmpty {
            normalized.queryItems = [URLQueryItem(name: "pwd", value: code)]
        }

        return ParsedShareLinkConfig(
            kind: .cloudShare,
            provider: .baiduPan,
            originalInput: originalInput,
            normalizedURL: normalized.url ?? url,
            shareID: shareID,
            extractionCode: code,
            host: "pan.baidu.com",
            port: nil,
            path: normalized.path,
            useTLS: true,
            suggestedDisplayName: "百度网盘分享\(shareID.map { " (\($0.prefix(8)))" } ?? "")"
        )
    }

    private static func buildWebDAVConfig(
        comps: URLComponents,
        originalInput: String,
        useTLS: Bool
    ) -> ParsedShareLinkConfig? {
        guard let host = comps.host, !host.isEmpty else { return nil }
        var normalized = URLComponents()
        normalized.scheme = useTLS ? "https" : "http"
        normalized.host = host
        normalized.port = comps.port
        normalized.path = comps.path.isEmpty ? "/" : comps.path
        guard let cleanURL = normalized.url else { return nil }

        // URLComponents.user and .password are already percent-decoded; avoid double-decoding passwords containing `%` (fixes B029).
        return ParsedShareLinkConfig(
            kind: .webDAV,
            provider: nil,
            originalInput: originalInput,
            normalizedURL: cleanURL,
            host: host,
            port: comps.port,
            path: normalized.path,
            username: comps.user,
            password: comps.password,
            useTLS: useTLS,
            suggestedDisplayName: "WebDAV (\(host))"
        )
    }

    private static func parseDeepLink(
        comps: URLComponents,
        url: URL,
        originalInput: String,
        fallbackCode: String?
    ) -> ParsedShareLinkConfig? {
        let host = comps.host?.lowercased() ?? ""
        let providerRaw = queryValue("provider", in: comps)
            ?? comps.path.split(separator: "/").first.map(String.init)
        let provider = providerRaw.flatMap { raw -> CloudDriveProvider? in
            if let exact = CloudDriveProvider(rawValue: raw.lowercased()) { return exact }
            return CloudDriveProvider.allCases.first { $0.transportIdentifier == raw.lowercased() }
        }
        let targetPath = queryValue("path", in: comps) ?? (comps.path.isEmpty ? "/" : comps.path)
        let shareID = queryValue("share_id", in: comps) ?? queryValue("id", in: comps)
        let code = queryValue("pwd", in: comps) ?? queryValue("code", in: comps) ?? fallbackCode
        let name = queryValue("name", in: comps) ?? provider?.displayName ?? "Plozz 云端导入 (\(host))"

        return ParsedShareLinkConfig(
            kind: .cloudDeepLink,
            provider: provider,
            originalInput: originalInput,
            normalizedURL: url,
            shareID: shareID,
            extractionCode: code,
            host: comps.host,
            port: comps.port,
            path: targetPath,
            username: queryValue("user", in: comps),
            password: queryValue("pass", in: comps),
            useTLS: true,
            suggestedDisplayName: name
        )
    }

    private static func extractCodeFromText(_ text: String) -> String? {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = extractionCodeRegex.regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let codeRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[codeRange])
    }

    private static func extractSegmentAfter(_ marker: String, in path: String) -> String? {
        guard let range = path.range(of: marker) else { return nil }
        let rest = path[range.upperBound...]
        let token = rest.split(separator: "/").first.map(String.init)
        return token?.isEmpty == false ? token : nil
    }

    private static func queryValue(_ name: String, in comps: URLComponents) -> String? {
        comps.queryItems?.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.value
    }

    private static func hostMatches(_ host: String, baseDomains: [String]) -> Bool {
        baseDomains.contains { host == $0 || host.hasSuffix(".\($0)") }
    }
}
