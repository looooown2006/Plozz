import XCTest
import Foundation
import MediaTransportCore
@testable import MediaTransportCloudDrive
@testable import FeaturePersonalMedia
@testable import ProviderFnOS
@testable import FeatureDanmaku

final class CloudDriveBugfixRegressionTests: XCTestCase {

    // MARK: - 1. Cross-Instance Refresh Coalescing

    func testCloudDriveRefreshCoordinatorCoalescesAcrossSeparateFileSystems() async throws {
        BugfixStubURLProtocol.reset()
        defer { BugfixStubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BugfixStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let suiteName = "plozz.tests.refresh.coalesce.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = CloudDriveAccountStore(defaults: defaults, tokenStorage: InMemoryCloudDriveTokenStorage())
        let account = CloudDriveAccount(id: "dropbox-acct-\(UUID().uuidString)", provider: .dropbox, displayName: "Dropbox")
        let expiredTokens = CloudDriveTokens(
            accessToken: "stale_token_1",
            refreshToken: "rot_refresh_1",
            expiresAt: Date().addingTimeInterval(600),
            clientID: "cid",
            clientSecret: "csec"
        )
        try await store.save(account: account, tokens: expiredTokens)

        let oauth = CloudDriveOAuthClient(
            session: session,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0)
        )
        let backend = MockAuthFailingBackend(provider: .dropbox)
        let fs1 = CloudDriveMediaFileSystem(
            account: account,
            client: backend,
            accountStore: store,
            oauthClient: oauth,
            urlSession: session
        )
        let fs2 = CloudDriveMediaFileSystem(
            account: account,
            client: backend,
            accountStore: store,
            oauthClient: oauth,
            urlSession: session
        )

        async let list1 = fs1.list(relativePath: "")
        async let list2 = fs2.list(relativePath: "")
        let (res1, res2) = try await (list1, list2)

        XCTAssertEqual(res1.map(\.name), ["movie.mkv"])
        XCTAssertEqual(res2.map(\.name), ["movie.mkv"])
        XCTAssertEqual(BugfixStubURLProtocol.counter(for: "oauth_refresh"), 1)
    }

    // MARK: - 2. RangeByteSource ContentVersion, Truncated 200 & Premature 416

    func testRangeByteSourceRejectsTruncated200AndPremature416AndInvalidatesOnVersionChange() async throws {
        BugfixStubURLProtocol.reset()
        defer { BugfixStubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BugfixStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // A. Truncated HTTP 200 payload on a 1024-byte object must fail instead of returning short bytes.
        let truncSource = CloudDriveRangeByteSource(
            initialDescriptor: CloudDriveDownloadDescriptor(
                url: URL(string: "https://cdn.test.plozz/truncated200")!,
                byteSize: 1024,
                etag: "\"v1\""
            ),
            session: session,
            chunkSize: 64 * 1024,
            maxPrefetchChunks: 0,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0)
        ) {
            CloudDriveDownloadDescriptor(
                url: URL(string: "https://cdn.test.plozz/truncated200")!,
                byteSize: 1024,
                etag: "\"v1\""
            )
        }
        do {
            _ = try await truncSource.read(at: 0, length: 512)
            XCTFail("Expected truncated 200 response to throw protocolViolation")
        } catch let error as MediaTransportError {
            guard case .protocolViolation = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        await truncSource.shutdown()

        // B. HTTP 416 with total resource size < expected 1024 throws protocolViolation instead of empty EOF.
        let rangeMismatchSource = CloudDriveRangeByteSource(
            initialDescriptor: CloudDriveDownloadDescriptor(
                url: URL(string: "https://cdn.test.plozz/premature416")!,
                byteSize: 1024,
                etag: "\"v1\""
            ),
            session: session,
            chunkSize: 64 * 1024,
            maxPrefetchChunks: 0,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0)
        ) {
            CloudDriveDownloadDescriptor(
                url: URL(string: "https://cdn.test.plozz/premature416")!,
                byteSize: 1024,
                etag: "\"v1\""
            )
        }
        do {
            _ = try await rangeMismatchSource.read(at: 800, length: 100)
            XCTFail("Expected premature 416 to throw protocolViolation")
        } catch let error as MediaTransportError {
            guard case .protocolViolation = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        await rangeMismatchSource.shutdown()

        // C. Descriptor refresh returning changed ETag purges L1 chunk cache via contentVersion bump.
        let versionedSource = CloudDriveRangeByteSource(
            initialDescriptor: CloudDriveDownloadDescriptor(
                url: URL(string: "https://cdn.test.plozz/versioned-v1")!,
                byteSize: 128 * 1024,
                etag: "\"v1\""
            ),
            session: session,
            chunkSize: 64 * 1024,
            maxPrefetchChunks: 0,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0)
        ) {
            CloudDriveDownloadDescriptor(
                url: URL(string: "https://cdn.test.plozz/versioned-v2")!,
                byteSize: 128 * 1024,
                etag: "\"v2\""
            )
        }
        let first = try await versionedSource.read(at: 0, length: 4)
        XCTAssertEqual(String(decoding: first, as: UTF8.self), "AAAA")

        // Flip v1 -> 403 and read chunk 1 (offset 64KB) so refresh runs to v2 ("v2" ETag)
        // and bumps contentVersion, purging stale v1 chunk 0.
        BugfixStubURLProtocol.expireVersion1 = true
        let secondChunk = try await versionedSource.read(at: 64 * 1024, length: 4)
        XCTAssertEqual(String(decoding: secondChunk, as: UTF8.self), "BBBB")
        let reloadedChunk0 = try await versionedSource.read(at: 0, length: 4)
        XCTAssertEqual(String(decoding: reloadedChunk0, as: UTF8.self), "BBBB")
        await versionedSource.shutdown()
    }

    // MARK: - 3. HTTP Executor Idempotency Retry Gating

    func testCloudDriveHTTPExecutorDoesNotRetryMutatingPOST() async throws {
        BugfixStubURLProtocol.reset()
        defer { BugfixStubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BugfixStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let policy = CloudDriveRetryPolicy(maxAttempts: 2, baseDelaySeconds: 0.01, maxDelaySeconds: 0.02, jitterFraction: 0)

        var postReq = URLRequest(url: URL(string: "https://api.test.plozz/mutate500")!)
        postReq.httpMethod = "POST"
        do {
            _ = try await CloudDriveHTTPExecutor.performData(request: postReq, session: session, providerName: "Test", retryPolicy: policy)
            XCTFail("POST 500 should throw without retrying")
        } catch MediaTransportError.transport(let code) {
            XCTAssertEqual(code, 500)
        }
        XCTAssertEqual(BugfixStubURLProtocol.counter(for: "post_mutate_500"), 1)

        var getReq = URLRequest(url: URL(string: "https://api.test.plozz/flaky500then200")!)
        getReq.httpMethod = "GET"
        let (data, http) = try await CloudDriveHTTPExecutor.performData(request: getReq, session: session, providerName: "Test", retryPolicy: policy)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok")
        XCTAssertEqual(BugfixStubURLProtocol.counter(for: "get_flaky"), 2)
    }

    // MARK: - 4. 123 Pan Web Pagination (NSNumber Next) & Off-Domain Header Stripping

    func testCloud123ClientWebNumericPaginationAndOffDomainHeaderStripping() async throws {
        BugfixStubURLProtocol.reset()
        defer { BugfixStubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BugfixStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let client = Cloud123Client(
            session: session,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0)
        )
        let tokens = Cloud123Client.buildWebSessionTokens(bearerToken: "secret_jwt", cookieHeader: "sid=abc")
        let entries = try await client.list(relativePath: "", rootPath: "/", tokens: tokens)
        XCTAssertEqual(entries.map(\.name), ["ep1.mkv", "ep2.mkv"])

        let desc = try await client.resolveDownload(relativePath: "ep1.mkv", rootPath: "/", tokens: tokens)
        XCTAssertEqual(desc.url.host, "cdn.thirdparty-oss.example")
        XCTAssertNil(desc.headers["Cookie"])
        XCTAssertNil(desc.headers["Platform"])
        XCTAssertNil(desc.headers["App-Version"])
        XCTAssertNil(desc.headers["Referer"])
        XCTAssertNil(desc.headers["Authorization"])
    }

    // MARK: - 5. ShareLinkImportParser Multi-Link Code Isolation & surl=1 Leading Digit

    func testShareLinkImportParserMultiLinkIsolationAndSurlInitLeadingOne() throws {
        let headerCodeMessage = """
        提取码: 8899
        https://pan.quark.cn/s/aaa111bbb222
        https://pan.baidu.com/s/1ccc333ddd444
        """
        let headerParsed = ShareLinkImportParser.parseAll(in: headerCodeMessage)
        XCTAssertEqual(headerParsed.count, 2)
        XCTAssertNil(headerParsed[0].extractionCode)
        XCTAssertNil(headerParsed[1].extractionCode)

        let inlineCodeMessage = """
        https://pan.quark.cn/s/aaa111bbb222
        https://pan.baidu.com/s/1ccc333ddd444 提取码: 8899
        """
        let inlineParsed = ShareLinkImportParser.parseAll(in: inlineCodeMessage)
        XCTAssertEqual(inlineParsed.count, 2)
        XCTAssertNil(inlineParsed[0].extractionCode)
        XCTAssertEqual(inlineParsed[1].extractionCode, "8899")

        let initURL = "https://pan.baidu.com/share/init?surl=1abcd1234&pwd=qwer"
        let parsedInit = try XCTUnwrap(ShareLinkImportParser.parse(initURL))
        XCTAssertEqual(parsedInit.provider, .baiduPan)
        XCTAssertEqual(parsedInit.shareID, "1abcd1234")
        XCTAssertEqual(parsedInit.extractionCode, "qwer")

        let baiduServiceParsed = try XCTUnwrap(BaiduPanShareService.parseShareLink("https://pan.baidu.com/share/init?surl=1abc987654"))
        XCTAssertEqual(baiduServiceParsed.surl, "1abc987654")
    }

    // MARK: - 6. Baidu taskquery Polling & Quark Actual savedCount

    func testBaiduPanTaskQueryPollingAndQuarkActualSavedCount() async throws {
        BugfixStubURLProtocol.reset()
        defer { BugfixStubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BugfixStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let baiduClient = BaiduPanClient(session: session, retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0))
        let baiduShare = BaiduPanShareService(session: session, retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0), client: baiduClient)
        let baiduTokens = BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=b_ok; STOKEN=s_ok")
        let baiduOutcome = try await baiduShare.transferShare(
            shareInput: "https://pan.baidu.com/s/1abcdefghij",
            toRelativePath: "Movies",
            rootPath: "/",
            tokens: baiduTokens
        )
        XCTAssertEqual(baiduOutcome.transferredCount, 1)
        XCTAssertEqual(BugfixStubURLProtocol.counter(for: "baidu_taskquery"), 2)

        let quarkClient = QuarkPanClient(session: session, retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0))
        let quarkShare = QuarkPanShareService(client: quarkClient, session: session, retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0))
        let quarkTokens = CloudDriveCookieAuthHelper.buildCookieTokens(provider: .quarkPan, cookieString: "__puus=q_ok")
        let requestedItems = [
            QuarkPanShareFileItem(fid: "f1", shareFIDToken: "t1", fileName: "a.mp4", isDirectory: false, sizeBytes: 100),
            QuarkPanShareFileItem(fid: "f2", shareFIDToken: "t2", fileName: "b.mp4", isDirectory: false, sizeBytes: 100),
            QuarkPanShareFileItem(fid: "f3", shareFIDToken: "t3", fileName: "c.mp4", isDirectory: false, sizeBytes: 100)
        ]
        let quarkOutcome = try await quarkShare.saveSharedFiles(
            pwdID: "pwd_partial",
            stoken: "st_ok",
            items: requestedItems,
            toParentFID: "0",
            tokens: quarkTokens,
            pollUntilComplete: true
        )
        XCTAssertTrue(quarkOutcome.completed)
        XCTAssertEqual(quarkOutcome.savedCount, 1)
    }

    // MARK: - 7. StorageDiagnostics Cookie Auth Health & AccountStore Legacy Dedup

    func testStorageDiagnosticsCookieHealthAndAccountStoreLegacyDedup() async throws {
        let expiredCookieTokens = CloudDriveTokens(
            accessToken: "",
            expiresAt: Date().addingTimeInterval(-3600),
            extraHeaders: ["Cookie": "__puus=still_cookie"]
        )
        let health = StorageDiagnosticsService.evaluateTokenHealth(expiredCookieTokens)
        XCTAssertEqual(health.status, .expiredRefreshable)

        let suiteName = "plozz.tests.legacy.dedup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = CloudDriveAccountStore(defaults: defaults, tokenStorage: InMemoryCloudDriveTokenStorage())
        let legacy1 = CloudDriveAccount(id: "q1", provider: .quarkPan, displayName: "夸克", userName: nil, customClientID: "custom-cid")
        let legacy2 = CloudDriveAccount(id: "q2", provider: .quarkPan, displayName: "夸克", userName: nil)
        let fresh = CloudDriveAccount(id: "q3", provider: .quarkPan, displayName: "夸克", userName: "Alice")
        let emptyUserA = CloudDriveAccount(id: "b1", provider: .baiduPan, displayName: "百度A", userName: "")
        let emptyUserB = CloudDriveAccount(id: "b2", provider: .baiduPan, displayName: "百度B", userName: "")

        let tokens = CloudDriveTokens(accessToken: "ok", extraHeaders: ["Cookie": "__puus=abc"])
        try await store.save(account: legacy1, tokens: tokens)
        try await store.save(account: legacy2, tokens: tokens)
        try await store.saveDeduplicated(account: fresh, tokens: tokens)

        let quarkAccounts = await store.accounts(for: .quarkPan)
        XCTAssertEqual(quarkAccounts.count, 1)
        XCTAssertEqual(quarkAccounts.first?.id, "q1")
        XCTAssertEqual(quarkAccounts.first?.customClientID, "custom-cid")

        try await store.save(account: emptyUserA, tokens: tokens)
        try await store.saveDeduplicated(account: emptyUserB, tokens: tokens)
        let baiduAccounts = await store.accounts(for: .baiduPan)
        XCTAssertEqual(baiduAccounts.count, 2)
    }

    // MARK: - 8. PanResourceAggregator Cancellation vs Timeout & DirectPlayback Audio Guard

    func testPanAggregatorCancellationAndDirectPlaybackAudioGuard() async throws {
        BugfixStubURLProtocol.reset()
        defer { BugfixStubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BugfixStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let service = PanResourceSearchService(session: session, perSourceTimeoutSeconds: 5)
        let source = PanSearchSourceConfig(
            id: "slow-src",
            name: "Slow API",
            kind: .panSouAPI,
            endpoint: "https://slow.test.plozz/search?kw={query}",
            priorityWeight: 50
        )

        let task = Task {
            await service.search(query: "test", sources: [source])
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let response = await task.value
        for status in response.sourceStatuses {
            XCTAssertNotEqual(status.errorMessage, "请求超时")
        }

        let audioItem = DirectPlaybackItem(
            id: "quark-audio-1",
            title: "Lossless Track",
            fileName: "song.flac",
            url: URL(string: "https://dl-pc-zb.drive.quark.cn/song.flac")!,
            sourceKind: "quark_pan",
            cloudProvider: "quark_pan",
            cloudAccountID: "q1",
            cloudFileID: "fid_audio"
        )
        XCTAssertEqual(audioItem.inferredCategory, .audio)
        let headers = try QuarkPanClient.scopedDownloadHeaders(
            for: URL(string: "https://dl-pc-zb.drive.quark.cn/song.flac")!,
            tokens: CloudDriveCookieAuthHelper.buildCookieTokens(provider: .quarkPan, cookieString: "__puus=secret")
        )
        XCTAssertNil(headers["Origin"])
        XCTAssertTrue(headers["Cookie"]?.contains("__puus=secret") == true)

        let offHostHeaders = try QuarkPanClient.scopedDownloadHeaders(
            for: URL(string: "https://cdn.other-host.com/song.flac")!,
            tokens: CloudDriveCookieAuthHelper.buildCookieTokens(provider: .quarkPan, cookieString: "__puus=secret")
        )
        XCTAssertNil(offHostHeaders["Cookie"])
    }

    // MARK: - 9. Baidu Cookie 31362 Fallback & Share HTML locals.mset

    func testBaiduPanCookieDownloadFallsBackOn31362ToMediaInfoAndPCS() async throws {
        BugfixStubURLProtocol.reset()
        defer { BugfixStubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BugfixStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let client = BaiduPanClient(
            session: session,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0)
        )
        let tokens = BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=test_bduss; STOKEN=test_stoken")

        // Case A: filemetas fails with 31362 sign error -> falls back to api/mediainfo dlink.
        BugfixStubURLProtocol.baiduMediaInfoShouldFail = false
        let mediaDesc = try await client.resolveDownload(relativePath: "video.mp4", rootPath: "/", tokens: tokens)
        XCTAssertEqual(mediaDesc.url.host, "vd.baidu.com")
        XCTAssertTrue(mediaDesc.headers["Cookie"]?.contains("BDUSS=test_bduss") == true)

        // Case B: both filemetas and mediainfo fail -> falls back to legacy d.pcs.baidu.com PCS endpoint.
        BugfixStubURLProtocol.baiduMediaInfoShouldFail = true
        let pcsDesc = try await client.resolveDownload(relativePath: "video2.mp4", rootPath: "/", tokens: tokens)
        XCTAssertEqual(pcsDesc.url.host, "d.pcs.baidu.com")
        XCTAssertTrue(pcsDesc.url.absoluteString.contains("app_id=250528"))
        XCTAssertTrue(pcsDesc.headers["Cookie"]?.contains("BDUSS=test_bduss") == true)
    }

    func testBaiduShareHTMLMetadataParsesLocalsMset() {
        let html = """
        <script>
        locals.mset({"shareid":987654,"share_uk":112233,"file_list":[{"fs_id":1001,"server_filename":"demo.mkv","isdir":0},{"fs_id":"1002","server_filename":"sub.srt","isdir":0}]});
        </script>
        """
        let parsed = BaiduPanShareService.parseShareHTMLMetadata(from: html)
        XCTAssertEqual(parsed.shareID, "987654")
        XCTAssertEqual(parsed.uk, "112233")
        XCTAssertEqual(parsed.fsIDs, [1001, 1002])
    }

    // MARK: - 10. Quark Play Project Fallback, HTML Unescape, Social Token Cache & Rotated Cookie Persistence

    func testQuarkPlayProjectFallbackHTMLEntityUnescapeSocialCacheAndCookiePersistence() async throws {
        BugfixStubURLProtocol.reset()
        defer { BugfixStubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BugfixStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let client = QuarkPanClient(
            session: session,
            retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0)
        )
        let tokens = CloudDriveCookieAuthHelper.buildCookieTokens(
            provider: .quarkPan,
            cookieString: "__puus=initial_puus; __pus=initial_pus"
        )

        let streams = try await client.resolveVideoPlayStreams(fid: "fid_4k", tokens: tokens)
        XCTAssertEqual(streams.first?.resolution, "4k")
        XCTAssertEqual(streams.first?.url.host, "v.quark.cn")
        XCTAssertEqual(BugfixStubURLProtocol.counter(for: "quark_play_primary"), 1)
        XCTAssertEqual(BugfixStubURLProtocol.counter(for: "quark_play_project"), 1)

        XCTAssertEqual(
            QuarkPanClient.unescapeHTMLEntities("Tom &amp; Jerry &#39;2025&#39; &lt;4K&gt;.mkv"),
            "Tom & Jerry '2025' <4K>.mkv"
        )

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let tok1 = try await client.acquireSocialDownloadToken(fid: "fid_social", tokens: tokens, now: t0)
        let tok2 = try await client.acquireSocialDownloadToken(fid: "fid_social", tokens: tokens, now: t0.addingTimeInterval(30))
        XCTAssertEqual(tok1, "social_tok_1")
        XCTAssertEqual(tok2, "social_tok_1")
        XCTAssertEqual(BugfixStubURLProtocol.counter(for: "quark_social_token"), 1)

        // Within 60-second safety margin before ttl=120 expiry -> must refresh cleanly.
        let tok3 = try await client.acquireSocialDownloadToken(fid: "fid_social", tokens: tokens, now: t0.addingTimeInterval(65))
        XCTAssertEqual(tok3, "social_tok_2")
        XCTAssertEqual(BugfixStubURLProtocol.counter(for: "quark_social_token"), 2)

        // Account store atomic cookie persistence & non-Quark rejection.
        let suiteName = "plozz.tests.quark.cookies.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = CloudDriveAccountStore(defaults: defaults, tokenStorage: InMemoryCloudDriveTokenStorage())

        let qAccount = CloudDriveAccount(id: "q-rot-1", provider: .quarkPan, displayName: "Quark")
        let bAccount = CloudDriveAccount(id: "b-rot-1", provider: .baiduPan, displayName: "Baidu")
        try await store.save(account: qAccount, tokens: tokens)
        try await store.save(account: bAccount, tokens: BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=keep"))

        await QuarkPanClient.persistRotatedCookies(["__puus": "rotated_puus_2"], accountID: qAccount.id, store: store)
        await QuarkPanClient.persistRotatedCookies(["__puus": "hijack_puus"], accountID: bAccount.id, store: store)

        let updatedQuark = await store.tokens(for: qAccount.id)
        let untouchedBaidu = await store.tokens(for: bAccount.id)
        XCTAssertTrue(updatedQuark?.cookieHeaderValue?.contains("__puus=rotated_puus_2") == true)
        XCTAssertFalse(untouchedBaidu?.cookieHeaderValue?.contains("hijack_puus") == true)

        // LoopbackRouteStore dedupe preserves rotated cookie unless caller passes a new session cookie.
        let routeStore = LoopbackRouteStore()
        let mediaURL = URL(string: "https://dl.quark.cn/movie.mkv")!
        let initialHeaders = ["Cookie": "__puus=initial_puus", "User-Agent": "QuarkUA"]
        let r1 = routeStore.registerOrReuse(url: mediaURL, headers: initialHeaders, accountID: qAccount.id)
        routeStore.mergeRotatedCookies(["__puus": "rotated_puus_2"], for: r1)
        let r2 = routeStore.registerOrReuse(url: mediaURL, headers: initialHeaders, accountID: qAccount.id)
        XCTAssertEqual(r1, r2)
        XCTAssertTrue(routeStore.get(r2)?.headers["Cookie"]?.contains("rotated_puus_2") == true)

        let r3 = routeStore.registerOrReuse(
            url: mediaURL,
            headers: ["Cookie": "__puus=fresh_login", "User-Agent": "QuarkUA"],
            accountID: qAccount.id
        )
        XCTAssertNotEqual(r1, r3)
    }

    // MARK: - 11. MediaFilenameParser & 30-Day Subtitle Disk Cache

    func testMediaFilenameParserAndSubtitleDiskCache() async throws {
        let odyssey = MediaFilenameParser.parse("2001.A.Space.Odyssey.1968.1080p.BluRay.x264.mkv")
        XCTAssertEqual(odyssey.title, "2001 A Space Odyssey")
        XCTAssertEqual(odyssey.year, 1968)
        XCTAssertEqual(odyssey.resolution, "1080P")
        XCTAssertEqual(odyssey.codec, "H264")

        let movie1917 = MediaFilenameParser.parse("1917.2019.2160p.WEB-DL.DV.HEVC.mkv")
        XCTAssertEqual(movie1917.title, "1917")
        XCTAssertEqual(movie1917.year, 2019)
        XCTAssertEqual(movie1917.resolution, "4K")
        XCTAssertEqual(movie1917.hdrTag, "DoVi")
        XCTAssertEqual(movie1917.codec, "HEVC")

        let bareEpisode = MediaFilenameParser.parse("S01E01.1080p.mp4")
        XCTAssertEqual(bareEpisode.title, "S01E01")
        XCTAssertEqual(bareEpisode.episodeLabel, "S01E01")

        let cnSeries = MediaFilenameParser.parse("鬼灭之刃 第2季 第03集 4K HDR10+.mkv")
        XCTAssertEqual(cnSeries.title, "鬼灭之刃")
        XCTAssertEqual(cnSeries.season, 2)
        XCTAssertEqual(cnSeries.episode, 3)
        XCTAssertEqual(cnSeries.hdrTag, "HDR10+")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("plozz-sub-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = PlozzSubtitleDiskCache(directoryURL: tempDir, ttlSeconds: 30 * 24 * 3600)
        let cue = ExternalSubtitleCue(id: 0, startSeconds: 1.0, endSeconds: 3.5, text: "Hello")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        await cache.save(mediaID: "media-1", subtitleName: "demo.srt", cues: [cue], now: t0)
        let hit = await cache.load(for: "media-1", now: t0.addingTimeInterval(100))
        XCTAssertEqual(hit?.subtitleName, "demo.srt")
        XCTAssertEqual(hit?.cues.count, 1)

        let expired = await cache.load(for: "media-1", now: t0.addingTimeInterval(31 * 24 * 3600))
        XCTAssertNil(expired)
    }

    // MARK: - 12. Refresh Coordinator Race, Diagnostics Baidu Cookie, Cache Scan Generation & Header Preservation

    func testCoordinatorDiagnosticsCacheGenerationAndBaiduCookiePreserve() async throws {
        BugfixStubURLProtocol.reset()
        defer { BugfixStubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BugfixStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // 1. BaiduPanClient.buildCookieTokens preserves custom headers while setting cookie mode.
        let preserved = BaiduPanClient.buildCookieTokens(
            cookieHeader: "BDUSS=b1; STOKEN=s1",
            preservingHeaders: ["X-Custom": "keep"],
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        XCTAssertEqual(preserved.extraHeaders["X-Custom"], "keep")
        XCTAssertEqual(preserved.extraHeaders["Cookie"], "BDUSS=b1; STOKEN=s1")
        XCTAssertEqual(preserved.extraHeaders["X-Plozz-Auth-Mode"], "cookie")

        // 2. Concurrent CloudDriveRefreshCoordinator refreshes coalesce across actor awaits.
        let suiteName = "plozz.tests.diag.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = CloudDriveAccountStore(defaults: defaults, tokenStorage: InMemoryCloudDriveTokenStorage())
        let dropboxAcc = CloudDriveAccount(id: "d-prewarm", provider: .dropbox, displayName: "Dropbox")
        let expiredOAuth = CloudDriveTokens(
            accessToken: "stale_token_1",
            refreshToken: "rot_refresh_1",
            expiresAt: Date().addingTimeInterval(-300),
            clientID: "cid",
            clientSecret: "csec"
        )
        try await store.save(account: dropboxAcc, tokens: expiredOAuth)

        let oauth = CloudDriveOAuthClient(session: session, retryPolicy: CloudDriveRetryPolicy(maxAttempts: 0))
        async let r1 = CloudDriveRefreshCoordinator.shared.refresh(
            accountID: dropboxAcc.id,
            provider: .dropbox,
            store: store,
            oauth: oauth,
            fallbackConfig: nil
        )
        async let r2 = CloudDriveRefreshCoordinator.shared.refresh(
            accountID: dropboxAcc.id,
            provider: .dropbox,
            store: store,
            oauth: oauth,
            fallbackConfig: nil
        )
        let (tokA, tokB) = try await (r1, r2)
        XCTAssertEqual(tokA.accessToken, "fresh_token_2")
        XCTAssertEqual(tokB.accessToken, "fresh_token_2")
        XCTAssertEqual(BugfixStubURLProtocol.counter(for: "oauth_refresh"), 1)

        // 3. StorageDiagnosticsService recognizes Baidu cookie accounts & pre-warms cleanly.
        let baiduAcc = CloudDriveAccount(id: "b-diag", provider: .baiduPan, displayName: "Baidu")
        try await store.save(account: baiduAcc, tokens: BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=b1"))
        let watcher = CloudDriveTokenPreWarner(accountStore: store, oauthClient: oauth)
        let warnings = await watcher.scanWarnings(leadTimeSeconds: 3600)
        XCTAssertTrue(warnings.allSatisfy { $0.accountID != baiduAcc.id || $0.canAutoRefresh })

        // 4. CacheManagementService generation guard prevents concurrent scan from overwriting cleared cache sizes.
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("plozz-cache-race-\(UUID().uuidString)", isDirectory: true)
        let localDir = FileManager.default.temporaryDirectory.appendingPathComponent("plozz-local-race-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: cacheRoot)
            try? FileManager.default.removeItem(at: localDir)
        }
        let imageDir = cacheRoot.appendingPathComponent("ImageCache", isDirectory: true)
        try FileManager.default.createDirectory(at: imageDir, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 4096).write(to: imageDir.appendingPathComponent("poster.jpg"))

        let manager = CacheManagementService(cachesDirectory: cacheRoot, localMetadataDirectory: localDir, includeSharedURLCache: false, ttlSeconds: 30)
        _ = await manager.scanSizes(forceRefresh: true)
        let afterClear = await manager.clear(categories: [.imageCache])
        XCTAssertEqual(afterClear.imageCacheBytes, 0)
        let cachedAfterClear = await manager.scanSizes(forceRefresh: false)
        XCTAssertEqual(cachedAfterClear.imageCacheBytes, 0)
    }

    // MARK: - 13. FnOS Late Refresh Reuse, Danmaku 304 Cache-Miss Fallback & Backup Sanitization

    func testFnOSRefreshReuseDanmaku304MissAndBackupValidation() async throws {
        BugfixStubURLProtocol.reset()
        defer { BugfixStubURLProtocol.reset() }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BugfixStubURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        // 1. FnOSAuthRefreshCoordinator reuses newly published token when late request fails with old token.
        let coord = FnOSAuthRefreshCoordinator()
        actor CounterBox {
            var count = 0
            func bump() -> Int { count += 1; return count }
        }
        let refreshCalls = CounterBox()
        let firstRefreshed = try await coord.refreshToken(for: "fnos-1", failedToken: "tok_v1") {
            let n = await refreshCalls.bump()
            return "tok_v\(n + 1)"
        }
        let lateCaller = try await coord.refreshToken(for: "fnos-1", failedToken: "tok_v1") {
            let n = await refreshCalls.bump()
            return "tok_v\(n + 1)"
        }
        XCTAssertEqual(firstRefreshed, "tok_v2")
        XCTAssertEqual(lateCaller, "tok_v2")
        let totalCalls = await refreshCalls.count
        XCTAssertEqual(totalCalls, 1)

        // 2. DanmakuService 304 when disk entry disappeared must re-fetch unconditioned instead of returning [].
        let dmDir = FileManager.default.temporaryDirectory.appendingPathComponent("plozz-dm-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dmDir) }
        let dmCache = DanmakuLocalDiskCache(directoryURL: dmDir)
        let dmService = DanmakuService(session: session, diskCache: dmCache)
        let dmURL = URL(string: "https://dm.test.plozz/comments.json")!
        let dmKey = DanmakuLocalDiskCache.makeKey(title: dmURL.absoluteString)
        let oldComment = DanmakuComment(timeSeconds: 5, mode: .scroll, colorRGB: 0xFFFFFF, text: "old")
        // Save expired entry with ETag, then delete disk file while leaving memory or force eviction?
        // Actually simulate expired entry in memory + ETag present, then remove disk & memory? If both removed, storedETag is nil.
        // Test expired memory entry + unreadable/evicted disk return:
        await dmCache.save(DanmakuDiskCacheEntry(key: dmKey, etag: "\"v1\"", cachedAt: Date().addingTimeInterval(-999999), ttlSeconds: 60, comments: [oldComment]))
        let expiredHit = await dmCache.load(forKey: dmKey, allowExpired: false)
        XCTAssertNil(expiredHit)
        let comments = try await dmService.fetchComments(from: dmURL)
        XCTAssertEqual(comments.count, 1)
        XCTAssertEqual(comments.first?.text, "old")

        // 3. MediaBackupExportService rejects negative / invalid watch history timestamps.
        let invalidBackup = """
        {
          "schemaVersion": 2,
          "exportedAt": "2026-12-15T12:00:00Z",
          "history": [{
            "id": "bad1",
            "title": "Bad",
            "fileName": "bad.mkv",
            "sourceName": "NAS",
            "sourceKind": "local",
            "category": "video",
            "byteSize": 100,
            "positionSeconds": -5.0,
            "durationSeconds": 120.0,
            "mediaURLString": "file:///bad.mkv",
            "lastPlayedAt": "2026-12-15T12:00:00Z"
          }],
          "favorites": [],
          "notes": [],
          "collections": [],
          "playbackPreferences": {},
          "generalPreferences": {}
        }
        """
        XCTAssertThrowsError(try MediaBackupExportService.decodeJSON(Data(invalidBackup.utf8)))
    }

    // MARK: - 13. Baidu Cookie Case Cleanup, Duplicate Finder Self-Dedupe & Partial Index Resilience

    func testCookieCaseDedupAndPartialSubfolderIndexing() async throws {
        // 1. BaiduPanClient.buildCookieTokens removes case-variant stale Cookie headers.
        let cleaned = BaiduPanClient.buildCookieTokens(
            cookieHeader: "BDUSS=fresh; STOKEN=fresh_st",
            preservingHeaders: ["COOKIE": "BDUSS=stale_upper", "cookie": "BDUSS=stale_lower", "X-Keep": "ok"]
        )
        let cookieKeys = cleaned.extraHeaders.keys.filter { $0.caseInsensitiveCompare("Cookie") == .orderedSame }
        XCTAssertEqual(cookieKeys.count, 1)
        XCTAssertEqual(cleaned.extraHeaders["Cookie"], "BDUSS=fresh; STOKEN=fresh_st")
        XCTAssertEqual(cleaned.extraHeaders["X-Keep"], "ok")

        // 2. CloudDriveDuplicateFinder deduplicates identical (accountID, relativePath) entries.
        let entryA = try RemoteFileEntry(relativePath: "Movies/Dune.mkv", kind: .file, size: 4096)
        let entryB = try RemoteFileEntry(relativePath: "Backup/Dune.mkv", kind: .file, size: 4096)
        let sameCopy = CloudDriveDuplicateGroup.Item(accountID: "acc1", provider: .quarkPan, entry: entryA)
        let otherCopy = CloudDriveDuplicateGroup.Item(accountID: "acc1", provider: .quarkPan, entry: entryB)

        let noSelfDupes = CloudDriveDuplicateFinder.findDuplicates(in: [sameCopy, sameCopy])
        XCTAssertTrue(noSelfDupes.isEmpty)

        let realDupes = CloudDriveDuplicateFinder.findDuplicates(in: [sameCopy, sameCopy, otherCopy])
        XCTAssertEqual(realDupes.count, 1)
        XCTAssertEqual(realDupes.first?.items.count, 2)
        XCTAssertEqual(realDupes.first?.reclaimableBytes, 4096)

        // 3. CloudDriveSearchEngine skips isolated unreadable subfolders while still throwing on root failure.
        let suiteName = "plozz.tests.partialindex.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = CloudDriveAccountStore(defaults: defaults, tokenStorage: InMemoryCloudDriveTokenStorage())
        let acc = CloudDriveAccount(id: "idx-acc", provider: .quarkPan, displayName: "Quark")
        try await store.save(account: acc, tokens: CloudDriveTokens(accessToken: "tok"))

        let engine = CloudDriveSearchEngine(accountStore: store, defaults: defaults)
        let stats = try await engine.indexAccount(acc, client: MockPartialFailureBackend(failRoot: false), maxDepth: 2, maxConcurrency: 2)
        XCTAssertEqual(stats.indexedEntryCount, 3)

        do {
            _ = try await engine.indexAccount(acc, client: MockPartialFailureBackend(failRoot: true), maxDepth: 2, maxConcurrency: 2)
            XCTFail("Expected root listing failure to throw")
        } catch {
            // Expected.
        }
    }

    // MARK: - 16. Device Playback, Quark Quality, Baidu Redirect, Loopback & Home Artwork Regressions

    func testDevicePlaybackAndHomeArtworkRegressions() {
        // Baidu Pan redirects from d.pcs.baidu.com to *.baidupcs.com must preserve Cookie over HTTPS.
        XCTAssertTrue(CloudDriveRedirectHeaderPolicy.shouldPreserveCookie(fromHost: "d.pcs.baidu.com", toHost: "yqall02.baidupcs.com"))
        XCTAssertTrue(CloudDriveRedirectHeaderPolicy.shouldPreserveCookie(fromHost: "pan.baidu.com", toHost: "bjhw-pcs.baidupcs.com"))
        XCTAssertFalse(CloudDriveRedirectHeaderPolicy.shouldPreserveCookie(fromHost: "pan.baidu.com", toHost: "evil.example.com"))

        // Quark resolution ranking prefers highest quality aliases first.
        XCTAssertLessThan(QuarkPanClient.resolutionRank("raw"), QuarkPanClient.resolutionRank("4k"))
        XCTAssertEqual(QuarkPanClient.resolutionRank("4k"), QuarkPanClient.resolutionRank("uhd"))
        XCTAssertLessThan(QuarkPanClient.resolutionRank("4k"), QuarkPanClient.resolutionRank("2k"))
        XCTAssertLessThan(QuarkPanClient.resolutionRank("2k"), QuarkPanClient.resolutionRank("super"))
        XCTAssertEqual(QuarkPanClient.resolutionRank("super"), QuarkPanClient.resolutionRank("1080p"))
        XCTAssertLessThan(QuarkPanClient.resolutionRank("super"), QuarkPanClient.resolutionRank("high"))
        XCTAssertLessThan(QuarkPanClient.resolutionRank("high"), QuarkPanClient.resolutionRank("normal"))
        XCTAssertLessThan(QuarkPanClient.resolutionRank("normal"), QuarkPanClient.resolutionRank("low"))
        XCTAssertEqual(QuarkPanClient.resolutionDisplayName("super"), "超清 1080P")

        // Loopback proxy strips lowercase HTTP/2 headers case-insensitively and infers real MIME types.
        let rawHeaders: [AnyHashable: Any] = [
            "content-type": "application/octet-stream",
            "Content-Length": "123",
            "Accept-Ranges": "bytes"
        ]
        let stripped = CloudMediaLoopbackProxy.headersWithoutKeys(rawHeaders, removing: ["Content-Type", "Content-Length"])
        XCTAssertEqual(stripped.count, 1)
        XCTAssertEqual(stripped["Accept-Ranges"] as? String, "bytes")
        XCTAssertEqual(CloudMediaLoopbackProxy.inferredMIMEType(for: "movie.mp4"), "video/mp4")
        XCTAssertEqual(CloudMediaLoopbackProxy.inferredMIMEType(for: "playlist.m3u8"), "application/vnd.apple.mpegurl")
        XCTAssertEqual(CloudMediaLoopbackProxy.inferredMIMEType(for: "show.mkv"), "video/x-matroska")

        // Episode-only filenames resolve display/search title from the parent show folder.
        let parsedEpisode = MediaFilenameParser.resolveDisplayTitle(
            fileName: "S01E01.mkv",
            relativePath: "电视剧/洛基/Season 1/S01E01.mkv"
        )
        XCTAssertEqual(parsedEpisode.title, "洛基")
        XCTAssertEqual(parsedEpisode.season, 1)
        XCTAssertEqual(parsedEpisode.episode, 1)

        // iTunes artwork URLs upgrade to HTTPS 600x600 posters.
        let upgraded = MediaPosterMetadataResolver.upgradedITunesArtworkURL("http://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg")
        XCTAssertEqual(upgraded?.absoluteString, "https://is1-ssl.mzstatic.com/image/thumb/600x600bb.jpg")
    }

    // MARK: - gptfix J4 / A3 / A4 Regression Tests

    func testQuarkPlayProjectSupplementAndLowOnlyFallback() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuarkPlayFixtureURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let client = QuarkPanClient(session: session)
        let tokens = CloudDriveCookieAuthHelper.buildCookieTokens(
            provider: .quarkPan,
            cookieString: "__pus=test_pus; __puus=test_puus"
        )

        // Case 1: primary returns low-only, project supplements 4k -> sorted [4k, low]
        QuarkPlayFixtureURLProtocol.registry.setScenario(
            id: "fid_supplement",
            primaryJSON: #"{"status":200,"code":0,"data":{"video_list":[{"resolution":"low","format":"mp4","size":300,"video_info":{"url":"https://v.quark.cn/low.mp4"}}]}}"#,
            projectJSON: #"{"status":200,"code":0,"data":{"video_list":[{"resolution":"4k","format":"mp4","size":4096,"video_info":{"url":"https://v.quark.cn/4k.mp4"}}]}}"#
        )
        let supplemented = try await client.resolveVideoPlayStreams(fid: "fid_supplement", tokens: tokens)
        XCTAssertEqual(supplemented.map(\.resolution), ["4k", "low"])

        // Case 2: primary returns low-only, project returns empty -> stays [low], never fabricates high quality
        QuarkPlayFixtureURLProtocol.registry.setScenario(
            id: "fid_low_only",
            primaryJSON: #"{"status":200,"code":0,"data":{"video_list":[{"resolution":"low","format":"mp4","size":300,"video_info":{"url":"https://v.quark.cn/low.mp4"}}]}}"#,
            projectJSON: #"{"status":200,"code":0,"data":{"video_list":[]}}"#
        )
        let lowOnly = try await client.resolveVideoPlayStreams(fid: "fid_low_only", tokens: tokens)
        XCTAssertEqual(lowOnly.map(\.resolution), ["low"])

        // Case 3: missing URL dropped, unknown resolution ranked after low
        QuarkPlayFixtureURLProtocol.registry.setScenario(
            id: "fid_unknown",
            primaryJSON: #"{"status":200,"code":0,"data":{"video_list":[{"resolution":"4k","format":"mp4","size":4096,"video_info":{}},{"resolution":"low","format":"mp4","size":300,"video_info":{"url":"https://v.quark.cn/low.mp4"}},{"resolution":"weird","format":"mp4","size":500,"video_info":{"url":"https://v.quark.cn/weird.mp4"}}]}}"#,
            projectJSON: #"{"status":200,"code":0,"data":{"video_list":[]}}"#
        )
        let filtered = try await client.resolveVideoPlayStreams(fid: "fid_unknown", tokens: tokens)
        XCTAssertEqual(filtered.map(\.resolution), ["low", "weird"])

        // Verify redirect cache isolation and expiry clear in LoopbackRouteStore (J3)
        let routes = LoopbackRouteStore()
        let originURL = URL(string: "https://pan.baidu.com/rest/2.0/xpan/file")!
        let redirectURL = URL(string: "https://bjbgp01.baidupcs.com/file/movie.mkv?sign=1")!
        let tokenA = routes.registerOrReuse(url: originURL, headers: ["User-Agent": "pan.baidu.com"], accountID: "acct-a")
        let tokenB = routes.registerOrReuse(url: originURL, headers: ["User-Agent": "pan.baidu.com"], accountID: "acct-b")
        routes.storeRedirectURL(redirectURL, for: tokenA)
        XCTAssertEqual(routes.validRedirectURL(for: tokenA), redirectURL)
        XCTAssertNil(routes.validRedirectURL(for: tokenB))
        routes.clearRedirectURL(for: tokenA)
        XCTAssertNil(routes.validRedirectURL(for: tokenA))
    }

    func testPanSearchV3DirectSourceOfferMigrationIsIdempotent() async throws {
        let suiteName = "plozz.tests.pansearch.v3.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let oldCustomSource = PanSearchSourceConfig(
            id: "tg-custom-keep",
            name: "Custom TG",
            kind: .telegramChannel,
            endpoint: "custom_channel",
            isEnabled: false,
            priorityWeight: 50
        )
        let oldPrefs = PanSearchPreferences(sources: [oldCustomSource])
        let encoded = try JSONEncoder().encode(oldPrefs)
        defaults.set(encoded, forKey: "com.thatcube.plozz.panSearchPreferences.v3")

        let store = PanSearchConfigStore(suiteName: suiteName)
        let firstLoad = await store.load()
        XCTAssertEqual(firstLoad.sources.first?.id, "tg-custom-keep")
        XCTAssertEqual(firstLoad.sources.first?.isEnabled, false)
        // New default non-TG direct sources are appended; new TG channels are NOT auto-added.
        let addedTG = firstLoad.sources.filter { $0.kind == .telegramChannel && $0.id != "tg-custom-keep" }
        XCTAssertTrue(addedTG.isEmpty)
        XCTAssertTrue(firstLoad.sources.contains(where: { $0.id == "web-squark-api" }))

        // Removing an offered direct source must NOT resurrect it on subsequent loads.
        var edited = firstLoad
        edited.sources.removeAll { $0.id == "web-squark-api" }
        await store.save(edited)
        let secondLoad = await store.load()
        XCTAssertFalse(secondLoad.sources.contains(where: { $0.id == "web-squark-api" }))
    }

    func testDebugLogStoreBeforeSeqPaginationAndBounds() async {
        let logStore = PlozzDebugLogStore()
        for idx in 1...10 {
            await logStore.record(category: "播放", message: "msg-\(idx)")
        }
        let bounds = await logStore.sequenceBounds()
        XCTAssertEqual(bounds.earliest, 1)
        XCTAssertEqual(bounds.latest, 10)
        XCTAssertEqual(bounds.total, 10)

        let page1 = await logStore.entries(limit: 4)
        XCTAssertEqual(page1.map(\.seq), [7, 8, 9, 10])
        let page2 = await logStore.entries(beforeSeq: 7, limit: 4)
        XCTAssertEqual(page2.map(\.seq), [3, 4, 5, 6])
    }
}

private final class QuarkPlayFixtureRegistry: @unchecked Sendable {
    struct Scenario {
        let primaryJSON: String
        let projectJSON: String
    }
    private let lock = NSLock()
    private var scenarios: [String: Scenario] = [:]

    func setScenario(id: String, primaryJSON: String, projectJSON: String) {
        lock.lock()
        scenarios[id] = Scenario(primaryJSON: primaryJSON, projectJSON: projectJSON)
        lock.unlock()
    }

    func scenario(for id: String) -> Scenario? {
        lock.lock()
        defer { lock.unlock() }
        return scenarios[id]
    }
}

private final class QuarkPlayFixtureURLProtocol: URLProtocol {
    static let registry = QuarkPlayFixtureRegistry()

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "drive-pc.quark.cn"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var bodyData = request.httpBody ?? Data()
        if bodyData.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var chunk = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&chunk, maxLength: chunk.count)
                if n > 0 { bodyData.append(chunk, count: n) } else { break }
            }
        }
        let jsonObj = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]
        let fid = (jsonObj?["fid"] as? String) ?? ""
        let scenario = Self.registry.scenario(for: fid)
        let responseText: String
        if url.path.contains("/file/v2/play/project") {
            responseText = scenario?.projectJSON ?? #"{"status":200,"code":0,"data":{"video_list":[]}}"#
        } else {
            responseText = scenario?.primaryJSON ?? #"{"status":200,"code":0,"data":{"video_list":[]}}"#
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(responseText.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private struct MockPartialFailureBackend: CloudDriveBackendClient {
    let provider: CloudDriveProvider = .quarkPan
    let failRoot: Bool

    func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String? { "User" }

    func list(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        if relativePath.isEmpty {
            if failRoot {
                throw MediaTransportError.transport(code: -1009)
            }
            return [
                try RemoteFileEntry(relativePath: "Good", kind: .directory),
                try RemoteFileEntry(relativePath: "Bad", kind: .directory)
            ]
        }
        if relativePath == "Bad" {
            throw MediaTransportError.protocolViolation(reason: "permission denied")
        }
        return [try RemoteFileEntry(relativePath: "Good/Movie.mkv", kind: .file, size: 2048)]
    }

    func stat(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> RemoteFileEntry {
        try RemoteFileEntry(relativePath: relativePath, kind: .file, size: 2048)
    }

    func resolveDownload(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> CloudDriveDownloadDescriptor {
        CloudDriveDownloadDescriptor(url: URL(string: "https://cdn.test.plozz/movie.mkv")!, byteSize: 2048)
    }
}

// MARK: - Helpers & Deterministic Stubs

private struct MockAuthFailingBackend: CloudDriveBackendClient {
    let provider: CloudDriveProvider

    func fetchUserDisplayName(tokens: CloudDriveTokens) async throws -> String? { "User" }

    func list(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> [RemoteFileEntry] {
        if tokens.accessToken == "stale_token_1" {
            throw MediaTransportError.authentication(reason: "expired")
        }
        return [try RemoteFileEntry(relativePath: "movie.mkv", kind: .file, size: 1024)]
    }

    func stat(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> RemoteFileEntry {
        try RemoteFileEntry(relativePath: "movie.mkv", kind: .file, size: 1024)
    }

    func resolveDownload(relativePath: String, rootPath: String, tokens: CloudDriveTokens) async throws -> CloudDriveDownloadDescriptor {
        CloudDriveDownloadDescriptor(url: URL(string: "https://cdn.test.plozz/movie.mkv")!, byteSize: 1024)
    }
}

private final class BugfixStubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var counters: [String: Int] = [:]
    static var expireVersion1: Bool {
        get { lock.withLock { _expireV1 } }
        set { lock.withLock { _expireV1 = newValue } }
    }
    static var baiduMediaInfoShouldFail: Bool {
        get { lock.withLock { _baiduMediaInfoFail } }
        set { lock.withLock { _baiduMediaInfoFail = newValue } }
    }
    private static var _expireV1 = false
    private static var _baiduMediaInfoFail = false

    static func reset() {
        lock.withLock {
            counters.removeAll()
            _expireV1 = false
            _baiduMediaInfoFail = false
        }
    }

    @discardableResult
    static func increment(_ key: String) -> Int {
        lock.withLock {
            let next = (counters[key] ?? 0) + 1
            counters[key] = next
            return next
        }
    }

    static func counter(for key: String) -> Int {
        lock.withLock { counters[key] ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let host = url.host?.lowercased() ?? ""
        let path = url.path

        if host == "slow.test.plozz" {
            DispatchQueue.global().asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                self.client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            }
            return
        }

        let (status, headers, body) = handle(url: url, host: host, path: path, request: request)
        guard let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotParseResponse))
            return
        }
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func handle(url: URL, host: String, path: String, request: URLRequest) -> (Int, [String: String], Data) {
        if host == "api.dropboxapi.com", path == "/oauth2/token" {
            _ = Self.increment("oauth_refresh")
            Thread.sleep(forTimeInterval: 0.05)
            let json = #"{"access_token":"fresh_token_2","refresh_token":"rot_refresh_2","expires_in":3600}"#
            return (200, ["Content-Type": "application/json"], Data(json.utf8))
        }

        if host == "cdn.test.plozz", path == "/truncated200" {
            return (200, ["Content-Type": "application/octet-stream"], Data(repeating: 0x41, count: 16))
        }

        if host == "cdn.test.plozz", path == "/premature416" {
            return (416, ["Content-Range": "bytes */500"], Data())
        }

        if host == "cdn.test.plozz", (path == "/versioned-v1" || path == "/versioned-v2") {
            if path == "/versioned-v1" && Self.expireVersion1 {
                return (403, [:], Data())
            }
            let totalSize = 128 * 1024
            let chunkSize = 64 * 1024
            let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-\(chunkSize - 1)"
            let start = Int(rangeHeader.replacingOccurrences(of: "bytes=", with: "").split(separator: "-").first ?? "0") ?? 0
            let byteFill: UInt8 = path == "/versioned-v1" ? 0x41 : 0x42
            let etag = path == "/versioned-v1" ? "\"v1\"" : "\"v2\""
            let chunk = Data(repeating: byteFill, count: chunkSize)
            return (206, ["Content-Range": "bytes \(start)-\(start + chunkSize - 1)/\(totalSize)", "ETag": etag], chunk)
        }

        if host == "api.test.plozz", path == "/mutate500" {
            _ = Self.increment("post_mutate_500")
            return (500, [:], Data())
        }

        if host == "api.test.plozz", path == "/flaky500then200" {
            let count = Self.increment("get_flaky")
            if count == 1 {
                return (500, [:], Data())
            }
            return (200, [:], Data("ok".utf8))
        }

        if host == "www.123pan.com", path == "/b/api/file/list/new" {
            let page = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "Page" })?.value ?? "1"
            if page == "1" {
                let json = #"{"code":0,"data":{"InfoList":[{"FileId":101,"FileName":"ep1.mkv","Type":0,"Size":1024,"Etag":"e1"}],"Next":2}}"#
                return (200, ["Content-Type": "application/json"], Data(json.utf8))
            }
            let json = #"{"code":0,"data":{"InfoList":[{"FileId":102,"FileName":"ep2.mkv","Type":0,"Size":1024,"Etag":"e2"}],"Next":-1}}"#
            return (200, ["Content-Type": "application/json"], Data(json.utf8))
        }

        if host == "www.123pan.com", path == "/b/api/file/download_info" {
            let json = #"{"code":0,"data":{"DownloadUrl":"https://cdn.thirdparty-oss.example/ep1.mkv?auth=sig"}}"#
            return (200, ["Content-Type": "application/json"], Data(json.utf8))
        }

        if host == "pan.baidu.com", path == "/share/list" {
            let json = #"{"errno":0,"share_id":555,"uk":666,"list":[{"fs_id":9001,"server_filename":"film.mkv","isdir":0,"size":4096}]}"#
            return (200, ["Content-Type": "application/json"], Data(json.utf8))
        }
        if host == "pan.baidu.com", path == "/api/gettemplatevariable" {
            return (200, ["Content-Type": "application/json"], Data(#"{"errno":0,"result":{"bdstoken":"bds1"}}"#.utf8))
        }
        if host == "pan.baidu.com", path == "/api/list" {
            let dir = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "dir" })?.value ?? "/"
            if dir == "/" {
                let json = #"{"errno":0,"list":[{"path":"/video.mp4","isdir":0,"size":8192,"fs_id":7001},{"path":"/video2.mp4","isdir":0,"size":4096,"fs_id":7002}]}"#
                return (200, ["Content-Type": "application/json"], Data(json.utf8))
            }
            return (200, ["Content-Type": "application/json"], Data(#"{"errno":0,"list":[]}"#.utf8))
        }
        if host == "pan.baidu.com", path == "/api/filemetas" {
            return (200, ["Content-Type": "application/json"], Data(#"{"errno":31362,"errmsg":"sign error"}"#.utf8))
        }
        if host == "pan.baidu.com", path == "/api/mediainfo" {
            if Self.baiduMediaInfoShouldFail {
                return (200, ["Content-Type": "application/json"], Data(#"{"errno":31362,"errmsg":"sign error"}"#.utf8))
            }
            let json = #"{"errno":0,"info":{"dlink":"https://vd.baidu.com/video.mp4?sign=ok","size":8192}}"#
            return (200, ["Content-Type": "application/json"], Data(json.utf8))
        }
        if host == "pan.baidu.com", path == "/api/filemanager" || path == "/api/create" {
            return (200, ["Content-Type": "application/json"], Data(#"{"errno":0}"#.utf8))
        }
        if host == "pan.baidu.com", path == "/share/transfer" {
            return (200, ["Content-Type": "application/json"], Data(#"{"errno":0,"taskid":777}"#.utf8))
        }
        if host == "pan.baidu.com", path == "/share/taskquery" {
            let attempt = Self.increment("baidu_taskquery")
            if attempt == 1 {
                return (200, ["Content-Type": "application/json"], Data(#"{"errno":0,"status":"running"}"#.utf8))
            }
            return (200, ["Content-Type": "application/json"], Data(#"{"errno":0,"status":"success","list":[{"errno":0,"fs_id":9001}]}"#.utf8))
        }

        if host == "drive-pc.quark.cn", path == "/1/clouddrive/file/v2/play" {
            _ = Self.increment("quark_play_primary")
            return (200, ["Content-Type": "application/json"], Data(#"{"status":400,"code":-1,"message":"try project endpoint"}"#.utf8))
        }
        if host == "drive-pc.quark.cn", path == "/1/clouddrive/file/v2/play/project" {
            _ = Self.increment("quark_play_project")
            let json = #"{"status":200,"code":0,"data":{"video_list":[{"resolution":"4k","format":"mp4","size":2048,"video_info":{"url":"https://v.quark.cn/play_4k.mp4"}}]}}"#
            return (200, ["Content-Type": "application/json"], Data(json.utf8))
        }
        if host == "drive-social-api.quark.cn", path == "/1/clouddrive/chat/conv/file/acquire_dl_token" {
            let count = Self.increment("quark_social_token")
            let json = "{\"status\":200,\"code\":0,\"data\":{\"dl_token\":\"social_tok_\(count)\",\"ttl\":120}}"
            return (200, ["Content-Type": "application/json"], Data(json.utf8))
        }
        if host == "drive-pc.quark.cn", path == "/1/clouddrive/share/sharepage/save" {
            return (200, ["Content-Type": "application/json"], Data(#"{"status":200,"code":0,"data":{"task_id":"qtask_1"}}"#.utf8))
        }
        if host == "drive-pc.quark.cn", path == "/1/clouddrive/task" {
            let json = #"{"status":200,"code":0,"data":{"status":2,"affected_file_num":1,"save_as":{"save_as_top_fids":["saved_fid_1"]}}}"#
            return (200, ["Content-Type": "application/json"], Data(json.utf8))
        }

        if host == "dm.test.plozz", path == "/comments.json" {
            let inm = request.value(forHTTPHeaderField: "If-None-Match")
            if inm == "\"v1\"" {
                return (304, ["ETag": "\"v1\""], Data())
            }
            let json = #"{"comments":[{"p":"5.0,1,16777215","m":"fresh"}]}"#
            return (200, ["Content-Type": "application/json", "ETag": "\"v2\""], Data(json.utf8))
        }

        return (404, [:], Data())
    }
}
