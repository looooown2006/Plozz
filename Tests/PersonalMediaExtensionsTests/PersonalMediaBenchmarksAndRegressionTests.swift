import XCTest
import Foundation
import MediaTransportCore
import AppRuntime
@testable import MediaTransportCloudDrive
@testable import MediaTransportLocal
@testable import ProviderFnOS
@testable import FeatureAppleAI
@testable import FeatureDanmaku
@testable import FeaturePersonalMedia
#if os(iOS)
@testable import AppShelliOS
#endif

// MARK: - Deterministic Range Stub URLProtocol (for O(1) LRU Chunk Cache Tests)

private final class RangeChunkStubProtocol: URLProtocol, @unchecked Sendable {
    private final class Store: @unchecked Sendable {
        let lock = NSLock()
        var payloads: [String: Data] = [:]
        var requestCounts: [String: Int] = [:]
    }

    private static let store = Store()

    static func register(url: URL, payload: Data) {
        store.lock.lock()
        store.payloads[url.absoluteString] = payload
        store.requestCounts[url.absoluteString] = 0
        store.lock.unlock()
    }

    static func requestCount(for url: URL) -> Int {
        store.lock.lock()
        defer { store.lock.unlock() }
        return store.requestCounts[url.absoluteString] ?? 0
    }

    static func unregister(url: URL) {
        store.lock.lock()
        store.payloads.removeValue(forKey: url.absoluteString)
        store.requestCounts.removeValue(forKey: url.absoluteString)
        store.lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let key = request.url?.absoluteString else { return false }
        store.lock.lock()
        defer { store.lock.unlock() }
        return store.payloads[key] != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let payload: Data? = Self.store.lock.withLock {
            Self.store.requestCounts[url.absoluteString, default: 0] += 1
            return Self.store.payloads[url.absoluteString]
        }

        guard let fullData = payload else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        let total = fullData.count
        var lower = 0
        var upper = max(0, total - 1)
        var statusCode = 200
        var headers: [String: String] = ["Accept-Ranges": "bytes"]

        if let rangeHeader = request.value(forHTTPHeaderField: "Range"),
           rangeHeader.hasPrefix("bytes=") {
            let spec = rangeHeader.dropFirst("bytes=".count)
            let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2, let start = Int(parts[0]) {
                lower = max(0, min(start, total - 1))
                let parsedEnd = Int(parts[1]) ?? (total - 1)
                upper = max(lower, min(parsedEnd, total - 1))
                statusCode = 206
                headers["Content-Range"] = "bytes \(lower)-\(upper)/\(total)"
            }
        }

        let slice = total > 0 ? fullData.subdata(in: lower..<(upper + 1)) : Data()
        headers["Content-Length"] = "\(slice.count)"

        if let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: slice)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

// MARK: - N20: Comprehensive Regression & Micro-Benchmark Suite

final class PersonalMediaBenchmarksAndRegressionTests: XCTestCase {

    // MARK: - 1. CloudDriveRangeByteSource O(1) LRU Cache & Zero-Copy Slice

    func testCloudDriveRangeByteSourceO1LRUCacheHitsZeroCopyAndShutdown() async throws {
        let chunkSize = 64 * 1024
        let totalSize = chunkSize * 6
        var raw = Data(count: totalSize)
        raw.withUnsafeMutableBytes { ptr in
            guard let bytes = ptr.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<totalSize {
                bytes[i] = UInt8((i * 31 + 7) & 0xFF)
            }
        }

        let url = URL(string: "https://stub.plozz.local/lru-\(UUID().uuidString).bin")!
        RangeChunkStubProtocol.register(url: url, payload: raw)
        defer { RangeChunkStubProtocol.unregister(url: url) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RangeChunkStubProtocol.self]
        let session = URLSession(configuration: config)

        let descriptor = CloudDriveDownloadDescriptor(url: url, byteSize: Int64(totalSize))
        let source = CloudDriveRangeByteSource(
            initialDescriptor: descriptor,
            session: session,
            chunkSize: chunkSize,
            maxCachedChunks: 4,
            maxPrefetchChunks: 0,
            refreshDescriptor: { descriptor }
        )

        // Cold read of chunk 0
        let first = try await source.read(at: 1024, length: 4096)
        XCTAssertEqual(first.count, 4096)
        XCTAssertEqual(first.startIndex, 0, "Zero-copy slice must preserve startIndex == 0")
        XCTAssertEqual(first, raw.subdata(in: 1024..<(1024 + 4096)))
        XCTAssertEqual(RangeChunkStubProtocol.requestCount(for: url), 1)

        // 200 hot cache hits within chunk 0 must trigger ZERO extra HTTP requests (O(1) LRU fast path)
        let startClock = ContinuousClock.now
        for step in 0..<200 {
            let offset = Int64((step * 128) % (chunkSize - 512))
            let slice = try await source.read(at: offset, length: 512)
            XCTAssertEqual(slice.startIndex, 0)
            XCTAssertEqual(slice.count, 512)
        }
        let elapsed = ContinuousClock.now - startClock
        XCTAssertEqual(RangeChunkStubProtocol.requestCount(for: url), 1, "All hot reads must hit LRU cache")
        XCTAssertLessThan(elapsed, .seconds(2), "200 O(1) LRU hits should complete rapidly")

        // Cross-chunk read spanning chunk 0 and chunk 1
        let crossOffset = Int64(chunkSize - 256)
        let cross = try await source.read(at: crossOffset, length: 512)
        XCTAssertEqual(cross, raw.subdata(in: Int(crossOffset)..<(Int(crossOffset) + 512)))

        // Shutdown cancels future reads cleanly (B07)
        await source.shutdown()
        do {
            _ = try await source.read(at: 0, length: 64)
            XCTFail("Expected cancelled error after shutdown")
        } catch {
            // Expected cancellation error
        }
    }

    // MARK: - 2. O(log N) Danmaku Scheduler, Heatmap, Filter Engine & Local Importer

    func testDanmakuSchedulerBinarySearchMicroBenchmarkAndHeatmap() {
        let count = 50_000
        let sorted = (0..<count).map { i in
            DanmakuComment(timeSeconds: Double(i) * 0.05, text: "弹幕\(i)")
        }

        let start = ContinuousClock.now
        for probe in stride(from: 0.0, to: 2400.0, by: 24.0) {
            let slice = DanmakuScheduler.visibleSlice(in: sorted, windowStart: probe, windowEnd: probe + 8.0)
            XCTAssertFalse(slice.isEmpty)
            XCTAssertGreaterThanOrEqual(slice.first!.timeSeconds, probe)
            XCTAssertLessThanOrEqual(slice.last!.timeSeconds, probe + 8.0)
        }
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .milliseconds(500), "100 binary-search windows over 50k comments must stay sub-500ms")

        // Heatmap peak detection & O(1) energy lookup (N07)
        var peakComments: [DanmakuComment] = []
        for i in 0..<100 {
            peakComments.append(DanmakuComment(timeSeconds: Double(i) * 6.0, text: "普通"))
        }
        for _ in 0..<80 {
            peakComments.append(DanmakuComment(timeSeconds: 300.0, text: "前方高能！"))
        }
        let heatmap = DanmakuHeatmapGenerator.generate(from: peakComments, duration: 600.0, bucketCount: 60)
        XCTAssertEqual(heatmap.buckets.count, 60)
        XCTAssertFalse(heatmap.peaks.isEmpty)
        XCTAssertGreaterThan(heatmap.energy(at: 300.0), 0.7)
        XCTAssertLessThan(heatmap.energy(at: 50.0), heatmap.energy(at: 300.0))
    }

    func testDanmakuFilterEngineAndLocalImporter() {
        var rules = DanmakuFilterRuleSet()
        rules.allowTop = false
        rules.blockedKeywords = ["剧透"]
        rules.blockedRegexPatterns = [#"\d{6,}"#, "[invalid_regex"]
        rules.deduplicateRepeatedText = true
        rules.maxCommentsPerSecond = 2

        let engine = DanmakuFilterEngine(ruleSet: rules)
        XCTAssertEqual(engine.invalidRegexPatterns.count, 1)

        let input = [
            DanmakuComment(timeSeconds: 10.0, mode: .scroll, text: "正常弹幕"),
            DanmakuComment(timeSeconds: 10.1, mode: .scroll, text: "正常弹幕"),
            DanmakuComment(timeSeconds: 10.2, mode: .top, text: "顶部禁止"),
            DanmakuComment(timeSeconds: 10.3, mode: .scroll, text: "这里有剧透内容"),
            DanmakuComment(timeSeconds: 10.4, mode: .scroll, text: "广告 12345678"),
            DanmakuComment(timeSeconds: 10.5, mode: .scroll, text: "第二条通过"),
            DanmakuComment(timeSeconds: 10.6, mode: .scroll, text: "超出每秒上限"),
        ]
        let (filtered, stats) = engine.filter(input)
        XCTAssertEqual(filtered.count, 2)
        XCTAssertEqual(stats.blockedByMode, 1)
        XCTAssertEqual(stats.blockedByKeyword, 1)
        XCTAssertEqual(stats.blockedByRegex, 1)
        XCTAssertEqual(stats.blockedByDuplicate, 1)
        XCTAssertEqual(stats.blockedByDensityCap, 1)

        // Local ASS import & time-shift (N06)
        let assText = """
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:05.50,0:00:10.00,Default,,0,0,0,,{\\an8}高能名场面
        Dialogue: 0,0:00:02.00,0:00:06.00,Default,,0,0,0,,普通滚动弹幕
        """
        let imported = DanmakuLocalImporter.importText(
            assText,
            formatHint: .ass,
            options: DanmakuImportOptions(timeOffsetSeconds: -3.0, dropNegativeAfterShift: true)
        )
        XCTAssertEqual(imported.comments.count, 1)
        XCTAssertEqual(imported.comments[0].text, "高能名场面")
        XCTAssertEqual(imported.comments[0].timeSeconds, 2.5, accuracy: 0.01)
    }

    // MARK: - 3. O(1) RecordsStore Index Micro-Benchmark & Markdown Export

    @MainActor
    func testRecordsStoreO1IndexLookupUpdateAndMarkdownExport() async {
        let suiteName = "plozz.tests.bench.records.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PersonalMediaRecordsStore(defaults: defaults)
        for idx in 0..<500 {
            store.upsertHistory(WatchHistoryEntry(
                id: "item_\(idx)",
                title: "Episode \(idx)",
                fileName: "ep_\(idx).mkv",
                sourceName: "百度网盘",
                positionSeconds: Double(idx),
                durationSeconds: 3600
            ))
        }

        let start = ContinuousClock.now
        for idx in 0..<500 {
            let found = store.historyEntry(for: "item_\(idx)")
            XCTAssertNotNil(found)
            store.updateProgress(id: "item_\(idx)", positionSeconds: Double(idx) + 120, durationSeconds: 3600)
        }
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .seconds(1), "500 O(1) lookups + progress updates must be fast")
        XCTAssertEqual(store.historyEntry(for: "item_499")?.positionSeconds, 619)
        XCTAssertEqual(store.cachedCategoryCounts[.video], 500)

        store.addNote(mediaID: "item_1", mediaTitle: "Episode 1", timestampSeconds: 95, content: "转场很丝滑", tags: ["剪辑", "分镜"])
        let markdown = store.exportNotesMarkdown(forMediaID: "item_1")
        XCTAssertTrue(markdown.contains("Episode 1"))
        XCTAssertTrue(markdown.contains("01:35"))
        XCTAssertTrue(markdown.contains("转场很丝滑"))
        await store.flushPersistence()
    }

    // MARK: - 4. MediaFilenameParser (N05) & ShareLinkImportParser (N03)

    func testMediaFilenameParserExtractsAllMetadataAndCachesBatch() {
        let parser = MediaFilenameParser.shared
        parser.clearCache()

        let movie = parser.parse("Dune.Part.Two.2024.2160p.UHD.BluRay.DV.HDR10+.HEVC.TrueHD.7.1.Atmos-GROUP.mkv")
        XCTAssertEqual(movie.cleanTitle, "Dune Part Two")
        XCTAssertEqual(movie.year, 2024)
        XCTAssertEqual(movie.resolution, .uhd4k)
        XCTAssertTrue(movie.dynamicRange.contains(.dolbyVision))
        XCTAssertEqual(movie.videoCodec, .hevc)
        XCTAssertTrue(movie.audioCodecs.contains(.dolbyAtmos))
        XCTAssertFalse(movie.isTVShow)

        let episode = parser.parse("Severance.S02E03-E04.1080p.WEB-DL.AV1.DDP5.1.mkv")
        XCTAssertEqual(episode.season, 2)
        XCTAssertEqual(episode.episode, 3)
        XCTAssertEqual(episode.endEpisode, 4)
        XCTAssertEqual(episode.resolution, .fhd1080p)
        XCTAssertEqual(episode.videoCodec, .av1)
        XCTAssertTrue(episode.isTVShow)

        let batchNames = (0..<300).map { "Show.Name.S01E\(String(format: "%02d", ($0 % 24) + 1)).1080p.HEVC.mkv" }
        let start = ContinuousClock.now
        let parsed = parser.parseBatch(batchNames)
        let elapsed = ContinuousClock.now - start
        XCTAssertEqual(parsed.count, 300)
        XCTAssertLessThan(elapsed, .seconds(1))
    }

    func testShareLinkImportParserHandlesBaiduWebDAVAndMultiLineClipboard() {
        let baiduClipboard = "通过百度网盘分享的文件：4K合集\n链接：https://pan.baidu.com/s/1abcXYZ987654 提取码：a1b2"
        let baidu = ShareLinkImportParser.parse(baiduClipboard)
        XCTAssertEqual(baidu?.kind, .cloudShare)
        XCTAssertEqual(baidu?.provider, .baiduPan)
        XCTAssertEqual(baidu?.extractionCode, "a1b2")

        let webdav = ShareLinkImportParser.parse("davs://alice:s3cr3t@nas.local:5006/Movies/4K")
        XCTAssertEqual(webdav?.kind, .webDAV)
        XCTAssertEqual(webdav?.host, "nas.local")
        XCTAssertEqual(webdav?.port, 5006)
        XCTAssertEqual(webdav?.username, "alice")
        XCTAssertEqual(webdav?.password, "s3cr3t")
        XCTAssertEqual(webdav?.useTLS, true)

        let multi = ShareLinkImportParser.parseAll(in: """
        1) https://www.123pan.com/s/TestShare-1234 提取码: 9x8y
        2) dav://demo:pass@192.168.1.10:8080/media
        """)
        XCTAssertEqual(multi.count, 2)
        XCTAssertEqual(multi[0].provider, .cloud123)
        XCTAssertEqual(multi[0].extractionCode, "9x8y")
        XCTAssertEqual(multi[1].kind, .webDAV)
    }

    // MARK: - 5. CloudDriveSearchEngine (N01) & StorageDiagnosticsService (N04)

    func testCloudDriveSearchEngineAndTokenHealthEvaluation() async throws {
        let suiteName = "plozz.tests.search.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let engine = CloudDriveSearchEngine(defaults: defaults)
        let account = CloudDriveAccount(id: "acc1", provider: .baiduPan, displayName: "我的网盘")
        let entries = [
            try RemoteFileEntry(relativePath: "Movies/Interstellar.2014.4K.mkv", kind: .file, size: 12_000_000_000),
            try RemoteFileEntry(relativePath: "Movies/Inception.2010.mkv", kind: .file, size: 8_000_000_000),
            try RemoteFileEntry(relativePath: "Anime/Frieren.S01E01.mkv", kind: .file, size: 1_500_000_000),
        ]
        let stats = await engine.indexEntries(entries, for: account)
        XCTAssertEqual(stats.indexedEntryCount, 3)

        let hits = await engine.search(query: "interstellar 4k", onlyFiles: true)
        XCTAssertEqual(hits.first?.entry.name, "Interstellar.2014.4K.mkv")
        let recent = await engine.recentQueries()
        XCTAssertEqual(recent.first, "interstellar 4k")

        // Token health states
        let now = Date()
        XCTAssertEqual(StorageDiagnosticsService.evaluateTokenHealth(nil, now: now).status, .missing)
        XCTAssertEqual(
            StorageDiagnosticsService.evaluateTokenHealth(
                CloudDriveTokens(accessToken: "ok", expiresAt: now.addingTimeInterval(7200)),
                now: now
            ).status,
            .valid
        )
        XCTAssertEqual(
            StorageDiagnosticsService.evaluateTokenHealth(
                CloudDriveTokens(accessToken: "soon", expiresAt: now.addingTimeInterval(600)),
                now: now
            ).status,
            .expiringSoon
        )
        XCTAssertEqual(
            StorageDiagnosticsService.evaluateTokenHealth(
                CloudDriveTokens(accessToken: "exp", refreshToken: "ref", expiresAt: now.addingTimeInterval(-10)),
                now: now
            ).status,
            .expiredRefreshable
        )
        XCTAssertEqual(
            StorageDiagnosticsService.evaluateTokenHealth(
                CloudDriveTokens(accessToken: "exp", refreshToken: nil, expiresAt: now.addingTimeInterval(-10)),
                now: now
            ).status,
            .expiredNoRefresh
        )
    }

    // MARK: - 6. SleepTimer (N11), ABLoop (N12), IntroOutro (N14), PrivacyLock (N13), HomeLayout (N15)

    @MainActor
    func testSleepTimerFadeOutAndEndOfEpisode() {
        let controller = SleepTimerController()
        controller.fadeOutDurationSeconds = 10.0

        var volumeFactors: [Float] = []
        var expiredCount = 0
        controller.onVolumeFactorChange = { volumeFactors.append($0) }
        controller.onTimerExpired = { expiredCount += 1 }

        controller.start(preset: .custom(minutes: 1))
        XCTAssertTrue(controller.isActive)
        controller.tick(elapsedSeconds: 55.0)
        XCTAssertLessThan(volumeFactors.last ?? 1.0, 1.0, "Volume should fade inside final 10 seconds")
        controller.tick(elapsedSeconds: 5.0)
        XCTAssertEqual(expiredCount, 1)
        XCTAssertFalse(controller.isActive)

        controller.start(preset: .endOfEpisode)
        XCTAssertTrue(controller.isActive)
        controller.notifyEpisodeEnded()
        XCTAssertEqual(expiredCount, 2)
        XCTAssertFalse(controller.isActive)
    }

    @MainActor
    func testABLoopEvaluationRepeatLimitAndClipsPersistence() async {
        let suiteName = "plozz.tests.abloop.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = ABLoopAndClipsStore(defaults: defaults)
        store.maxRepeats = 2
        store.setPointA(30.0, mediaID: "ep1")
        store.setPointB(45.0, mediaID: "ep1")

        XCTAssertNil(store.evaluatePlaybackTime(35.0, mediaID: "ep1"))
        XCTAssertEqual(store.evaluatePlaybackTime(45.2, mediaID: "ep1"), 30.0)
        XCTAssertEqual(store.evaluatePlaybackTime(45.5, mediaID: "ep1"), 30.0)
        // Third boundary crossing exceeds maxRepeats == 2 and disables loop
        XCTAssertNil(store.evaluatePlaybackTime(46.0, mediaID: "ep1"))

        let clip = store.saveClip(mediaID: "ep1", title: "精彩打戏", startSeconds: 100, endSeconds: 140)
        XCTAssertNotNil(clip)
        XCTAssertEqual(store.clips(for: "ep1").count, 1)
        if let clip {
            store.applyClip(clip)
            XCTAssertEqual(store.pointA, 100)
            XCTAssertEqual(store.pointB, 140)
            store.deleteClip(id: clip.id)
        }
        XCTAssertTrue(store.clips(for: "ep1").isEmpty)
        await store.flushPersistence()
    }

    @MainActor
    func testIntroOutroSkipEngineChaptersAndAutoVsPrompt() async {
        let suiteName = "plozz.tests.introoutro.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let engine = IntroOutroSkipEngine(defaults: defaults)
        let chapters = [
            MediaChapterSpan(title: "Opening Credits", startSeconds: 10, endSeconds: 100),
            MediaChapterSpan(title: "Main Story", startSeconds: 100, endSeconds: 1320),
            MediaChapterSpan(title: "Ending Theme", startSeconds: 1320, endSeconds: 1410),
        ]
        let detected = engine.detectFromChapters(chapters, seriesID: "series_1")
        XCTAssertEqual(detected?.introStart, 10)
        XCTAssertEqual(detected?.introEnd, 100)
        XCTAssertEqual(detected?.outroStart, 1320)

        engine.beginEpisode(episodeID: "ep1")
        let promptAction = engine.evaluate(seriesID: "series_1", currentTime: 25, duration: 1410, style: .promptButton)
        if case .showPrompt(let prompt) = promptAction {
            XCTAssertEqual(prompt.kind, .intro)
            XCTAssertEqual(prompt.targetSeconds, 100)
        } else {
            XCTFail("Expected .showPrompt for intro in promptButton mode")
        }

        engine.beginEpisode(episodeID: "ep2")
        let autoAction = engine.evaluate(seriesID: "series_1", currentTime: 20, duration: 1410, style: .automatic)
        XCTAssertEqual(autoAction, .autoSkip(targetSeconds: 100, kind: .intro))
        // Second call in same episode must not re-skip
        XCTAssertEqual(engine.evaluate(seriesID: "series_1", currentTime: 22, duration: 1410, style: .automatic), .none)
        await engine.flushPersistence()
    }

    @MainActor
    func testPrivacyLockPINAndBackgroundDelayAndHomeLayoutNormalization() async {
        let suiteName = "plozz.tests.privacy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = PrivacyLockManager(defaults: defaults)
        XCTAssertTrue(manager.setPIN("2468"))
        manager.setLockEnabled(true)
        manager.setLockDelay(.minutes1)
        manager.lockNow()
        XCTAssertTrue(manager.isLocked)

        XCTAssertFalse(manager.unlockWithPIN("0000"))
        XCTAssertTrue(manager.isLocked)
        XCTAssertTrue(manager.unlockWithPIN("2468"))
        XCTAssertFalse(manager.isLocked)

        let bgTime = Date()
        manager.recordBackgroundEntry(at: bgTime)
        manager.evaluateLockOnForeground(at: bgTime.addingTimeInterval(30))
        XCTAssertFalse(manager.isLocked, "Within 60s grace period should stay unlocked")
        manager.recordBackgroundEntry(at: bgTime)
        manager.evaluateLockOnForeground(at: bgTime.addingTimeInterval(90))
        XCTAssertTrue(manager.isLocked, "Past 60s delay must re-lock")
        await manager.flushPersistence()

        // Home layout normalization (N15)
        let normalized = HomeSectionConfig.normalized([
            HomeSectionConfig(kind: .movies, isVisible: false, order: 5),
            HomeSectionConfig(kind: .movies, isVisible: true, order: 1),
        ])
        XCTAssertEqual(normalized.count, HomeSectionKind.allCases.count)
        XCTAssertEqual(normalized.map(\.order), Array(0..<HomeSectionKind.allCases.count))
    }

    // MARK: - 7. External Subtitles (P15), Audio Equalizer (N10), Glossary (N08), Ring Buffer (P07)

    func testExternalSubtitleParserAndAudioEqualizerAndGlossary() {
        let srt = """
        1
        00:00:01,000 --> 00:00:04,500
        Hello <i>Plozz</i>

        2
        00:00:10,000 --> 00:00:15,000
        Second Cue
        """
        let cues = ExternalSubtitleParser.parse(content: srt)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(ExternalSubtitleParser.activeCue(in: cues, at: 2.0)?.text, "Hello Plozz")
        XCTAssertNil(ExternalSubtitleParser.activeCue(in: cues, at: 7.0))

        // Audio Equalizer (N10)
        var eqConfig = AudioEqualizerConfig(isEnabled: true, preset: .cinema)
        eqConfig.setGainDB(6.0, forBand: 0)
        XCTAssertEqual(eqConfig.preset, .custom)
        let eq = AudioEqualizerEngine(config: eqConfig)
        var pcm = (0..<2048).map { i -> Float in
            i == 100 ? .nan : sin(Float(i) * 0.05) * 0.4
        }
        pcm.withUnsafeMutableBufferPointer { buf in
            if let base = buf.baseAddress {
                eq.processInPlace(samples: base, count: buf.count, channel: 0)
            }
        }
        XCTAssertTrue(pcm.allSatisfy { $0.isFinite }, "Equalizer output must sanitize NaN/Inf")

        // AI Subtitle Glossary (N08)
        let glossary = AISubtitleGlossaryEngine(entries: [
            AISubtitleGlossaryEntry(sourceTerm: "AT Field", replacement: "绝对领域", scope: .both),
            AISubtitleGlossaryEntry(sourceTerm: "AT", replacement: "不该先匹配", scope: .both),
        ])
        XCTAssertEqual(glossary.apply(to: "Deploy AT Field now", scope: .translated), "Deploy 绝对领域 now")

        // Ring buffer O(1) wraparound + O(log N) lookup (P07)
        var ring = AISubtitleCueRingBuffer(capacity: 32)
        for i in 0..<50 {
            ring.append(AISubtitleCue(originalText: "line \(i)", timestamp: Double(i) * 2.0))
        }
        XCTAssertEqual(ring.count, 32)
        XCTAssertEqual(ring.first?.originalText, "line 18")
        XCTAssertEqual(ring.last?.originalText, "line 49")
    }

    // MARK: - 8. Transport Diagnostics Registry (P19) & iOS DeepLink / QuickActions (N17..N19)

    func testTransportDiagnosticsRegistryTracksHealthAndLatency() {
        let registry = MediaShareTransportDiagnosticsRegistry()
        registry.register(transportIdentifiers: ["smb", "webdav", "baidu-pan"])
        registry.recordConnectSuccess(transportIdentifier: "smb", latencyMs: 14.5)
        registry.recordConnectFailure(transportIdentifier: "webdav", latencyMs: 80.0, errorDescription: "timeout")

        let snapshots = registry.snapshot()
        XCTAssertEqual(snapshots.map(\.transportIdentifier), ["smb", "webdav", "baidu-pan"])
        XCTAssertEqual(snapshots[0].connectSuccessCount, 1)
        XCTAssertTrue(snapshots[0].isHealthy)
        XCTAssertEqual(snapshots[1].connectFailureCount, 1)
        XCTAssertFalse(snapshots[1].isHealthy)
        XCTAssertEqual(snapshots[1].lastErrorDescription, "timeout")
    }

    #if os(iOS)
    @MainActor
    func testPlozzDeepLinkRouterQuickActionsAndCacheStats() {
        let playURL = URL(string: "plozz://play?url=https%3A%2F%2Fcdn.example.com%2Fvideo.mp4&title=Demo&ua=PlozzUA")!
        let parsedPlay = PlozzDeepLinkRouter.parse(playURL)
        XCTAssertEqual(
            parsedPlay,
            .playDirect(
                url: URL(string: "https://cdn.example.com/video.mp4")!,
                title: "Demo",
                headers: ["User-Agent": "PlozzUA"]
            )
        )

        // Reject unsafe schemes
        XCTAssertNil(PlozzDeepLinkRouter.parse(URL(string: "plozz://play?url=javascript:alert(1)")!))
        XCTAssertNil(PlozzDeepLinkRouter.parse(URL(string: "https://example.com/play?url=https://a.mp4")!))

        XCTAssertEqual(
            PlozzDeepLinkRouter.parse(URL(string: "plozz://storage/add?provider=baidu_pan")!),
            .addStorage(providerHint: "baidu_pan")
        )
        XCTAssertEqual(
            PlozzDeepLinkRouter.parse(URL(string: "plozz://wifi")!),
            .wifiTransfer
        )
        let oauthURL = URL(string: "plozz://oauth/baidu_pan?code=xyz123&state=st1")!
        XCTAssertEqual(
            PlozzDeepLinkRouter.parse(oauthURL),
            .oauthCallback(provider: "baidu_pan", code: "xyz123", state: "st1", error: nil, rawURL: oauthURL)
        )

        // Quick Actions (N19)
        let qa = AppQuickActionsManager()
        let items = qa.buildShortcutItems(continueWatchingTitle: "沙丘2")
        XCTAssertEqual(items.count, 5)
        XCTAssertEqual(items.first?.localizedSubtitle, "沙丘2")
        XCTAssertEqual(
            PlozzDeepLinkRouter.parse(URL(string: "plozz://pansearch?q=test")!),
            .panSearch(query: "test")
        )
        XCTAssertTrue(qa.handle(actionType: PlozzQuickAction.wifiTransfer.rawValue))
        XCTAssertEqual(qa.consumePendingAction(), .wifiTransfer)
        XCTAssertNil(qa.consumePendingAction())
        XCTAssertFalse(qa.handle(actionType: "com.unknown.action"))

        // Diagnostics Cache Stats (N17)
        let stats = AppDiagnosticsCacheStats()
        stats.record(hit: true)
        stats.record(hit: true)
        stats.record(hit: false)
        XCTAssertEqual(stats.hitRate(), 2.0 / 3.0, accuracy: 0.0001)
    }
    #endif
}
