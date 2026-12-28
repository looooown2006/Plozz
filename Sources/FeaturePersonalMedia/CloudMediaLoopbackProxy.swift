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
        let cachedRedirect = isPlaylistURL ? nil : routes.validRedirectURL(for: routeToken)
        let targetURL = cachedRedirect ?? route.url
        let usedCachedRedirect = (cachedRedirect != nil)
        var upstream = URLRequest(url: targetURL)
        upstream.httpMethod = method
        var seedRequest = URLRequest(url: route.url)
        for key in ["Cookie", "Referer", "User-Agent", "Origin", "Authorization"] {
            if let value = route.headers.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value {
                seedRequest.setValue(value, forHTTPHeaderField: key)
                upstream.setValue(value, forHTTPHeaderField: key)
            }
        }
        if usedCachedRedirect {
            if let filtered = CloudDriveRedirectHeaderPolicy.apply(original: seedRequest, redirected: upstream) {
                upstream = filtered
            }
        }
        if isPlaylistURL {
            // OSS/PDS pre-signed .m3u8 URLs often reject HEAD/Range with 403; always fetch playlist body via GET.
            upstream.httpMethod = "GET"
            fetchPlaylist(upstream, routeToken: routeToken, sourceURL: route.url, headers: route.headers, accountID: route.accountID, clientMethod: method, connection: connection, routes: routes)
        } else {
            let emulateHead = (method == "HEAD") && Self.shouldEmulateHeadWithZeroByteRange(targetURL)
            if emulateHead {
                upstream.httpMethod = "GET"
                upstream.setValue((range?.isEmpty == false) ? range : "bytes=0-0", forHTTPHeaderField: "Range")
            } else if let range, !range.isEmpty {
                upstream.setValue(range, forHTTPHeaderField: "Range")
            }
            relay(
                upstream,
                routeToken: routeToken,
                originalURL: route.url,
                usedCachedRedirect: usedCachedRedirect,
                rangeHeader: range,
                headers: route.headers,
                accountID: route.accountID,
                routes: routes,
                connection: connection,
                fileName: requestedFileName,
                clientHeadOnly: method == "HEAD",
                emulatedHead: emulateHead
            )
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
        originalURL: URL,
        usedCachedRedirect: Bool,
        rangeHeader: String?,
        headers: [String: String],
        accountID: String?,
        routes: LoopbackRouteStore,
        connection: NWConnection,
        fileName: String = "",
        clientHeadOnly: Bool = false,
        emulatedHead: Bool = false
    ) {
        routes.recordRequest(for: routeToken, cacheHit: usedCachedRedirect)
        let relay = CloudMediaStreamRelay(
            connection: connection,
            routeToken: routeToken,
            originalURL: originalURL,
            sourceURL: request.url,
            usedCachedRedirect: usedCachedRedirect,
            rangeHeader: rangeHeader,
            headers: headers,
            accountID: accountID,
            routes: routes,
            fileName: fileName,
            clientHeadOnly: clientHeadOnly,
            emulatedHead: emulatedHead
        )
        LoopbackSharedStreamPool.shared.start(request: request, relay: relay)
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
        var resolvedRedirectURL: URL?
        var redirectExpiresAt: Date?
        var requestCount: Int = 0
        var redirectCacheHits: Int = 0
        var cancelledCount: Int = 0
        var errorCount: Int = 0
    }

    private let lock = NSLock()
    private var values: [String: Entry] = [:]
    private var tokenByDedupeKey: [String: String] = [:]
    private let maximumRoutes = 16_384
    private let lifetime: TimeInterval = 4 * 3600
    private let redirectTTL: TimeInterval = 15 * 60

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

    func validRedirectURL(for token: String) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = values[token],
              let target = entry.resolvedRedirectURL,
              let expires = entry.redirectExpiresAt,
              expires > Date() else {
            return nil
        }
        return target
    }

    func storeRedirectURL(_ target: URL, for token: String) {
        guard !token.isEmpty else { return }
        let scheme = target.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https", target.host != nil else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var entry = values[token] else { return }
        entry.resolvedRedirectURL = target
        entry.redirectExpiresAt = Date().addingTimeInterval(redirectTTL)
        values[token] = entry
    }

    func clearRedirectURL(for token: String) {
        guard !token.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard var entry = values[token] else { return }
        entry.resolvedRedirectURL = nil
        entry.redirectExpiresAt = nil
        values[token] = entry
    }

    func recordRequest(for token: String, cacheHit: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = values[token] else { return }
        entry.requestCount += 1
        if cacheHit { entry.redirectCacheHits += 1 }
        values[token] = entry
    }

    func recordOutcome(for token: String, cancelled: Bool, failed: Bool) -> (requests: Int, cacheHits: Int, cancelled: Int, errors: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard var entry = values[token] else { return nil }
        if cancelled { entry.cancelledCount += 1 }
        if failed { entry.errorCount += 1 }
        values[token] = entry
        let total = entry.requestCount
        if total > 0 && total % 50 == 0 {
            return (total, entry.redirectCacheHits, entry.cancelledCount, entry.errorCount)
        }
        return nil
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

/// Single shared HTTP/2 + TLS-pooled URLSession backing all loopback range requests (A1).
/// Each downstream NWConnection owns one `CloudMediaStreamRelay` keyed by `task.taskIdentifier`;
/// disconnecting a client cancels only its task without tearing down the shared session.
private final class LoopbackSharedStreamPool: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = LoopbackSharedStreamPool()

    private let lock = NSLock()
    private var relaysByTaskID: [Int: CloudMediaStreamRelay] = [:]
    private let delegateQueue: OperationQueue
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 8
        config.waitsForConnectivity = false
        return URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
    }()

    override private init() {
        let queue = OperationQueue()
        queue.name = "Plozz.CloudMediaLoopback.sharedPool"
        queue.maxConcurrentOperationCount = 4
        self.delegateQueue = queue
        super.init()
    }

    func start(request: URLRequest, relay: CloudMediaStreamRelay) {
        let task = session.dataTask(with: request)
        relay.setTask(task)
        lock.lock()
        relaysByTaskID[task.taskIdentifier] = relay
        lock.unlock()
        if relay.isConnectionCancelled() {
            task.cancel()
        } else {
            task.resume()
        }
    }

    private func relay(for task: URLSessionTask) -> CloudMediaStreamRelay? {
        lock.lock()
        defer { lock.unlock() }
        return relaysByTaskID[task.taskIdentifier]
    }

    private func removeRelay(for task: URLSessionTask) -> CloudMediaStreamRelay? {
        lock.lock()
        defer { lock.unlock() }
        return relaysByTaskID.removeValue(forKey: task.taskIdentifier)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let relay = relay(for: task) else { completionHandler(nil); return }
        relay.handleRedirect(task: task, response: response, newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let relay = relay(for: dataTask) else { completionHandler(.cancel); return }
        relay.handleResponse(dataTask: dataTask, response: response, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let relay = relay(for: dataTask) else { dataTask.cancel(); return }
        relay.handleData(dataTask: dataTask, data: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let relay = removeRelay(for: task) else { return }
        relay.handleCompletion(error: error)
    }
}

private final class CloudMediaStreamRelay: @unchecked Sendable {
    private static let maxPendingBytes = 2 * 1_024 * 1_024
    private static let maxPlaylistBytes = 8 * 1_024 * 1_024

    private let connection: NWConnection
    private let routeToken: String
    private let originalURL: URL
    private let sourceURL: URL?
    private let usedCachedRedirect: Bool
    private let rangeHeader: String?
    private let headers: [String: String]
    private let accountID: String?
    private let routes: LoopbackRouteStore
    private let lock = NSLock()
    private var responseSent = false
    private var handedOffToRetry = false
    private var didRecordHTTPError = false
    private let isOriginRetry: Bool
    private var pendingBytes = 0
    private var connectionDead = false
    private var playlistResponse: HTTPURLResponse?
    private var playlistData = Data()
    private var task: URLSessionDataTask?

    private let fileName: String
    private let isHeadRequest: Bool
    private let emulatedHead: Bool

    func setTask(_ task: URLSessionDataTask) {
        lock.lock(); defer { lock.unlock() }
        self.task = task
    }

    func isConnectionCancelled() -> Bool {
        lock.lock(); let dead = connectionDead; lock.unlock()
        if dead { return true }
        if case .cancelled = connection.state { return true }
        if case .failed = connection.state { return true }
        return false
    }

    private func cancelTask() {
        lock.lock()
        connectionDead = true
        let task = self.task
        lock.unlock()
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
        originalURL: URL,
        sourceURL: URL?,
        usedCachedRedirect: Bool = false,
        isOriginRetry: Bool = false,
        rangeHeader: String? = nil,
        headers: [String: String],
        accountID: String? = nil,
        routes: LoopbackRouteStore,
        fileName: String = "",
        clientHeadOnly: Bool = false,
        emulatedHead: Bool = false
    ) {
        self.connection = connection
        self.routeToken = routeToken
        self.originalURL = originalURL
        self.sourceURL = sourceURL
        self.usedCachedRedirect = usedCachedRedirect
        self.isOriginRetry = isOriginRetry
        self.rangeHeader = rangeHeader
        self.headers = headers
        self.accountID = accountID
        self.routes = routes
        self.fileName = fileName
        self.isHeadRequest = clientHeadOnly
        self.emulatedHead = emulatedHead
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

    func handleRedirect(task: URLSessionTask, response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        captureRotatedCookies(from: response)
        if !routeToken.isEmpty,
           [301, 302, 303, 307, 308].contains(response.statusCode),
           let target = request.url {
            routes.storeRedirectURL(target, for: routeToken)
        }
        let original = task.originalRequest ?? request
        completionHandler(CloudDriveRedirectHeaderPolicy.apply(original: original, redirected: request))
    }

    func handleResponse(dataTask: URLSessionDataTask, response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else { completionHandler(.cancel); return }
        captureRotatedCookies(from: http)

        // J3: If a cached 302 target expired (401/403/410) before anything was sent downstream,
        // clear the cache and retry once from the original URL.
        if usedCachedRedirect,
           !isOriginRetry,
           !hasSentResponse(),
           [401, 403, 410].contains(http.statusCode),
           !routeToken.isEmpty {
            lock.lock()
            let shouldRetry = !handedOffToRetry && !connectionDead
            if shouldRetry { handedOffToRetry = true }
            lock.unlock()
            if shouldRetry {
                routes.clearRedirectURL(for: routeToken)
                var retryRequest = URLRequest(url: originalURL)
                retryRequest.httpMethod = emulatedHead ? "GET" : (isHeadRequest ? "HEAD" : "GET")
                let latestHeaders = routes.get(routeToken)?.headers ?? headers
                for key in ["Cookie", "Referer", "User-Agent", "Origin", "Authorization"] {
                    if let value = latestHeaders.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value {
                        retryRequest.setValue(value, forHTTPHeaderField: key)
                    }
                }
                if emulatedHead {
                    retryRequest.setValue((rangeHeader?.isEmpty == false) ? rangeHeader : "bytes=0-0", forHTTPHeaderField: "Range")
                } else if let rangeHeader, !rangeHeader.isEmpty {
                    retryRequest.setValue(rangeHeader, forHTTPHeaderField: "Range")
                }
                let retryRelay = CloudMediaStreamRelay(
                    connection: connection,
                    routeToken: routeToken,
                    originalURL: originalURL,
                    sourceURL: originalURL,
                    usedCachedRedirect: false,
                    isOriginRetry: true,
                    rangeHeader: rangeHeader,
                    headers: latestHeaders,
                    accountID: accountID,
                    routes: routes,
                    fileName: fileName,
                    clientHeadOnly: isHeadRequest,
                    emulatedHead: emulatedHead
                )
                markResponseSent()
                LoopbackSharedStreamPool.shared.start(request: retryRequest, relay: retryRelay)
                completionHandler(.cancel)
                return
            }
        }

        let isPlaylist = http.value(forHTTPHeaderField: "Content-Type")?.lowercased().contains("mpegurl") == true
        if isPlaylist, (200...299).contains(http.statusCode), !isHeadRequest {
            playlistResponse = http
            completionHandler(.allow)
            return
        }
        markResponseSent()
        if http.statusCode >= 400 {
            if !routeToken.isEmpty {
                lock.lock()
                let firstHTTPError = !didRecordHTTPError
                didRecordHTTPError = true
                lock.unlock()
                if firstHTTPError, let summary = routes.recordOutcome(for: routeToken, cancelled: false, failed: true) {
                    plozzDebugLog("播放", "loopback 汇总", meta: [
                        "host": sourceURL?.host ?? "",
                        "requests": String(summary.requests),
                        "redirectHits": String(summary.cacheHits),
                        "cancelled": String(summary.cancelled),
                        "errors": String(summary.errors)
                    ])
                }
            }
            plozzDebugLog("播放", level: "error", "loopback upstream status", meta: ["host": sourceURL?.host ?? "", "status": String(http.statusCode)])
        } else if !routeToken.isEmpty {
            if let summary = routes.recordOutcome(for: routeToken, cancelled: false, failed: false) {
                plozzDebugLog("播放", "loopback 汇总", meta: [
                    "host": sourceURL?.host ?? "",
                    "requests": String(summary.requests),
                    "redirectHits": String(summary.cacheHits),
                    "cancelled": String(summary.cancelled),
                    "errors": String(summary.errors)
                ])
            }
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

    func handleData(dataTask: URLSessionDataTask, data: Data) {
        if playlistResponse != nil {
            guard playlistData.count <= Self.maxPlaylistBytes - data.count else {
                dataTask.cancel()
                return
            }
            playlistData.append(data)
            return
        }
        guard !data.isEmpty else { return }
        // A2: Strict pending-byte cap and immediate upstream cancel if downstream is dead.
        lock.lock()
        if connectionDead || pendingBytes + data.count > Self.maxPendingBytes {
            connectionDead = true
            lock.unlock()
            dataTask.cancel()
            connection.cancel()
            return
        }
        pendingBytes += data.count
        lock.unlock()

        dataTask.suspend()
        let chunkBytes = data.count
        connection.send(content: data, completion: .contentProcessed { [weak self, weak dataTask] error in
            guard let self else { dataTask?.cancel(); return }
            self.lock.lock()
            self.pendingBytes = max(0, self.pendingBytes - chunkBytes)
            let dead = self.connectionDead
            self.lock.unlock()
            if error != nil || dead {
                dataTask?.cancel()
                self.connection.cancel()
            } else {
                dataTask?.resume()
            }
        })
    }

    func handleCompletion(error: Error?) {
        let head = isHead()
        let sent = hasSentResponse()
        let handedOff: Bool = {
            lock.lock(); defer { lock.unlock() }
            return handedOffToRetry
        }()
        if handedOff {
            return
        }
        var delayedCancel = false
        if let error {
            let nsError = error as NSError
            let isCancelled = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
            if !routeToken.isEmpty {
                lock.lock()
                let alreadyCountedError = didRecordHTTPError
                lock.unlock()
                if isCancelled || !alreadyCountedError {
                    _ = routes.recordOutcome(for: routeToken, cancelled: isCancelled, failed: !isCancelled)
                }
            }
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
                return
            }
            CloudMediaLoopbackProxy.sendSimple(connection, status: 502, reason: "Bad Gateway")
            return
        }
        if !(head && sent) && !delayedCancel {
            if error != nil && sent {
                connection.cancel()
            } else {
                closeConnectionAfterFlush()
            }
        }
    }
}
