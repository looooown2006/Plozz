import Foundation
import Network
import MediaTransportCore
import MediaTransportCloudDrive

@MainActor
public final class CloudMediaLoopbackProxy {
    public static let shared = CloudMediaLoopbackProxy()

    private let routes = LoopbackRouteStore()
    private var listener: NWListener?
    private var port: UInt16?
    private var readyTask: Task<UInt16, Error>?

    private init() {}

    public func register(
        url: URL,
        headers: [String: String],
        preferredFileName: String? = nil,
        accountID: String? = nil
    ) async throws -> URL {
        try await startIfNeeded()
        let token = routes.registerOrReuse(url: url, headers: headers, accountID: accountID)
        let rawName = preferredFileName ?? url.lastPathComponent
        let safeName = Self.safePathComponent(rawName.isEmpty ? "media" : rawName)
        guard let port else { throw MediaTransportError.transport(code: 503) }
        return URL(string: "http://127.0.0.1:\(port)/media/\(token)/\(safeName)")!
    }

    private func startIfNeeded() async throws {
        if case .ready = listener?.state, port != nil { return }
        if let staleListener = listener {
            staleListener.cancel()
            listener = nil
            port = nil
        }
        if let readyTask {
            port = try await readyTask.value
            return
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let routes = self.routes
        listener.newConnectionHandler = { connection in
            Self.handle(connection, routes: routes)
        }
        self.listener = listener
        let task = Task { try await Self.startAndAwaitReady(listener, timeout: 5) }
        readyTask = task
        do {
            port = try await task.value
            readyTask = nil
            listener.stateUpdateHandler = { [weak self, weak listener] (state: NWListener.State) in
                switch state {
                case .failed, .cancelled, .waiting:
                    Task { @MainActor in
                        guard let self, self.listener === listener else { return }
                        self.port = nil
                        self.listener = nil
                    }
                default:
                    break
                }
            }
        } catch {
            listener.cancel()
            self.listener = nil
            readyTask = nil
            throw error
        }
    }

    nonisolated private static func startAndAwaitReady(_ listener: NWListener, timeout: TimeInterval) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let gate = ListenerReadyGate(continuation)
            // Attach handler before start so early .ready/.failed transitions are never missed.
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port, port.rawValue > 0 { gate.finish(.success(port.rawValue)) }
                    else { gate.finish(.failure(MediaTransportError.transport(code: 503))) }
                case .failed(let error): gate.finish(.failure(error))
                case .cancelled: gate.finish(.failure(MediaTransportError.transport(code: 503)))
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "Plozz.CloudMediaLoopback.listener"))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                gate.finish(.failure(URLError(.timedOut)))
            }
        }
    }

    nonisolated private static func handle(_ connection: NWConnection, routes: LoopbackRouteStore) {
        let queue = DispatchQueue(label: "Plozz.CloudMediaLoopback.connection")
        connection.stateUpdateHandler = { state in
            if case .cancelled = state { return }
            if case .failed = state { connection.cancel() }
        }
        connection.start(queue: queue)
        receiveRequest(connection, routes: routes, queue: queue, buffer: Data())
    }

    nonisolated private static func receiveRequest(_ connection: NWConnection, routes: LoopbackRouteStore, queue: DispatchQueue, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, complete, error in
            var requestData = buffer
            if let data { requestData.append(data) }
            guard error == nil, requestData.count <= 65_536 else { connection.cancel(); return }
            if let headerEnd = requestData.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = requestData[..<headerEnd.lowerBound]
                guard let request = String(data: headerData, encoding: .isoLatin1) else {
                    sendSimple(connection, status: 400, reason: "Bad Request"); return
                }
                serve(request, connection: connection, routes: routes)
            } else if complete {
                sendSimple(connection, status: 400, reason: "Bad Request")
            } else {
                receiveRequest(connection, routes: routes, queue: queue, buffer: requestData)
            }
        }
    }

    nonisolated private static func serve(_ requestText: String, connection: NWConnection, routes: LoopbackRouteStore) {
        let lines = requestText.components(separatedBy: "\r\n")
        guard let first = lines.first else { sendSimple(connection, status: 400, reason: "Bad Request"); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2, parts[0] == "GET" || parts[0] == "HEAD" else {
            sendSimple(connection, status: 405, reason: "Method Not Allowed"); return
        }
        let method = String(parts[0])
        let path = String(parts[1].split(separator: "?", maxSplits: 1).first ?? "")
        let pathParts = path.split(separator: "/")
        guard pathParts.count >= 3, pathParts[0] == "media" else {
            sendSimple(connection, status: 404, reason: "Not Found")
            return
        }
        let routeToken = String(pathParts[1])
        guard let route = routes.get(routeToken) else {
            sendSimple(connection, status: 404, reason: "Not Found")
            return
        }
        let requestedFileName = pathParts.count >= 3 ? String(pathParts[2]) : route.url.lastPathComponent
        var range: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            if String(line[..<colon]).caseInsensitiveCompare("Range") == .orderedSame {
                range = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let isPlaylistURL = route.url.pathExtension.lowercased() == "m3u8"
        var upstream = URLRequest(url: route.url)
        upstream.httpMethod = method
        for key in ["Cookie", "Referer", "User-Agent", "Origin", "Authorization"] {
            if let value = route.headers.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value {
                upstream.setValue(value, forHTTPHeaderField: key)
            }
        }
        if isPlaylistURL {
            // OSS/PDS pre-signed .m3u8 URLs often reject HEAD/Range with 403; always fetch playlist body via GET.
            upstream.httpMethod = "GET"
            fetchPlaylist(upstream, routeToken: routeToken, sourceURL: route.url, headers: route.headers, accountID: route.accountID, clientMethod: method, connection: connection, routes: routes)
        } else {
            let emulateHead = (method == "HEAD") && Self.shouldEmulateHeadWithZeroByteRange(route.url)
            if emulateHead {
                upstream.httpMethod = "GET"
                upstream.setValue((range?.isEmpty == false) ? range : "bytes=0-0", forHTTPHeaderField: "Range")
            } else if let range, !range.isEmpty {
                upstream.setValue(range, forHTTPHeaderField: "Range")
            }
            relay(upstream, routeToken: routeToken, headers: route.headers, accountID: route.accountID, routes: routes, connection: connection, fileName: requestedFileName, clientHeadOnly: method == "HEAD", emulatedHead: emulateHead)
        }
    }

    nonisolated private static func shouldEmulateHeadWithZeroByteRange(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        if host.hasSuffix(".pds.quark.cn")
            || host.hasSuffix(".drive.quark.cn")
            || host.hasSuffix(".baidupcs.com")
            || host == "d.pcs.baidu.com" {
            return true
        }
        let query = url.query?.lowercased() ?? ""
        return query.contains("x-oss-signature") || query.contains("ossaccesskeyid") || query.contains("auth_key")
    }

    nonisolated private static func fetchPlaylist(
        _ request: URLRequest,
        routeToken: String,
        sourceURL: URL,
        headers: [String: String],
        accountID: String?,
        clientMethod: String,
        connection: NWConnection,
        routes: LoopbackRouteStore
    ) {
        let headOnly = (clientMethod == "HEAD")
        Task {
            do {
                let (data, response) = try await CloudDriveHTTPPool.shared.streamingSession.data(for: request)
                guard let http = response as? HTTPURLResponse else { sendSimple(connection, status: 502, reason: "Bad Gateway"); return }
                let rotated = QuarkPanClient.extractRotatedAuthCookies(from: http)
                if !rotated.isEmpty {
                    routes.mergeRotatedCookies(rotated, for: routeToken)
                    if let accountID {
                        await QuarkPanClient.persistRotatedCookies(rotated, accountID: accountID)
                    }
                }
                guard (200...299).contains(http.statusCode) else {
                    if http.statusCode >= 400 {
                        plozzDebugLog("播放", level: "error", "loopback upstream status", meta: ["host": sourceURL.host ?? "", "status": String(http.statusCode)])
                    }
                    sendResponseHeaders(connection, status: http.statusCode, headers: http.allHeaderFields, contentLength: headOnly ? 0 : data.count, headOnly: headOnly)
                    if !headOnly {
                        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
                    }
                    return
                }
                let baseURL = response.url ?? sourceURL
                let text = String(decoding: data, as: UTF8.self)
                let latestHeaders = routes.get(routeToken)?.headers ?? headers
                let rewritten = try await rewritePlaylist(text, baseURL: baseURL, headers: latestHeaders, accountID: accountID, routes: routes)
                let body = Data(rewritten.utf8)
                var fields = Self.headersWithoutKeys(http.allHeaderFields, removing: ["Content-Type", "Content-Length", "Content-Range"])
                fields["Content-Type"] = "application/vnd.apple.mpegurl"
                fields["Content-Length"] = String(body.count)
                sendResponseHeaders(connection, status: http.statusCode, headers: fields, contentLength: body.count, headOnly: headOnly, fileName: "playlist.m3u8")
                if !headOnly {
                    connection.send(content: body, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
                }
                plozzDebugLog("播放", "loopback upstream", meta: ["host": sourceURL.host ?? "", "status": String(http.statusCode)])
            } catch {
                plozzDebugLog("播放", level: "error", "loopback upstream failed", meta: ["host": sourceURL.host ?? "", "error": error.localizedDescription])
                sendSimple(connection, status: 502, reason: "Bad Gateway")
            }
        }
    }

    nonisolated fileprivate static func rewritePlaylist(_ text: String, baseURL: URL, headers: [String: String], accountID: String? = nil, routes: LoopbackRouteStore) async throws -> String {
        var output: [String] = []
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                if trimmed.hasPrefix("#EXT-X-KEY:") || trimmed.hasPrefix("#EXT-X-MAP:") || trimmed.hasPrefix("#EXT-X-MEDIA:") {
                    output.append(try await rewriteURIAttributes(line, baseURL: baseURL, headers: headers, accountID: accountID, routes: routes))
                } else { output.append(line) }
            } else {
                output.append(try await registerURI(trimmed, baseURL: baseURL, headers: headers, accountID: accountID, routes: routes).absoluteString)
            }
        }
        return output.joined(separator: "\n")
    }

    nonisolated private static func rewriteURIAttributes(_ line: String, baseURL: URL, headers: [String: String], accountID: String?, routes: LoopbackRouteStore) async throws -> String {
        let pattern = #"URI="([^"]+)""#
        let regex = try NSRegularExpression(pattern: pattern)
        let matches = regex.matches(in: line, range: NSRange(line.startIndex..., in: line))
        var result = line
        for match in matches.reversed() {
            guard let range = Range(match.range(at: 1), in: result) else { continue }
            let raw = String(result[range])
            let local = try await registerURI(raw, baseURL: baseURL, headers: headers, accountID: accountID, routes: routes)
            result.replaceSubrange(range, with: local.absoluteString)
        }
        return result
    }

    nonisolated private static func registerURI(_ raw: String, baseURL: URL, headers: [String: String], accountID: String?, routes: LoopbackRouteStore) async throws -> URL {
        guard let url = URL(string: raw, relativeTo: baseURL)?.absoluteURL else { throw URLError(.badURL) }
        return try await shared.register(url: url, headers: headers, accountID: accountID)
    }

    nonisolated private static func relay(
        _ request: URLRequest,
        routeToken: String,
        headers: [String: String],
        accountID: String?,
        routes: LoopbackRouteStore,
        connection: NWConnection,
        fileName: String = "",
        clientHeadOnly: Bool = false,
        emulatedHead: Bool = false
    ) {
        let relay = CloudMediaStreamRelay(
            connection: connection,
            routeToken: routeToken,
            sourceURL: request.url,
            headers: headers,
            accountID: accountID,
            routes: routes,
            fileName: fileName,
            clientHeadOnly: clientHeadOnly,
            emulatedHead: emulatedHead
        )
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: relay, delegateQueue: { let queue = OperationQueue(); queue.maxConcurrentOperationCount = 1; return queue }())
        relay.setSession(session)
        let task = session.dataTask(with: request)
        relay.setTask(task)
        if case .cancelled = connection.state { task.cancel() } else { task.resume() }
    }

    nonisolated static func headersWithoutKeys(_ headers: [AnyHashable: Any], removing keys: [String]) -> [AnyHashable: Any] {
        var result: [AnyHashable: Any] = [:]
        for (key, value) in headers {
            if let keyString = key as? String,
               keys.contains(where: { $0.caseInsensitiveCompare(keyString) == .orderedSame }) {
                continue
            }
            result[key] = value
        }
        return result
    }

    nonisolated static func inferredMIMEType(for fileName: String) -> String? {
        let ext = URL(fileURLWithPath: fileName).pathExtension.lowercased()
        switch ext {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "ts", "m2ts": return "video/mp2t"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "avi": return "video/x-msvideo"
        case "flv": return "video/x-flv"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "aac": return "audio/aac"
        case "flac": return "audio/flac"
        case "wav": return "audio/wav"
        case "ogg", "opus": return "audio/ogg"
        default: return nil
        }
    }

    fileprivate nonisolated static func sendResponseHeaders(_ connection: NWConnection, status: Int, headers: [AnyHashable: Any], contentLength: Int?, headOnly: Bool, fileName: String = "") {
        let reason = HTTPURLResponse.localizedString(forStatusCode: status)
        var canonical: [String: (name: String, value: String)] = [:]
        let allowed = ["Content-Type", "Content-Length", "Content-Range", "Accept-Ranges"]
        for (rawKey, rawValue) in headers {
            guard let key = rawKey as? String,
                  let matched = allowed.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) else { continue }
            canonical[matched.lowercased()] = (matched, "\(rawValue)")
        }
        // Replace missing or generic binary MIME types so AVPlayer does not fail with -11828 Cannot Open.
        if (200...299).contains(status), !fileName.isEmpty, let inferred = inferredMIMEType(for: fileName) {
            let currentType = canonical["content-type"]?.value.lowercased() ?? ""
            if currentType.isEmpty || currentType.contains("octet-stream") || currentType == "binary/octet-stream" {
                canonical["content-type"] = ("Content-Type", inferred)
            }
        }
        if canonical["content-length"] == nil, let contentLength {
            canonical["content-length"] = ("Content-Length", "\(contentLength)")
        }
        if canonical["accept-ranges"] == nil && (status == 200 || status == 206) {
            canonical["accept-ranges"] = ("Accept-Ranges", "bytes")
        }
        var output = "HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\n"
        for headerName in allowed {
            if let pair = canonical[headerName.lowercased()] {
                output += "\(pair.name): \(pair.value)\r\n"
            }
        }
        output += "\r\n"
        connection.send(content: Data(output.utf8), completion: .contentProcessed { error in
            if error != nil || headOnly { connection.cancel() }
        })
    }

    fileprivate nonisolated static func sendSimple(_ connection: NWConnection, status: Int, reason: String) {
        let body = Data(reason.utf8)
        let header = Data("HTTP/1.1 \(status) \(reason)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        connection.send(content: header + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    nonisolated private static func safePathComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._"))
        return value.unicodeScalars.map { allowed.contains($0) ? String($0) : "_" }.joined()
    }
}

internal final class LoopbackRouteStore: @unchecked Sendable {
    struct Entry {
        let url: URL
        var headers: [String: String]
        let initialCookie: String
        let accountID: String?
        var createdAt: Date
    }

    private let lock = NSLock()
    private var values: [String: Entry] = [:]
    private var tokenByDedupeKey: [String: String] = [:]
    private let maximumRoutes = 16_384
    private let lifetime: TimeInterval = 4 * 3600

    func registerOrReuse(url: URL, headers: [String: String], accountID: String?) -> String {
        let sortedNonCookieSig = headers
            .filter { $0.key.caseInsensitiveCompare("Cookie") != .orderedSame }
            .sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "&")
        let callerCookie = headers.first(where: { $0.key.caseInsensitiveCompare("Cookie") == .orderedSame })?.value ?? ""
        let dedupeKey = "\(url.absoluteString)|\(accountID ?? "")|\(sortedNonCookieSig)"

        lock.lock()
        defer { lock.unlock() }
        pruneExpiredRoutes()
        if let existingToken = tokenByDedupeKey[dedupeKey],
           var entry = values[existingToken],
           Date().timeIntervalSince(entry.createdAt) < lifetime,
           entry.initialCookie == callerCookie {
            entry.createdAt = Date()
            values[existingToken] = entry
            return existingToken
        }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        if values.count >= maximumRoutes,
           let oldest = values.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
            values.removeValue(forKey: oldest)
        }
        values[token] = Entry(
            url: url,
            headers: headers,
            initialCookie: callerCookie,
            accountID: accountID,
            createdAt: Date()
        )
        tokenByDedupeKey[dedupeKey] = token
        return token
    }

    func get(_ key: String) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard var value = values[key], Date().timeIntervalSince(value.createdAt) < lifetime else {
            values.removeValue(forKey: key)
            return nil
        }
        value.createdAt = Date()
        values[key] = value
        return value
    }

    func mergeRotatedCookies(_ rotated: [String: String], for token: String) {
        guard !rotated.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var entry = values[token] else { return }
        let existing = entry.headers.first(where: { $0.key.caseInsensitiveCompare("Cookie") == .orderedSame })?.value ?? ""
        let merged = QuarkPanClient.mergeCookieHeader(existing, updated: rotated)
        if !merged.isEmpty, merged != existing {
            entry.headers["Cookie"] = merged
            entry.createdAt = Date()
            values[token] = entry
        }
    }

    private func pruneExpiredRoutes() {
        let cutoff = Date().addingTimeInterval(-lifetime)
        values = values.filter { $0.value.createdAt > cutoff }
        tokenByDedupeKey = tokenByDedupeKey.filter { values[$0.value] != nil }
    }
}

private final class ListenerReadyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private let continuation: CheckedContinuation<UInt16, Error>

    init(_ continuation: CheckedContinuation<UInt16, Error>) { self.continuation = continuation }

    func finish(_ result: Result<UInt16, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        lock.unlock()
        continuation.resume(with: result)
    }
}

private final class CloudMediaStreamRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let connection: NWConnection
    private let routeToken: String
    private let sourceURL: URL?
    private let headers: [String: String]
    private let accountID: String?
    private let routes: LoopbackRouteStore
    private let lock = NSLock()
    private var responseSent = false
    private var playlistResponse: HTTPURLResponse?
    private var playlistData = Data()
    weak var session: URLSession?
    var task: URLSessionDataTask?

    private let fileName: String
    private let isHeadRequest: Bool
    private let emulatedHead: Bool

    func setTask(_ task: URLSessionDataTask) {
        lock.lock(); defer { lock.unlock() }
        self.task = task
    }

    func setSession(_ session: URLSession) {
        lock.lock(); defer { lock.unlock() }
        self.session = session
    }

    private func cancelTask() {
        lock.lock(); let task = self.task; lock.unlock()
        task?.cancel()
    }

    private func isHead() -> Bool {
        isHeadRequest
    }

    private func markResponseSent() {
        lock.lock(); defer { lock.unlock() }
        responseSent = true
    }

    private func hasSentResponse() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return responseSent
    }

    private func closeConnectionAfterFlush() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in
            connection.cancel()
        })
    }

    init(
        connection: NWConnection,
        routeToken: String = "",
        sourceURL: URL?,
        headers: [String: String],
        accountID: String? = nil,
        routes: LoopbackRouteStore,
        fileName: String = "",
        clientHeadOnly: Bool = false,
        emulatedHead: Bool = false
    ) {
        self.connection = connection
        self.routeToken = routeToken
        self.sourceURL = sourceURL
        self.headers = headers
        self.accountID = accountID
        self.routes = routes
        self.fileName = fileName
        self.isHeadRequest = clientHeadOnly
        self.emulatedHead = emulatedHead
        super.init()
        connection.stateUpdateHandler = { [weak self] state in
            if case .cancelled = state { self?.cancelTask() }
            if case .failed = state { self?.cancelTask() }
        }
    }

    private func captureRotatedCookies(from response: HTTPURLResponse) {
        guard let responseURL = response.url ?? sourceURL,
              responseURL.scheme?.lowercased() == "https",
              let host = responseURL.host?.lowercased(),
              ["quark.cn", "uc.cn", "myquark.cn"].contains(where: { host == $0 || host.hasSuffix(".\($0)") }) else {
            return
        }
        let rotated = QuarkPanClient.extractRotatedAuthCookies(from: response)
        guard !rotated.isEmpty else { return }
        if !routeToken.isEmpty {
            routes.mergeRotatedCookies(rotated, for: routeToken)
        }
        if let accountID {
            Task {
                await QuarkPanClient.persistRotatedCookies(rotated, accountID: accountID)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        captureRotatedCookies(from: response)
        let original = task.originalRequest ?? request
        completionHandler(CloudDriveRedirectHeaderPolicy.apply(original: original, redirected: request))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        captureRotatedCookies(from: http)
        let isPlaylist = http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("mpegurl") == true
        if isPlaylist, (200...299).contains(http.statusCode), !isHeadRequest {
            playlistResponse = http
            completionHandler(.allow)
            return
        }
        markResponseSent()
        if http.statusCode >= 400 {
            plozzDebugLog("播放", level: "error", "loopback upstream status", meta: ["host": sourceURL?.host ?? "", "status": String(http.statusCode)])
        } else {
            plozzDebugLog("播放", "loopback upstream", meta: ["host": sourceURL?.host ?? "", "status": String(http.statusCode)])
        }
        if emulatedHead, (200...299).contains(http.statusCode) {
            var responseHeaders: [AnyHashable: Any] = [:]
            for (k, v) in http.allHeaderFields {
                if let ks = k as? String,
                   ks.caseInsensitiveCompare("Content-Range") == .orderedSame || ks.caseInsensitiveCompare("Content-Length") == .orderedSame {
                    continue
                }
                responseHeaders[k] = v
            }
            var totalLength: Int?
            if let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
               let totalStr = contentRange.split(separator: "/").last,
               let parsedTotal = Int(totalStr.trimmingCharacters(in: .whitespaces)) {
                totalLength = parsedTotal
            } else if http.expectedContentLength >= 0 {
                totalLength = Int(http.expectedContentLength)
            }
            if let totalLength {
                responseHeaders["Content-Length"] = String(totalLength)
            }
            CloudMediaLoopbackProxy.sendResponseHeaders(connection, status: 200, headers: responseHeaders, contentLength: totalLength, headOnly: true, fileName: fileName)
            completionHandler(.cancel)
            return
        }
        CloudMediaLoopbackProxy.sendResponseHeaders(connection, status: http.statusCode, headers: http.allHeaderFields, contentLength: http.expectedContentLength >= 0 ? Int(http.expectedContentLength) : nil, headOnly: isHeadRequest, fileName: fileName)
        completionHandler(isHeadRequest ? .cancel : .allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if playlistResponse != nil {
            guard playlistData.count <= 8 * 1_024 * 1_024 - data.count else {
                dataTask.cancel()
                return
            }
            playlistData.append(data)
            return
        }
        guard !data.isEmpty else { return }
        dataTask.suspend()
        connection.send(content: data, completion: .contentProcessed { [weak self, weak dataTask] error in
            guard let self else { dataTask?.cancel(); return }
            if error != nil { dataTask?.cancel(); self.connection.cancel() } else { dataTask?.resume() }
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let head = isHead()
        let sent = hasSentResponse()
        var delayedCancel = false
        if let error {
            let nsError = error as NSError
            let isCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
            if !isCancelled {
                plozzDebugLog("播放", level: "error", "loopback upstream failed", meta: [
                    "host": sourceURL?.host ?? "",
                    "code": String(nsError.code),
                    "error": error.localizedDescription
                ])
            }
            if !sent {
                CloudMediaLoopbackProxy.sendSimple(connection, status: 502, reason: "Bad Gateway")
                delayedCancel = true
            }
        }
        if error == nil, let response = playlistResponse {
            let text = String(decoding: playlistData, as: UTF8.self)
            let baseURL = response.url ?? sourceURL
            if let baseURL {
                let connection = self.connection
                let latestHeaders = routes.get(routeToken)?.headers ?? headers
                Task {
                    do {
                        let rewritten = try await CloudMediaLoopbackProxy.rewritePlaylist(text, baseURL: baseURL, headers: latestHeaders, accountID: accountID, routes: routes)
                        let body = Data(rewritten.utf8)
                        var responseHeaders = CloudMediaLoopbackProxy.headersWithoutKeys(response.allHeaderFields, removing: ["Content-Type", "Content-Length", "Content-Range"])
                        responseHeaders["Content-Type"] = "application/vnd.apple.mpegurl"
                        responseHeaders["Content-Length"] = String(body.count)
                        CloudMediaLoopbackProxy.sendResponseHeaders(connection, status: response.statusCode, headers: responseHeaders, contentLength: body.count, headOnly: false, fileName: "playlist.m3u8")
                        connection.send(content: body, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
                    } catch {
                        CloudMediaLoopbackProxy.sendSimple(connection, status: 502, reason: "Bad Gateway")
                    }
                }
                session.finishTasksAndInvalidate()
                return
            }
            CloudMediaLoopbackProxy.sendSimple(connection, status: 502, reason: "Bad Gateway")
            session.finishTasksAndInvalidate()
            return
        }
        if !(head && sent) && !delayedCancel {
            if error != nil && sent {
                connection.cancel()
            } else {
                closeConnectionAfterFlush()
            }
        }
        session.finishTasksAndInvalidate()
    }
}
