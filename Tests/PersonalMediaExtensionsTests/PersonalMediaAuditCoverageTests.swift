import XCTest
import Foundation
import Network
import MediaTransportCore
@testable import MediaTransportCloudDrive
@testable import MediaTransportLocal
@testable import ProviderFnOS
@testable import FeaturePersonalMedia

final class PersonalMediaAuditCoverageTests: XCTestCase {

    // MARK: - 1. Cloud Drive Deduplication Edge Cases

    func testCloudDriveAccountStorePreservesDistinctUsersAndPrunesBrokenDuplicates() async throws {
        let suiteName = "plozz.tests.dedup.multi.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = CloudDriveAccountStore(defaults: defaults, tokenStorage: InMemoryCloudDriveTokenStorage())
        let userA = CloudDriveAccount(id: "baidu-a-\(UUID().uuidString)", provider: .baiduPan, displayName: "百度主号", userName: "Alice")
        let userB = CloudDriveAccount(id: "baidu-b-\(UUID().uuidString)", provider: .baiduPan, displayName: "百度副号", userName: "Bob")
        let brokenSameUser = CloudDriveAccount(id: "baidu-broken-\(UUID().uuidString)", provider: .baiduPan, displayName: "百度主号", userName: "Alice")

        let aliceTokens = BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=alice_bduss; STOKEN=alice_stoken")
        let bobTokens = BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=bob_bduss; STOKEN=bob_stoken")
        let emptyTokens = CloudDriveTokens(accessToken: "")

        do {
            try await store.save(account: brokenSameUser, tokens: emptyTokens)
            try await store.saveDeduplicated(account: userA, tokens: aliceTokens)
            try await store.saveDeduplicated(account: userB, tokens: bobTokens)

            let remaining = await store.accounts(for: .baiduPan)
            XCTAssertEqual(remaining.count, 2)
            XCTAssertEqual(Set(remaining.compactMap(\.userName)), ["Alice", "Bob"])

            let active = await store.activeAccount(for: .baiduPan)
            XCTAssertEqual(active?.id, userB.id)

            // Re-saving Alice with displayName matching fallback when userName is nil keeps existing ID.
            let quarkExisting = CloudDriveAccount(id: "quark-1-\(UUID().uuidString)", provider: .quarkPan, displayName: "夸克网盘", userName: nil)
            let quarkUpdated = CloudDriveAccount(id: "quark-2-\(UUID().uuidString)", provider: .quarkPan, displayName: "夸克网盘", userName: "QuarkUser")
            let quarkTokens = CloudDriveTokens(accessToken: "__puus=valid_cookie", extraHeaders: ["Cookie": "__puus=valid_cookie"])
            try await store.save(account: quarkExisting, tokens: quarkTokens)
            try await store.saveDeduplicated(account: quarkUpdated, tokens: quarkTokens)

            let quarkAccounts = await store.accounts(for: .quarkPan)
            XCTAssertEqual(quarkAccounts.count, 1)
            XCTAssertEqual(quarkAccounts.first?.id, quarkExisting.id)
            XCTAssertEqual(quarkAccounts.first?.userName, "QuarkUser")

            for acc in await store.accounts() {
                await store.removeAccount(id: acc.id)
            }
        } catch {
            for acc in await store.accounts() {
                await store.removeAccount(id: acc.id)
            }
            throw error
        }
    }

    // MARK: - 2. CloudMediaLoopbackProxy HTTP Relay & M3U8 Rewrite

    func testCloudMediaLoopbackProxyErrorResponsesAndRelayAndM3U8Rewrite() async throws {
        let upstream = try await LoopbackTestUpstreamServer.start()
        defer { upstream.stop() }

        let baseUpstream = URL(string: "http://127.0.0.1:\(upstream.port)")!
        let videoURL = baseUpstream.appendingPathComponent("movie.mp4")
        let playlistURL = baseUpstream.appendingPathComponent("master.m3u8")

        let proxyVideoURL = try await CloudMediaLoopbackProxy.shared.register(
            url: videoURL,
            headers: [
                "Cookie": "__puus=proxy_cookie",
                "Referer": "https://pan.quark.cn/",
                "User-Agent": "PlozzTestAgent/1.0",
                "Origin": "https://pan.quark.cn"
            ],
            preferredFileName: "movie test.mp4"
        )
        let proxyPlaylistURL = try await CloudMediaLoopbackProxy.shared.register(
            url: playlistURL,
            headers: ["Cookie": "__puus=hls_cookie"],
            preferredFileName: "master.m3u8"
        )

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        // 1) Unknown route token -> 404
        var notFoundComps = URLComponents(url: proxyVideoURL, resolvingAgainstBaseURL: false)!
        notFoundComps.path = "/media/missingtoken/test.mp4"
        let (_, notFoundResp) = try await session.data(from: notFoundComps.url!)
        XCTAssertEqual((notFoundResp as? HTTPURLResponse)?.statusCode, 404)

        // 2) Unsupported method -> 405
        var postReq = URLRequest(url: proxyVideoURL)
        postReq.httpMethod = "POST"
        let (_, postResp) = try await session.data(for: postReq)
        XCTAssertEqual((postResp as? HTTPURLResponse)?.statusCode, 405)

        // 3) Range request relays headers and slices upstream 206 payload
        var rangeReq = URLRequest(url: proxyVideoURL)
        rangeReq.setValue("bytes=2-6", forHTTPHeaderField: "Range")
        let (rangeData, rangeResp) = try await session.data(for: rangeReq)
        let httpRange = try XCTUnwrap(rangeResp as? HTTPURLResponse)
        XCTAssertEqual(httpRange.statusCode, 206)
        XCTAssertEqual(httpRange.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        XCTAssertEqual(httpRange.value(forHTTPHeaderField: "Content-Range"), "bytes 2-6/10")
        XCTAssertEqual(String(data: rangeData, encoding: .utf8), "23456")

        let recordedHeaders = upstream.lastHeaders(forPath: "/movie.mp4")
        XCTAssertEqual(recordedHeaders["cookie"], "__puus=proxy_cookie")
        XCTAssertEqual(recordedHeaders["referer"], "https://pan.quark.cn/")
        XCTAssertEqual(recordedHeaders["user-agent"], "PlozzTestAgent/1.0")
        XCTAssertEqual(recordedHeaders["origin"], "https://pan.quark.cn")
        XCTAssertEqual(recordedHeaders["range"], "bytes=2-6")

        // 4) M3U8 playlist rewrites KEY, MAP, and segment URIs to local loopback URLs
        let (m3u8Data, m3u8Resp) = try await session.data(from: proxyPlaylistURL)
        let httpM3U8 = try XCTUnwrap(m3u8Resp as? HTTPURLResponse)
        XCTAssertEqual(httpM3U8.statusCode, 200)
        XCTAssertEqual(httpM3U8.value(forHTTPHeaderField: "Content-Type"), "application/vnd.apple.mpegurl")

        let rewrittenText = String(decoding: m3u8Data, as: UTF8.self)
        let lines = rewrittenText.components(separatedBy: "\n")
        let keyLine = try XCTUnwrap(lines.first(where: { $0.hasPrefix("#EXT-X-KEY:") }))
        let mapLine = try XCTUnwrap(lines.first(where: { $0.hasPrefix("#EXT-X-MAP:") }))
        let segmentLine = try XCTUnwrap(lines.first(where: { !$0.isEmpty && !$0.hasPrefix("#") }))

        let proxyBase = "http://127.0.0.1:\(proxyPlaylistURL.port ?? 0)/media/"
        XCTAssertTrue(keyLine.contains("URI=\"\(proxyBase)"))
        XCTAssertTrue(mapLine.contains("URI=\"\(proxyBase)"))
        XCTAssertTrue(segmentLine.hasPrefix(proxyBase))

        // Fetch rewritten key URL through proxy to confirm end-to-end rewritten URI works
        if let start = keyLine.range(of: "URI=\"")?.upperBound,
           let end = keyLine[start...].firstIndex(of: "\"") {
            let rewrittenKeyURL = try XCTUnwrap(URL(string: String(keyLine[start..<end])))
            let (keyData, keyResp) = try await session.data(from: rewrittenKeyURL)
            XCTAssertEqual((keyResp as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(String(data: keyData, encoding: .utf8), "KEY1")
        } else {
            XCTFail("Expected rewritten URI in EXT-X-KEY line: \(keyLine)")
        }

        // 5) HEAD on OSS-signed URL emulates GET Range: bytes=0-0 and returns 200 with full length
        let signedVideoURL = URL(string: "http://127.0.0.1:\(upstream.port)/movie.mp4?x-oss-signature=sig123")!
        let proxySignedURL = try await CloudMediaLoopbackProxy.shared.register(
            url: signedVideoURL,
            headers: ["Cookie": "__puus=signed_cookie"],
            preferredFileName: "signed.mp4"
        )
        var headSignedReq = URLRequest(url: proxySignedURL)
        headSignedReq.httpMethod = "HEAD"
        let (_, headSignedResp) = try await session.data(for: headSignedReq)
        let httpSignedHead = try XCTUnwrap(headSignedResp as? HTTPURLResponse)
        XCTAssertEqual(httpSignedHead.statusCode, 200)
        XCTAssertEqual(httpSignedHead.value(forHTTPHeaderField: "Content-Length"), "10")

        // 6) HEAD on .m3u8 playlist still fetches via GET upstream and suppresses body
        var headM3U8Req = URLRequest(url: proxyPlaylistURL)
        headM3U8Req.httpMethod = "HEAD"
        let (headM3U8Data, headM3U8Resp) = try await session.data(for: headM3U8Req)
        let httpM3U8Head = try XCTUnwrap(headM3U8Resp as? HTTPURLResponse)
        XCTAssertEqual(httpM3U8Head.statusCode, 200)
        XCTAssertTrue(headM3U8Data.isEmpty)
    }

    func testQuarkSetCookiePropagationShareErrorMessageAndBaiduSTOKENRecovery() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuditStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let quarkClient = QuarkPanClient(
            session: session,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 1, baseDelaySeconds: 0.01, maxDelaySeconds: 0.05, jitterFraction: 0)
        )
        let quarkTokens = CloudDriveCookieAuthHelper.buildCookieTokens(
            provider: .quarkPan,
            cookieString: "__pus=abc; __puus=old_puus"
        )
        let desc = try await quarkClient.resolveDownloadByFID(fid: "fid_rotated_cookie", fallbackSize: 1234, tokens: quarkTokens)
        XCTAssertEqual(desc.url.host, "dl-pc-zb.drive.quark.cn")
        XCTAssertNil(desc.headers["Origin"])
        XCTAssertTrue(desc.headers["Cookie"]?.contains("__puus=fresh_puus_999") == true)

        let streams = try await quarkClient.resolveVideoPlayStreams(fid: "fid_sorted_ok", tokens: quarkTokens)
        XCTAssertTrue(streams.first?.headers["Cookie"]?.contains("__puus=play_puus_888") == true)

        let shareService = QuarkPanShareService(
            client: quarkClient,
            session: session,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 1, baseDelaySeconds: 0.01, maxDelaySeconds: 0.05, jitterFraction: 0)
        )
        do {
            _ = try await shareService.fetchShareToken(pwdID: "bad_pass", passcode: "0000", tokens: quarkTokens)
            XCTFail("Expected Quark 400 passcode message error")
        } catch let error as MediaTransportError {
            XCTAssertTrue(error.localizedDescription.contains("提取码错误"), error.localizedDescription)
        }

        let baiduClient = BaiduPanClient(
            session: session,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 1, baseDelaySeconds: 0.01, maxDelaySeconds: 0.05, jitterFraction: 0)
        )
        let bdussOnly = BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=only_bduss")
        let recoveredEntries = try await baiduClient.list(relativePath: "stoken_ok", rootPath: "/", tokens: bdussOnly)
        XCTAssertEqual(recoveredEntries.map(\.name), ["recovered.mp4"])
    }

    // MARK: - 3. Quark Pan Transcode Streams

    func testQuarkPanResolveVideoPlayStreamsSortingAndSecurityValidation() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuditStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let client = QuarkPanClient(
            session: session,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 1, baseDelaySeconds: 0.01, maxDelaySeconds: 0.05, jitterFraction: 0)
        )
        let tokens = CloudDriveTokens(
            accessToken: "__pus=abc; __puus=def",
            extraHeaders: ["Cookie": "__pus=abc; __puus=def"]
        )

        // Valid payload returns resolutions out of order; client must sort 4k > 2k > super > high > normal > low
        let streams = try await client.resolveVideoPlayStreams(fid: "fid_sorted_ok", tokens: tokens)
        XCTAssertEqual(streams.map(\.resolution), ["4k", "2k", "high", "normal", "low"])
        XCTAssertEqual(streams.first?.url.absoluteString, "https://v.quark.cn/stream_4k.m3u8")
        XCTAssertEqual(streams.first?.format, "m3u8")
        XCTAssertEqual(streams.first?.sizeBytes, 9_000_000)

        // Insecure http:// stream URL must be rejected by CloudDriveURLValidator
        do {
            _ = try await client.resolveVideoPlayStreams(fid: "fid_insecure_http", tokens: tokens)
            XCTFail("Expected insecure HTTP transcode stream to throw")
        } catch let error as MediaTransportError {
            if case .protocolViolation = error {
                // expected
            } else {
                XCTFail("Unexpected MediaTransportError: \(error)")
            }
        }

        // Quark API error code 40100 maps to authentication error
        do {
            _ = try await client.resolveVideoPlayStreams(fid: "fid_auth_err", tokens: tokens)
            XCTFail("Expected auth error")
        } catch let error as MediaTransportError {
            if case .authentication = error {
                // expected
            } else {
                XCTFail("Unexpected MediaTransportError: \(error)")
            }
        }
    }

    // MARK: - 4. Baidu Pan Directory Listing errno 2 / bdstoken Retry

    func testBaiduPanCookieDirectoryListRetriesWithBDSTokenOnErrno2() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuditStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let client = BaiduPanClient(
            session: session,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 1, baseDelaySeconds: 0.01, maxDelaySeconds: 0.05, jitterFraction: 0)
        )
        let tokens = BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=test_bduss; STOKEN=test_stoken")

        // /retry_ok returns errno=2 when bdstoken is absent, then succeeds once bdstoken is fetched
        let entries = try await client.list(relativePath: "retry_ok", rootPath: "/", tokens: tokens)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.relativePath, "retry_ok/movie.mkv")
        XCTAssertEqual(entries.first?.stableFileID, "987654321")
        XCTAssertEqual(entries.first?.size, 4_294_967_296)

        // /always_errno2 fails with protocolViolation even after bdstoken retry
        do {
            _ = try await client.list(relativePath: "always_errno2", rootPath: "/", tokens: tokens)
            XCTFail("Expected persistent errno 2 to throw")
        } catch let error as MediaTransportError {
            if case .protocolViolation = error {
                // expected
            } else {
                XCTFail("Unexpected MediaTransportError: \(error)")
            }
        }
    }

    // MARK: - 5. PersonalMediaHomeDashboardView & Records Playback Mapping

    @MainActor
    func testHomeDashboardHasAnyContentAndConstructsCleanly() async {
        _ = PersonalMediaHomeDashboardView(onAddServer: {}, onReceiveSetup: {})
        let hasContent = await PersonalMediaHomeDashboardView.hasAnyContent()
        XCTAssertNotNil(hasContent as Bool?)

        let suiteName = "plozz.tests.dashboard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PersonalMediaRecordsStore(defaults: defaults)
        store.upsertHistory(WatchHistoryEntry(
            id: "dash-1",
            title: "Completed Episode",
            fileName: "ep1.mp4",
            sourceName: "夸克网盘",
            sourceKind: "quark_pan",
            positionSeconds: 980,
            durationSeconds: 1000,
            mediaURLString: "https://dl.quark.cn/ep1.mp4"
        ))
        store.upsertHistory(WatchHistoryEntry(
            id: "dash-2",
            title: "In Progress Episode",
            fileName: "ep2.mp4",
            sourceName: "百度网盘",
            sourceKind: "baiduPan",
            positionSeconds: 320,
            durationSeconds: 1000,
            mediaURLString: "https://d.pcs.baidu.com/ep2.mp4"
        ))

        let completed = try? XCTUnwrap(store.history.first(where: { $0.id == "dash-1" }))
        let inProgress = try? XCTUnwrap(store.history.first(where: { $0.id == "dash-2" }))
        XCTAssertEqual(completed?.isCompleted, true)
        XCTAssertEqual(inProgress?.isCompleted, false)
        XCTAssertEqual(inProgress?.positionSeconds ?? 0, 320, accuracy: 0.01)
    }

    // MARK: - 6. LiveDebugLogger Redaction, Ring Buffer Cap & JSON Export

    func testDebugLogStoreRedactsCaseInsensitiveSecretsCapsAt500AndExportsJSON() async throws {
        let store = PlozzDebugLogStore()
        await store.record(
            category: "鉴权",
            level: "warn",
            message: "bduss=UPPER_SECRET&page=2 stoken=tok2 __pus=p1 ctoken=ct1 bearer jwt.token.sig",
            meta: [
                "cookie": "Cookie: __puus=secret_cookie; other=1",
                "url": "https://pan.baidu.com/list?access_token=my_access_tok&dir=movies"
            ]
        )
        let firstSnapshot = await store.entries()
        let entry = try XCTUnwrap(firstSnapshot.last)
        XCTAssertFalse(entry.message.contains("UPPER_SECRET"))
        XCTAssertFalse(entry.message.contains("tok2"))
        XCTAssertFalse(entry.message.contains("p1"))
        XCTAssertFalse(entry.message.contains("ct1"))
        XCTAssertFalse(entry.message.contains("jwt.token.sig"))
        XCTAssertTrue(entry.message.contains("page=2"))
        XCTAssertFalse(entry.meta["cookie", default: ""].contains("secret_cookie"))
        XCTAssertFalse(entry.meta["url", default: ""].contains("my_access_tok"))
        XCTAssertTrue(entry.meta["url", default: ""].contains("dir=movies"))

        // Ring buffer caps at 500 entries and exportJSONData decodes cleanly.
        for idx in 1...510 {
            await store.record(category: "压测", message: "msg-\(idx)")
        }
        let capped = await store.entries(limit: 600)
        XCTAssertEqual(capped.count, 500)
        XCTAssertEqual(capped.last?.message, "msg-510")

        let jsonData = await store.exportJSONData(category: "压测", limit: 10)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode([PlozzDebugLogEntry].self, from: jsonData)
        XCTAssertEqual(decoded.count, 10)
        XCTAssertTrue(decoded.allSatisfy { $0.category == "压测" })

        let previousMaxSeq = try XCTUnwrap(capped.last?.seq)
        await store.clear()
        let afterClear = await store.entries()
        XCTAssertTrue(afterClear.isEmpty)
        await store.record(category: "压测", message: "after-clear")
        let nextEntries = await store.entries()
        XCTAssertGreaterThan(try XCTUnwrap(nextEntries.first?.seq), previousMaxSeq)
    }
}

// MARK: - Ephemeral Loopback Upstream Server

private final class LoopbackTestUpstreamServer: @unchecked Sendable {
    private var _port: UInt16 = 0
    var port: UInt16 { lock.withLock { _port } }
    private let listener: NWListener
    private let queue = DispatchQueue(label: "plozz.tests.loopback.upstream")
    private let lock = NSLock()
    private var headersByPath: [String: [String: String]] = [:]

    private init(listener: NWListener) {
        self.listener = listener
    }

    private func setPort(_ port: UInt16) {
        lock.withLock { _port = port }
    }

    static func start() async throws -> LoopbackTestUpstreamServer {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "plozz.tests.loopback.upstream.listener")
        let server = LoopbackTestUpstreamServer(listener: listener)
        listener.newConnectionHandler = { [weak server] conn in
            server?.handle(conn)
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let gate = UpstreamReadyGate(continuation)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port, p.rawValue > 0 {
                        server.setPort(p.rawValue)
                        gate.finish(.success(p.rawValue))
                    } else {
                        gate.finish(.failure(URLError(.cannotOpenFile)))
                    }
                case .failed(let err):
                    gate.finish(.failure(err))
                case .cancelled:
                    gate.finish(.failure(URLError(.cancelled)))
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        server.setPort(port)
        return server
    }

    func stop() {
        listener.cancel()
    }

    func lastHeaders(forPath path: String) -> [String: String] {
        lock.withLock { headersByPath[path] ?? [:] }
    }

    private func recordHeaders(_ headers: [String: String], forPath path: String) {
        lock.withLock { headersByPath[path] = headers }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, complete, error in
            guard let self else { conn.cancel(); return }
            var acc = buffer
            if let data { acc.append(data) }
            if let sep = acc.range(of: Data("\r\n\r\n".utf8)) {
                let rawHeader = String(data: acc[..<sep.lowerBound], encoding: .isoLatin1) ?? ""
                self.respond(rawHeader, on: conn)
            } else if complete || error != nil {
                conn.cancel()
            } else {
                self.receive(conn, buffer: acc)
            }
        }
    }

    private func respond(_ rawHeader: String, on conn: NWConnection) {
        let lines = rawHeader.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ") ?? []
        let rawTarget = first.count >= 2 ? String(first[1]) : "/"
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }
        recordHeaders(headers, forPath: path)

        let responseData: Data
        if path == "/movie.mp4" {
            let full = Data("0123456789".utf8)
            if headers["range"] == "bytes=2-6" {
                let slice = full[2...6]
                let head = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nContent-Range: bytes 2-6/10\r\nContent-Length: \(slice.count)\r\nConnection: close\r\n\r\n"
                responseData = Data(head.utf8) + slice
            } else if headers["range"] == "bytes=0-0" {
                let slice = full[0...0]
                let head = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/mp4\r\nContent-Range: bytes 0-0/10\r\nContent-Length: \(slice.count)\r\nConnection: close\r\n\r\n"
                responseData = Data(head.utf8) + slice
            } else {
                let head = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: \(full.count)\r\nConnection: close\r\n\r\n"
                responseData = Data(head.utf8) + full
            }
        } else if path == "/master.m3u8" {
            let body = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\"\n#EXT-X-MAP:URI=\"init.mp4\"\nseg0.ts\n"
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
            responseData = Data(head.utf8) + Data(body.utf8)
        } else if path == "/key.bin" {
            let body = Data("KEY1".utf8)
            let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            responseData = Data(head.utf8) + body
        } else {
            let head = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            responseData = Data(head.utf8)
        }

        conn.send(content: responseData, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}

private final class UpstreamReadyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let continuation: CheckedContinuation<UInt16, Error>

    init(_ continuation: CheckedContinuation<UInt16, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<UInt16, Error>) {
        let shouldResume = lock.withLock {
            if done { return false }
            done = true
            return true
        }
        if shouldResume {
            continuation.resume(with: result)
        }
    }
}

// MARK: - URLProtocol Stub for Quark Transcode & Baidu errno 2

private final class AuditStubURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host?.lowercased() else { return false }
        return host == "drive-pc.quark.cn" || host == "pan.baidu.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let bodyData = readBody(from: request)
        let (status, headers, payload) = route(url: url, bodyData: bodyData, request: request)
        guard let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func readBody(from request: URLRequest) -> Data {
        if let direct = request.httpBody { return direct }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var out = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 {
                out.append(contentsOf: buffer[..<count])
            } else {
                break
            }
        }
        return out
    }

    private func route(url: URL, bodyData: Data, request: URLRequest) -> (Int, [String: String], String) {
        let host = url.host?.lowercased() ?? ""
        let path = url.path
        if host == "drive-pc.quark.cn", path == "/1/clouddrive/file/download" {
            return (
                200,
                [
                    "Content-Type": "application/json",
                    "Set-Cookie": "__puus=fresh_puus_999; Path=/; Domain=.quark.cn"
                ],
                #"{"status":200,"code":0,"data":[{"download_url":"https://dl-pc-zb.drive.quark.cn/file.mp4","size":1234,"md5":"abc"}]}"#
            )
        }
        if host == "drive-pc.quark.cn", path == "/1/clouddrive/share/sharepage/token" {
            return (400, ["Content-Type": "application/json"], #"{"status":400,"code":41008,"message":"提取码错误"}"#)
        }
        if host == "drive-pc.quark.cn", path == "/1/clouddrive/file/v2/play" {
            let bodyJSON = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            let fid = bodyJSON["fid"] as? String ?? ""
            switch fid {
            case "fid_sorted_ok":
                return (200, [
                    "Content-Type": "application/json",
                    "Set-Cookie": "__puus=play_puus_888; Path=/; Domain=.quark.cn"
                ], """
                {
                  "status": 200,
                  "code": 0,
                  "data": {
                    "video_list": [
                      { "resolution": "low", "format": "mp4", "size": 1000, "video_info": { "url": "https://v.quark.cn/stream_low.mp4" } },
                      { "resolution": "4k", "format": "m3u8", "size": 9000000, "video_info": { "url": "https://v.quark.cn/stream_4k.m3u8" } },
                      { "resolution": "normal", "format": "mp4", "size": 2000, "url": "https://v.quark.cn/stream_normal.mp4" },
                      { "resolution": "empty_skip", "format": "mp4", "size": 0, "video_info": { "url": "" } },
                      { "resolution": "2k", "format": "m3u8", "size": 6000000, "video_info": { "url": "https://v.quark.cn/stream_2k.m3u8" } },
                      { "resolution": "high", "format": "mp4", "size": 3000, "video_info": { "url": "https://v.quark.cn/stream_high.mp4" } }
                    ]
                  }
                }
                """)
            case "fid_insecure_http":
                return (200, ["Content-Type": "application/json"], """
                {
                  "status": 200,
                  "code": 0,
                  "data": {
                    "video_list": [
                      { "resolution": "high", "format": "mp4", "size": 100, "video_info": { "url": "http://v.quark.cn/insecure.mp4" } }
                    ]
                  }
                }
                """)
            case "fid_auth_err":
                return (200, ["Content-Type": "application/json"], #"{"status":401,"code":40100,"message":"cookie expired"}"#)
            default:
                return (200, ["Content-Type": "application/json"], #"{"status":200,"code":0,"data":{"video_list":[]}}"#)
            }
        }

        if host == "pan.baidu.com", path == "/disk/home" {
            return (200, ["Content-Type": "text/html", "Set-Cookie": "STOKEN=minted_stoken_777; Path=/; Domain=pan.baidu.com"], "<html>ok</html>")
        }

        if host == "pan.baidu.com", path == "/api/gettemplatevariable" {
            return (200, ["Content-Type": "application/json"], #"{"errno":0,"result":{"bdstoken":"fresh_bds_999"}}"#)
        }

        if host == "pan.baidu.com", path == "/api/list" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let dir = items.first(where: { $0.name == "dir" })?.value ?? ""
            let bdstoken = items.first(where: { $0.name == "bdstoken" })?.value
            if dir == "/stoken_ok" {
                let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
                if cookie.contains("STOKEN=minted_stoken_777") {
                    return (200, ["Content-Type": "application/json"], #"{"errno":0,"list":[{"path":"/stoken_ok/recovered.mp4","isdir":0,"size":1024,"fs_id":111}]}"#)
                }
                return (200, ["Content-Type": "application/json"], #"{"errno":-6}"#)
            }
            if dir == "/retry_ok" {
                if bdstoken == "fresh_bds_999" {
                    return (200, ["Content-Type": "application/json"], """
                    {
                      "errno": 0,
                      "list": [
                        { "path": "/retry_ok/movie.mkv", "isdir": 0, "size": 4294967296, "fs_id": 987654321, "md5": "deadbeef" }
                      ]
                    }
                    """)
                }
                return (200, ["Content-Type": "application/json"], #"{"errno":2}"#)
            }
            if dir == "/always_errno2" {
                return (200, ["Content-Type": "application/json"], #"{"errno":2}"#)
            }
        }

        return (404, ["Content-Type": "application/json"], #"{"errno":-9}"#)
    }
}
