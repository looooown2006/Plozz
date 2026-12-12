import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

// MARK: - N052: Multi-Platform Danmaku Parser Extensions

/// Recognized danmaku payload dialect across major video platforms.
public enum DanmakuPlatformFormat: String, Codable, Hashable, CaseIterable, Sendable {
    case bilibiliXML
    case bilibiliJSON
    case danDanPlayJSON
    case acFunJSON
    case niconicoXML
    case niconicoJSON
    case genericJSON
    case ass
    case unknown
}

/// Extracted ASS override animation/karaoke metadata for rich subtitle-danmaku inspection.
public struct DanmakuASSTagMetadata: Equatable, Sendable {
    public let colorRGB: UInt32?
    public let alignment: Int?
    public let isMove: Bool
    public let isReverseMove: Bool
    public let posY: Double?
    public let fadeInMs: Int?
    public let fadeOutMs: Int?
    public let karaokeTotalCentiseconds: Int

    public init(
        colorRGB: UInt32? = nil,
        alignment: Int? = nil,
        isMove: Bool = false,
        isReverseMove: Bool = false,
        posY: Double? = nil,
        fadeInMs: Int? = nil,
        fadeOutMs: Int? = nil,
        karaokeTotalCentiseconds: Int = 0
    ) {
        self.colorRGB = colorRGB
        self.alignment = alignment
        self.isMove = isMove
        self.isReverseMove = isReverseMove
        self.posY = posY
        self.fadeInMs = fadeInMs
        self.fadeOutMs = fadeOutMs
        self.karaokeTotalCentiseconds = karaokeTotalCentiseconds
    }
}

/// Multi-platform parser extensions supporting Bilibili XML/JSON, AcFun JSON, Niconico XML/JSON,
/// DanDanPlay JSON, generic JSON, and ASS karaoke/move/fade tags with zero catastrophic backtracking.
public enum DanmakuPlatformParsers: Sendable {
    // Precompiled ASS inline tag regexes
    private static let assInlineBlockRegex = try? NSRegularExpression(pattern: #"\{([^{}]*)\}"#)
    private static let assColorRegex = try? NSRegularExpression(pattern: #"\\(?:1c|c)&H([0-9A-Fa-f]{2,8})&?"#)
    private static let assAlignmentRegex = try? NSRegularExpression(pattern: #"\\an([1-9])"#)
    private static let assMoveCoordsRegex = try? NSRegularExpression(pattern: #"\\move\(\s*([^,]+)\s*,\s*([^,]+)\s*,\s*([^,]+)\s*,\s*([^,)]+)"#)
    private static let assPosRegex = try? NSRegularExpression(pattern: #"\\pos\(\s*([^,]+)\s*,\s*([^)]+)\s*\)"#)
    private static let assFadeRegex = try? NSRegularExpression(pattern: #"\\fad\(\s*(\d+)\s*,\s*(\d+)\s*\)"#)
    private static let assKaraokeRegex = try? NSRegularExpression(pattern: #"\\(?:k|kf|ko|K)(\d+)"#)

    // Niconico named color table (subset covering all standard Niconico mail commands).
    private static let niconicoColors: [String: UInt32] = [
        "white": 0xFFFFFF,
        "red": 0xFF0000,
        "pink": 0xFF8080,
        "orange": 0xFFC000,
        "yellow": 0xFFFF00,
        "green": 0x00FF00,
        "cyan": 0x00FFFF,
        "blue": 0x0000FF,
        "purple": 0xC000FF,
        "black": 0x000000,
        "white2": 0xCCCC99,
        "niconicowhite": 0xCCCC99,
        "red2": 0xCC0033,
        "truered": 0xCC0033,
        "pink2": 0xFF33CC,
        "orange2": 0xFF6600,
        "passionorange": 0xFF6600,
        "yellow2": 0x999900,
        "madyellow": 0x999900,
        "green2": 0x00CC66,
        "elementalgreen": 0x00CC66,
        "cyan2": 0x00CCCC,
        "blue2": 0x3399FF,
        "marineblue": 0x3399FF,
        "purple2": 0x6633CC,
        "nobleviolet": 0x6633CC,
        "black2": 0x666666
    ]

    /// Decodes raw bytes using UTF-8 -> UTF-16 -> GB18030 -> ISO-Latin-1 fallback chain.
    public static func decodeTextWithFallback(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        #if canImport(CoreFoundation)
        let gb18030 = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
        if let gb = String(data: data, encoding: String.Encoding(rawValue: gb18030)) {
            return gb
        }
        #endif
        return String(data: data, encoding: .isoLatin1)
    }

    /// Parses any supported JSON object (already deserialized) into comments + detected dialect.
    public static func parseJSONObject(_ json: Any) -> (comments: [DanmakuComment], format: DanmakuPlatformFormat) {
        if let dict = json as? [String: Any] {
            // 1. DanDanPlay JSON: { "comments": [ { "p": "...", "m": "..." } ] }
            if let comments = dict["comments"] as? [[String: Any]] {
                return (parseDanDanJSON(comments), .danDanPlayJSON)
            }
            // 2. Bilibili JSON (dm_seg / elems): { "elems": [ { "progress": 12300, "mode": 1, "color": 16777215, "content": "..." } ] }
            if let elems = dict["elems"] as? [[String: Any]] {
                return (parseBilibiliJSON(elems), .bilibiliJSON)
            }
            if let dataDict = dict["data"] as? [String: Any],
               let elems = dataDict["elems"] as? [[String: Any]] {
                return (parseBilibiliJSON(elems), .bilibiliJSON)
            }
            // 3. AcFun JSON: { "danmakus": [ { "position": 12300, "mode": 1, "color": 16777215, "body": "..." } ] }
            //    or { "c": ..., "danmaku": [...] }
            if let acItems = (dict["danmakus"] as? [[String: Any]]) ?? (dict["danmaku"] as? [[String: Any]]) {
                return (parseAcFunJSON(acItems), .acFunJSON)
            }
            // 4. Niconico JSON v1/nvcomment: { "data": { "threads": [ { "comments": [ { "vposMs": 12300, "body": "...", "commands": [...] } ] } ] } }
            if let threads = (dict["threads"] as? [[String: Any]])
                ?? ((dict["data"] as? [String: Any])?["threads"] as? [[String: Any]]) {
                return (parseNiconicoJSONThreads(threads), .niconicoJSON)
            }
            return ([], .unknown)
        }

        if let array = json as? [[String: Any]] {
            // Check AcFun compact array [{ "c": "time,color,mode,size,uid,ts", "m": "text" }]
            if let first = array.first, first["c"] is String && first["m"] is String {
                return (parseAcFunCompactArray(array), .acFunJSON)
            }
            // Check Bilibili elems array [{ "progress": ..., "content": ... }]
            if let first = array.first, first["progress"] != nil && first["content"] is String {
                return (parseBilibiliJSON(array), .bilibiliJSON)
            }
            // Check Niconico flat chat array [{ "chat": { "vpos": ..., "content": ... } }]
            if let first = array.first, first["chat"] is [String: Any] {
                return (parseNiconicoFlatArray(array), .niconicoJSON)
            }
            return (parseGenericJSON(array), .genericJSON)
        }

        // AcFun nested 3-bucket array: [ [ {"c":"...","m":"..."} ], [...], [...] ]
        if let nested = json as? [[[String: Any]]] {
            var all: [DanmakuComment] = []
            for bucket in nested {
                all.append(contentsOf: parseAcFunCompactArray(bucket))
            }
            return (all, all.isEmpty ? .unknown : .acFunJSON)
        }

        return ([], .unknown)
    }

    // MARK: - Bilibili Fast Linear XML Parser (Fixes B054, CDATA-safe)

    /// Fast linear-scan Bilibili XML parser handling CDATA without corrupting `<!--` inside CDATA,
    /// supporting single/double quotes, reordered attributes, mode 6 reverse scroll, font size, and userIDHash.
    public static func parseBilibiliXML(_ xml: String) -> [DanmakuComment] {
        guard !xml.isEmpty else { return [] }
        let bytes = Array(xml.utf8)
        let count = bytes.count
        var i = 0
        var results: [DanmakuComment] = []
        results.reserveCapacity(min(32_768, max(64, count / 60)))

        while i < count {
            // Find next '<'
            guard bytes[i] == 0x3C else { // '<'
                i += 1
                continue
            }

            // Skip XML comment <!-- ... --> outside tags
            if i + 3 < count && bytes[i + 1] == 0x21 && bytes[i + 2] == 0x2D && bytes[i + 3] == 0x2D {
                i += 4
                while i + 2 < count {
                    if bytes[i] == 0x2D && bytes[i + 1] == 0x2D && bytes[i + 2] == 0x3E {
                        i += 3
                        break
                    }
                    i += 1
                }
                continue
            }

            // Match <d ...> or <D ...>
            guard i + 2 < count,
                  (bytes[i + 1] == 0x64 || bytes[i + 1] == 0x44), // 'd' / 'D'
                  isXMLWhitespace(bytes[i + 2]) else {
                i += 1
                continue
            }

            // Scan opening tag end '>' while respecting quoted attributes
            let attrStart = i + 2
            var tagEnd = attrStart
            var quote: UInt8 = 0
            while tagEnd < count {
                let b = bytes[tagEnd]
                if quote != 0 {
                    if b == quote { quote = 0 }
                } else {
                    if b == 0x22 || b == 0x27 { // " or '
                        quote = b
                    } else if b == 0x3E { // '>'
                        break
                    }
                }
                tagEnd += 1
            }
            guard tagEnd < count else { break }

            // Ignore self-closing <d .../>
            if tagEnd > attrStart && bytes[tagEnd - 1] == 0x2F {
                i = tagEnd + 1
                continue
            }

            let contentStart = tagEnd + 1
            var contentEnd = contentStart
            var isCDATA = false
            var cdataInnerStart = contentStart
            var cdataInnerEnd = contentStart

            // Skip leading whitespace before checking <![CDATA[
            var probe = contentStart
            while probe < count && isXMLWhitespace(bytes[probe]) {
                probe += 1
            }
            if hasPrefixBytes(bytes, at: probe, ascii: "<![CDATA[") {
                cdataInnerStart = probe + 9
                var cursor = cdataInnerStart
                var foundEnd = false
                while cursor + 2 < count {
                    if bytes[cursor] == 0x5D && bytes[cursor + 1] == 0x5D && bytes[cursor + 2] == 0x3E { // ]]>
                        cdataInnerEnd = cursor
                        cursor += 3
                        foundEnd = true
                        break
                    }
                    cursor += 1
                }
                if foundEnd && cdataInnerEnd >= cdataInnerStart {
                    isCDATA = true
                    contentEnd = findClosingDTag(bytes, from: cursor)
                } else {
                    contentEnd = -1
                }
            } else {
                contentEnd = findClosingDTag(bytes, from: contentStart)
            }

            guard contentEnd >= contentStart else {
                i = tagEnd + 1
                continue
            }

            let attrString = String(decoding: bytes[attrStart..<tagEnd], as: UTF8.self)
            if let pValue = extractXMLAttribute(named: "p", from: attrString) {
                let rawBody: String
                if isCDATA {
                    rawBody = String(decoding: bytes[cdataInnerStart..<cdataInnerEnd], as: UTF8.self)
                } else {
                    let rawSlice = String(decoding: bytes[contentStart..<contentEnd], as: UTF8.self)
                    rawBody = DanmakuService.unescapeXMLEntities(rawSlice)
                }

                let trimmedBody = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmedBody.isEmpty,
                   let comment = buildBilibiliComment(pAttribute: pValue, text: trimmedBody) {
                    results.append(comment)
                }
            }

            // Advance past </d>
            i = min(count, contentEnd + 4)
        }

        return results
    }

    // MARK: - Niconico XML Parser

    /// Parses Niconico `<chat vpos="1234" mail="184 red ue" user_id="abc">text</chat>` XML streams.
    public static func parseNiconicoXML(_ xml: String) -> [DanmakuComment] {
        guard xml.range(of: "<chat", options: [.caseInsensitive]) != nil else { return [] }
        let bytes = Array(xml.utf8)
        let count = bytes.count
        var i = 0
        var results: [DanmakuComment] = []

        while i + 5 < count {
            guard bytes[i] == 0x3C,
                  (bytes[i + 1] == 0x63 || bytes[i + 1] == 0x43),
                  (bytes[i + 2] == 0x68 || bytes[i + 2] == 0x48),
                  (bytes[i + 3] == 0x61 || bytes[i + 3] == 0x41),
                  (bytes[i + 4] == 0x74 || bytes[i + 4] == 0x54),
                  isXMLWhitespace(bytes[i + 5]) || bytes[i + 5] == 0x3E else {
                i += 1
                continue
            }

            let attrStart = i + 5
            var tagEnd = attrStart
            var quote: UInt8 = 0
            while tagEnd < count {
                let b = bytes[tagEnd]
                if quote != 0 {
                    if b == quote { quote = 0 }
                } else if b == 0x22 || b == 0x27 {
                    quote = b
                } else if b == 0x3E {
                    break
                }
                tagEnd += 1
            }
            guard tagEnd < count else { break }

            let contentStart = tagEnd + 1
            let contentEnd = findClosingTag(bytes, from: contentStart, asciiLower: "chat")
            guard contentEnd >= contentStart else {
                i = tagEnd + 1
                continue
            }

            let attrString = String(decoding: bytes[attrStart..<tagEnd], as: UTF8.self)
            let rawText = DanmakuService.unescapeXMLEntities(
                String(decoding: bytes[contentStart..<contentEnd], as: UTF8.self)
            ).trimmingCharacters(in: .whitespacesAndNewlines)

            if !rawText.isEmpty,
               let vposStr = extractXMLAttribute(named: "vpos", from: attrString),
               let vpos = Double(vposStr), vpos.isFinite, vpos >= 0 {
                let mail = extractXMLAttribute(named: "mail", from: attrString) ?? ""
                let userID = extractXMLAttribute(named: "user_id", from: attrString)
                let (mode, color, fontSize) = parseNiconicoCommands(mail.split(whereSeparator: \.isWhitespace).map(String.init))
                results.append(DanmakuComment(
                    timeSeconds: vpos / 100.0,
                    mode: mode,
                    colorRGB: color,
                    text: rawText,
                    userIDHash: userID,
                    fontSize: fontSize
                ))
            }

            i = min(count, contentEnd + 7)
        }
        return results
    }

    // MARK: - Bilibili JSON / AcFun JSON / Niconico JSON / DanDanPlay JSON / Generic JSON

    public static func parseBilibiliJSON(_ elems: [[String: Any]]) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        results.reserveCapacity(elems.count)
        for item in elems {
            guard let text = (item["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            guard let progressMs = extractStrictDouble(item["progress"]),
                  progressMs.isFinite, progressMs >= 0 else { continue }
            let modeVal = extractInt(item["mode"]) ?? 1
            let colorVal = extractUInt32(item["color"]) ?? 0xFFFFFF
            let fontSize = extractStrictDouble(item["fontsize"])
            let userHash = item["midHash"] as? String
            let idStr = (item["idStr"] as? String) ?? (item["id"].map { "\($0)" }) ?? UUID().uuidString
            results.append(DanmakuComment(
                id: idStr,
                timeSeconds: progressMs / 1000.0,
                mode: mapPlatformMode(modeVal),
                colorRGB: colorVal & 0xFFFFFF,
                text: text,
                userIDHash: userHash,
                fontSize: fontSize
            ))
        }
        return results
    }

    public static func parseAcFunJSON(_ items: [[String: Any]]) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        results.reserveCapacity(items.count)
        for item in items {
            let rawText = (item["body"] as? String) ?? (item["m"] as? String) ?? (item["text"] as? String)
            guard let text = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            let timeSeconds: TimeInterval
            if let posMs = extractStrictDouble(item["position"]), posMs.isFinite, posMs >= 0 {
                timeSeconds = posMs / 1000.0
            } else if let sec = extractStrictDouble(item["time"]), sec.isFinite, sec >= 0 {
                timeSeconds = sec
            } else {
                continue
            }
            let modeVal = extractInt(item["mode"]) ?? 1
            let colorVal = extractUInt32(item["color"]) ?? 0xFFFFFF
            let fontSize = extractStrictDouble(item["size"])
            let uid = (item["userId"].map { "\($0)" }) ?? (item["uid"] as? String)
            results.append(DanmakuComment(
                timeSeconds: timeSeconds,
                mode: mapPlatformMode(modeVal),
                colorRGB: colorVal & 0xFFFFFF,
                text: text,
                userIDHash: uid,
                fontSize: fontSize
            ))
        }
        return results
    }

    public static func parseAcFunCompactArray(_ items: [[String: Any]]) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        results.reserveCapacity(items.count)
        for item in items {
            guard let c = item["c"] as? String,
                  let text = (item["m"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            // AcFun compact format: "timeSeconds,colorRGB,mode,fontSize,uid,timestamp"
            let parts = c.split(separator: ",", omittingEmptySubsequences: false)
            guard let time = parts.first.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
                  time.isFinite, time >= 0 else { continue }
            let color = parts.count > 1 ? (UInt32(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0xFFFFFF) : 0xFFFFFF
            let modeVal = parts.count > 2 ? (Int(parts[2].trimmingCharacters(in: .whitespaces)) ?? 1) : 1
            let size = parts.count > 3 ? Double(parts[3].trimmingCharacters(in: .whitespaces)) : nil
            let uid = parts.count > 4 ? String(parts[4].trimmingCharacters(in: .whitespaces)) : nil
            results.append(DanmakuComment(
                timeSeconds: time,
                mode: mapPlatformMode(modeVal),
                colorRGB: color & 0xFFFFFF,
                text: text,
                userIDHash: (uid?.isEmpty == false) ? uid : nil,
                fontSize: size
            ))
        }
        return results
    }

    public static func parseNiconicoJSONThreads(_ threads: [[String: Any]]) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        for thread in threads {
            guard let comments = thread["comments"] as? [[String: Any]] else { continue }
            for item in comments {
                guard let text = (item["body"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !text.isEmpty else { continue }
                guard let vposMs = extractStrictDouble(item["vposMs"]), vposMs.isFinite, vposMs >= 0 else { continue }
                let commands = item["commands"] as? [String] ?? []
                let (mode, color, fontSize) = parseNiconicoCommands(commands)
                let uid = item["userId"] as? String
                let idStr = (item["id"] as? String) ?? UUID().uuidString
                results.append(DanmakuComment(
                    id: idStr,
                    timeSeconds: vposMs / 1000.0,
                    mode: mode,
                    colorRGB: color,
                    text: text,
                    userIDHash: uid,
                    fontSize: fontSize
                ))
            }
        }
        return results
    }

    public static func parseNiconicoFlatArray(_ items: [[String: Any]]) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        results.reserveCapacity(items.count)
        for wrapper in items {
            guard let chat = wrapper["chat"] as? [String: Any],
                  let text = (chat["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty,
                  let vpos = extractStrictDouble(chat["vpos"]), vpos.isFinite, vpos >= 0 else { continue }
            let mail = chat["mail"] as? String ?? ""
            let (mode, color, fontSize) = parseNiconicoCommands(mail.split(whereSeparator: \.isWhitespace).map(String.init))
            let uid = chat["user_id"] as? String
            results.append(DanmakuComment(
                timeSeconds: vpos / 100.0,
                mode: mode,
                colorRGB: color,
                text: text,
                userIDHash: uid,
                fontSize: fontSize
            ))
        }
        return results
    }

    public static func parseDanDanJSON(_ items: [[String: Any]]) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        results.reserveCapacity(items.count)
        for item in items {
            guard let p = item["p"] as? String,
                  let rawText = item["m"] as? String else { continue }
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let parts = p.split(separator: ",", omittingEmptySubsequences: false)
            guard let time = parts.first.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
                  time.isFinite, time >= 0 else { continue }
            let modeVal = parts.count > 1 ? (Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 1) : 1
            let colorVal = parts.count > 2 ? (UInt32(parts[2].trimmingCharacters(in: .whitespaces)) ?? 0xFFFFFF) : 0xFFFFFF
            let uid = parts.count > 3 ? String(parts[3].trimmingCharacters(in: .whitespaces)) : nil
            let cid = (item["cid"].map { "\($0)" }) ?? UUID().uuidString
            results.append(DanmakuComment(
                id: cid,
                timeSeconds: time,
                mode: mapPlatformMode(modeVal),
                colorRGB: colorVal & 0xFFFFFF,
                text: text,
                userIDHash: (uid?.isEmpty == false) ? uid : nil
            ))
        }
        return results
    }

    public static func parseGenericJSON(_ items: [[String: Any]]) -> [DanmakuComment] {
        var results: [DanmakuComment] = []
        results.reserveCapacity(items.count)
        for item in items {
            let rawText = (item["text"] as? String) ?? (item["m"] as? String) ?? (item["content"] as? String)
            guard let text = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            guard let time = extractStrictDouble(item["time"] ?? item["t"]),
                  time.isFinite, time >= 0 else { continue }
            let modeVal = extractInt(item["mode"]) ?? 1
            let colorVal = extractUInt32(item["color"]) ?? 0xFFFFFF
            let uid = (item["userId"] as? String) ?? (item["uid"] as? String) ?? (item["userIDHash"] as? String)
            let fontSize = extractStrictDouble(item["fontSize"] ?? item["size"])
            results.append(DanmakuComment(
                timeSeconds: time,
                mode: mapPlatformMode(modeVal),
                colorRGB: colorVal & 0xFFFFFF,
                text: text,
                userIDHash: uid,
                fontSize: fontSize
            ))
        }
        return results
    }

    // MARK: - ASS Inline Tag Extractor (Karaoke / Move / Fade / Color / Pos)

    /// Extracts override tags strictly from `{...}` blocks so literal text containing `\move(` is never misclassified.
    public static func extractASSTagMetadata(from rawText: String) -> DanmakuASSTagMetadata {
        guard rawText.contains("{"), let blockRegex = assInlineBlockRegex else {
            return DanmakuASSTagMetadata()
        }
        let ns = rawText as NSString
        let matches = blockRegex.matches(in: rawText, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return DanmakuASSTagMetadata() }

        var colorRGB: UInt32?
        var alignment: Int?
        var isMove = false
        var isReverseMove = false
        var posY: Double?
        var fadeInMs: Int?
        var fadeOutMs: Int?
        var karaokeCs = 0

        for blockMatch in matches where blockMatch.numberOfRanges >= 2 {
            let block = ns.substring(with: blockMatch.range(at: 1))
            let bNS = block as NSString
            let bRange = NSRange(location: 0, length: bNS.length)

            if colorRGB == nil, let colorRegex = assColorRegex,
               let m = colorRegex.firstMatch(in: block, range: bRange),
               m.numberOfRanges >= 2 {
                let hex = bNS.substring(with: m.range(at: 1))
                colorRGB = parseASSColorHex(hex)
            }

            if alignment == nil, let alignRegex = assAlignmentRegex,
               let m = alignRegex.firstMatch(in: block, range: bRange),
               m.numberOfRanges >= 2 {
                alignment = Int(bNS.substring(with: m.range(at: 1)))
            }

            if !isMove, let moveRegex = assMoveCoordsRegex,
               let m = moveRegex.firstMatch(in: block, range: bRange),
               m.numberOfRanges >= 5 {
                isMove = true
                if let x1 = Double(bNS.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)),
                   let x2 = Double(bNS.substring(with: m.range(at: 3)).trimmingCharacters(in: .whitespaces)),
                   x1.isFinite, x2.isFinite, x2 > x1 {
                    isReverseMove = true
                }
            }

            if posY == nil, let posRegex = assPosRegex,
               let m = posRegex.firstMatch(in: block, range: bRange),
               m.numberOfRanges >= 3 {
                posY = Double(bNS.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces))
            }

            if fadeInMs == nil, let fadeRegex = assFadeRegex,
               let m = fadeRegex.firstMatch(in: block, range: bRange),
               m.numberOfRanges >= 3 {
                fadeInMs = Int(bNS.substring(with: m.range(at: 1)))
                fadeOutMs = Int(bNS.substring(with: m.range(at: 2)))
            }

            if let kRegex = assKaraokeRegex {
                let kMatches = kRegex.matches(in: block, range: bRange)
                for km in kMatches where km.numberOfRanges >= 2 {
                    if let cs = Int(bNS.substring(with: km.range(at: 1))), cs > 0 {
                        // Saturating add prevents integer-overflow trap on malicious ASS karaoke tags (fixes DM-01).
                        let (sum, overflow) = karaokeCs.addingReportingOverflow(cs)
                        karaokeCs = overflow ? Int.max : sum
                    }
                }
            }
        }

        return DanmakuASSTagMetadata(
            colorRGB: colorRGB,
            alignment: alignment,
            isMove: isMove,
            isReverseMove: isReverseMove,
            posY: posY,
            fadeInMs: fadeInMs,
            fadeOutMs: fadeOutMs,
            karaokeTotalCentiseconds: karaokeCs
        )
    }

    /// Parses ASS hex color in `&HBBGGRR&`, `&HAABBGGRR&`, or short `&HRR&` form into `0xRRGGBB`.
    public static func parseASSColorHex(_ rawHex: String) -> UInt32? {
        var cleaned = rawHex.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("&H") || cleaned.hasPrefix("&h") {
            cleaned = String(cleaned.dropFirst(2))
        }
        if cleaned.hasSuffix("&") {
            cleaned = String(cleaned.dropLast())
        }
        guard !cleaned.isEmpty, cleaned.count <= 8, let val = UInt32(cleaned, radix: 16) else {
            return nil
        }
        // Lower 24 bits are always BBGGRR regardless of leading AA alpha byte.
        let bgr = val & 0xFFFFFF
        let b = (bgr >> 16) & 0xFF
        let g = (bgr >> 8) & 0xFF
        let r = bgr & 0xFF
        return (r << 16) | (g << 8) | b
    }

    // MARK: - Internal Helpers

    private static func mapPlatformMode(_ raw: Int) -> DanmakuMode {
        switch raw {
        case 4: return .bottom
        case 5: return .top
        case 6: return .reverse
        default: return .scroll
        }
    }

    private static func buildBilibiliComment(pAttribute: String, text: String) -> DanmakuComment? {
        // Bilibili p attribute: "time,mode,fontSize,color,timestamp,pool,userHash,dmid"
        let parts = pAttribute.split(separator: ",", omittingEmptySubsequences: false)
        guard let time = parts.first.flatMap({ Double($0.trimmingCharacters(in: .whitespaces)) }),
              time.isFinite, time >= 0 else {
            return nil
        }
        let modeVal = parts.count > 1 ? (Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 1) : 1
        let fontVal = parts.count > 2 ? Double(parts[2].trimmingCharacters(in: .whitespaces)) : nil
        let colorVal = parts.count > 3 ? (UInt32(parts[3].trimmingCharacters(in: .whitespaces)) ?? 0xFFFFFF) : 0xFFFFFF
        let userHash = parts.count > 6 ? String(parts[6].trimmingCharacters(in: .whitespaces)) : nil
        let dmid = parts.count > 7 ? String(parts[7].trimmingCharacters(in: .whitespaces)) : nil

        let resolvedID: String
        if let dmid, !dmid.isEmpty {
            resolvedID = dmid
        } else {
            resolvedID = UUID().uuidString
        }

        return DanmakuComment(
            id: resolvedID,
            timeSeconds: time,
            mode: mapPlatformMode(modeVal),
            colorRGB: colorVal & 0xFFFFFF,
            text: text,
            userIDHash: (userHash?.isEmpty == false) ? userHash : nil,
            fontSize: fontVal
        )
    }

    private static func parseNiconicoCommands(_ commands: [String]) -> (DanmakuMode, UInt32, Double?) {
        var mode: DanmakuMode = .scroll
        var color: UInt32 = 0xFFFFFF
        var fontSize: Double?
        for rawCmd in commands {
            let cmd = rawCmd.lowercased()
            switch cmd {
            case "ue": mode = .top
            case "shita": mode = .bottom
            case "naka": mode = .scroll
            case "big": fontSize = 26.0
            case "small": fontSize = 14.0
            case "medium": fontSize = 18.0
            default:
                if cmd.hasPrefix("#"), cmd.count == 7, let hex = UInt32(cmd.dropFirst(), radix: 16) {
                    color = hex & 0xFFFFFF
                } else if let mapped = niconicoColors[cmd] {
                    color = mapped
                }
            }
        }
        return (mode, color, fontSize)
    }

    @inline(__always)
    private static func isXMLWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
    }

    private static func hasPrefixBytes(_ bytes: [UInt8], at index: Int, ascii: String) -> Bool {
        let target = Array(ascii.utf8)
        guard index + target.count <= bytes.count else { return false }
        for k in 0..<target.count {
            if bytes[index + k] != target[k] { return false }
        }
        return true
    }

    private static func findClosingDTag(_ bytes: [UInt8], from start: Int) -> Int {
        let count = bytes.count
        var k = start
        while k + 3 < count {
            if bytes[k] == 0x3C && bytes[k + 1] == 0x2F &&
               (bytes[k + 2] == 0x64 || bytes[k + 2] == 0x44) &&
               bytes[k + 3] == 0x3E {
                return k
            }
            k += 1
        }
        return -1
    }

    private static func findClosingTag(_ bytes: [UInt8], from start: Int, asciiLower: String) -> Int {
        let target = Array(asciiLower.utf8)
        let len = target.count
        let count = bytes.count
        var k = start
        while k + len + 2 < count {
            if bytes[k] == 0x3C && bytes[k + 1] == 0x2F {
                var matched = true
                for j in 0..<len {
                    let b = bytes[k + 2 + j]
                    let lower = (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
                    if lower != target[j] {
                        matched = false
                        break
                    }
                }
                if matched && bytes[k + 2 + len] == 0x3E {
                    return k
                }
            }
            k += 1
        }
        return -1
    }

    private static func extractXMLAttribute(named name: String, from attrs: String) -> String? {
        let lowerTarget = name.lowercased()
        let chars = Array(attrs)
        let n = chars.count
        var i = 0
        while i < n {
            while i < n && chars[i].isWhitespace { i += 1 }
            let nameStart = i
            while i < n && !chars[i].isWhitespace && chars[i] != "=" { i += 1 }
            let attrName = String(chars[nameStart..<i]).lowercased()
            while i < n && chars[i].isWhitespace { i += 1 }
            guard i < n && chars[i] == "=" else {
                i += 1
                continue
            }
            i += 1
            while i < n && chars[i].isWhitespace { i += 1 }
            guard i < n else { break }
            let quote = chars[i]
            if quote == "\"" || quote == "'" {
                i += 1
                let valStart = i
                while i < n && chars[i] != quote { i += 1 }
                let val = String(chars[valStart..<i])
                if i < n { i += 1 }
                if attrName == lowerTarget {
                    return val
                }
            } else {
                let valStart = i
                while i < n && !chars[i].isWhitespace { i += 1 }
                let val = String(chars[valStart..<i])
                if attrName == lowerTarget {
                    return val
                }
            }
        }
        return nil
    }

    internal static func extractStrictDouble(_ raw: Any?) -> Double? {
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

    internal static func extractInt(_ raw: Any?) -> Int? {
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

    internal static func extractUInt32(_ raw: Any?) -> UInt32? {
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
}
