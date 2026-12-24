import XCTest
import Foundation
import MediaTransportCore
@testable import MediaTransportCloudDrive
@testable import MediaTransportLocal
@testable import ProviderFnOS
@testable import FeatureAppleAI
@testable import FeatureDanmaku
@testable import FeaturePersonalMedia

final class PersonalMediaExtensionsTests: XCTestCase {

    // MARK: - Cloud Drive OAuth & Baidu Pan

    func testBaiduPanAuthorizationURLContainsMobileQRAndScopes() throws {
        let client = CloudDriveOAuthClient()
        let config = CloudDriveOAuthConfig(
            provider: .baiduPan,
            clientID: "test_app_key",
            redirectURI: "plozz://oauth/baidu_pan"
        )
        let url = try client.authorizationURL(config: config, state: "state123")
        let comps = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let items = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).compactMap { item in
            item.value.map { (item.name, $0) }
        })
        XCTAssertEqual(items["client_id"], "test_app_key")
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["state"], "state123")
        XCTAssertEqual(items["display"], "mobile")
        XCTAssertEqual(items["qrcode"], "1")
        XCTAssertEqual(items["scope"], "basic netdisk")
    }

    func testOAuthCallbackCodeExtractionValidatesState() throws {
        let client = CloudDriveOAuthClient()
        let callback = URL(string: "plozz://oauth/baidu_pan?code=abc999&state=s1")!
        XCTAssertEqual(try client.parseAuthorizationCode(from: callback, expectedState: "s1"), "abc999")
        XCTAssertThrowsError(try client.parseAuthorizationCode(from: callback, expectedState: "wrong"))
    }

    func testAllSevenCloudProvidersHaveUniqueValidTransportIdentifiers() throws {
        let ids = CloudDriveProvider.allCases.map(\.transportIdentifier)
        XCTAssertEqual(ids.count, 7)
        XCTAssertEqual(Set(ids).count, 7)
        XCTAssertTrue(ids.contains("cloud-quark-pan"))
        XCTAssertEqual(CloudDriveProvider.quarkPan.displayName, "夸克网盘")
        XCTAssertTrue(CloudDriveProvider.quarkPan.supportsCookieAuth)
        for id in ids {
            XCTAssertFalse(id.contains("_"), "MediaTransportEndpointIdentity forbids underscores in \(id)")
            let endpoint = try MediaTransportEndpointIdentity(transportIdentifier: id, host: "cloud.local")
            XCTAssertEqual(endpoint.transportIdentifier, id)
        }
    }

    func testQuarkPanShareLinkParserAndRedirectCookiePolicy() throws {
        let clipboard = "分享给你一部电影 https://pan.quark.cn/s/ab12cd34ef56 提取码：9k2m 快来保存！"
        let parsed = try XCTUnwrap(ShareLinkImportParser.parse(clipboard))
        XCTAssertEqual(parsed.kind, .quarkPanShare)
        XCTAssertEqual(parsed.provider, .quarkPan)
        XCTAssertEqual(parsed.shareID, "ab12cd34ef56")
        XCTAssertEqual(parsed.extractionCode, "9k2m")

        var original = URLRequest(url: URL(string: "https://drive-pc.quark.cn/1/clouddrive/file/download")!)
        original.setValue("__pus=abc; __puus=def", forHTTPHeaderField: "Cookie")
        original.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
        original.setValue("Bearer secret-token", forHTTPHeaderField: "Authorization")

        let trustedRedirect = URLRequest(url: URL(string: "https://dl-pc.quark.cn/file/movie.mkv")!)
        let appliedTrusted = CloudDriveRedirectHeaderPolicy.apply(original: original, redirected: trustedRedirect)
        XCTAssertEqual(appliedTrusted.value(forHTTPHeaderField: "Cookie"), "__pus=abc; __puus=def")
        XCTAssertEqual(appliedTrusted.value(forHTTPHeaderField: "Referer"), "https://pan.quark.cn/")
        XCTAssertNil(appliedTrusted.value(forHTTPHeaderField: "Authorization"))

        let downgradeRedirect = URLRequest(url: URL(string: "http://dl-pc.quark.cn/file/movie.mkv")!)
        let appliedDowngrade = CloudDriveRedirectHeaderPolicy.apply(original: original, redirected: downgradeRedirect)
        XCTAssertNil(appliedDowngrade.value(forHTTPHeaderField: "Cookie"))

        let untrustedRedirect = URLRequest(url: URL(string: "https://evil.example.com/file/movie.mkv")!)
        let appliedUntrusted = CloudDriveRedirectHeaderPolicy.apply(original: original, redirected: untrustedRedirect)
        XCTAssertNil(appliedUntrusted.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(appliedUntrusted.value(forHTTPHeaderField: "Authorization"))
    }

    func testDanmakuDuplicateFolderAndAhoCorasickGlossary() {
        let burst = [
            DanmakuComment(timeSeconds: 10.0, text: "前方高能"),
            DanmakuComment(timeSeconds: 10.4, text: "前方高能"),
            DanmakuComment(timeSeconds: 10.8, text: "前方高能"),
            DanmakuComment(timeSeconds: 11.0, text: "不同内容")
        ]
        let folded = DanmakuDuplicateFolder.fold(burst)
        XCTAssertLessThan(folded.foldedCount, folded.originalCount)
        XCTAssertEqual(folded.collapsedDuplicates, 2)

        let entries = [
            AISubtitleGlossaryEntry(sourceTerm: "foo", replacement: "bar", scope: .both),
            AISubtitleGlossaryEntry(sourceTerm: "bar", replacement: "baz", scope: .both)
        ]
        let replacer = AhoCorasickReplacer(entries: entries)
        // Single-pass prevents cascading foo -> bar -> baz corruption.
        XCTAssertEqual(replacer.apply(to: "foo and bar"), "bar and baz")

        // AI-05: Whole-word CJK boundary prevents matching inside compound words.
        let cjkReplacer = AhoCorasickReplacer(entries: [
            AISubtitleGlossaryEntry(sourceTerm: "猫", replacement: "CAT", scope: .both, isWholeWord: true)
        ])
        XCTAssertEqual(cjkReplacer.apply(to: "一只 猫 和 猫咪"), "一只 CAT 和 猫咪")

        // DM-02: ASS files starting with [Script Info] must not be misclassified as JSON.
        let assSample = """
        [Script Info]
        ScriptType: v4.00+
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:05.00,Default,,0,0,0,,hello ass
        """
        let importedASS = DanmakuLocalImporter.importText(assSample)
        XCTAssertEqual(importedASS.comments.count, 1)
        XCTAssertEqual(importedASS.comments.first?.text, "hello ass")

        // DM-03: Out-of-order comments must still honor per-second rate limits and dedup.
        var rules = DanmakuFilterRuleSet()
        rules.maxCommentsPerSecond = 1
        rules.deduplicateRepeatedText = true
        let engine = DanmakuFilterEngine(ruleSet: rules)
        let outOfOrder = [
            DanmakuComment(timeSeconds: 0.1, text: "first"),
            DanmakuComment(timeSeconds: 1.2, text: "second"),
            DanmakuComment(timeSeconds: 0.4, text: "third")
        ]
        let filtered = engine.filter(outOfOrder)
        XCTAssertEqual(filtered.filtered.count, 2)

        // PM-06: Finite huge Double timestamps must not trap during Int conversion.
        let hugeNote = VideoNoteEntry(mediaID: "m1", mediaTitle: "Huge", timestampSeconds: 1e100, content: "ok")
        XCTAssertEqual(hugeNote.formattedTimestamp, "00:00")

        // LOCAL-03: ZIP32 archive limit validation must reject >= 4 GiB files instead of silently skipping.
        let oversized = WiFiArchiveItem(
            archivePath: "movie.mkv",
            fileURL: URL(fileURLWithPath: "/tmp/movie.mkv"),
            byteSize: Int64(UInt32.max) + 1024,
            modifiedAt: Date()
        )
        XCTAssertThrowsError(try WiFiArchiveStreamer.validateArchiveLimits(items: [oversized], format: .zip))
        XCTAssertNoThrow(try WiFiArchiveStreamer.validateArchiveLimits(items: [oversized], format: .tar))
    }

    func testDanmakuBinarySearchWindowAndTwoStepEpisodeID() {
        let sorted = (0..<1000).map { idx in
            DanmakuComment(timeSeconds: Double(idx), text: "c\(idx)")
        }
        let slice = DanmakuScheduler.visibleSlice(in: sorted, windowStart: 100.0, windowEnd: 108.0)
        XCTAssertEqual(slice.count, 9)
        XCTAssertEqual(slice.first?.timeSeconds, 100.0)
        XCTAssertEqual(slice.last?.timeSeconds, 108.0)

        let searchJSON = """
        {"animes":[{"animeTitle":"Test","episodes":[{"episodeId":123456,"episodeTitle":"EP1"}]}]}
        """
        XCTAssertEqual(DanmakuService.extractFirstDanDanEpisodeID(from: Data(searchJSON.utf8)), 123456)
    }

    // MARK: - Apple AI Frame Interpolation Eligibility

    func testFrameInterpolationRejectsDolbyVisionHighFPSAnd4K() {
        let dv = AppleFrameInterpolationEngine.evaluateEligibility(width: 1920, height: 1080, fps: 24, isDolbyVision: true)
        XCTAssertFalse(dv.isEligible)

        let highFPS = AppleFrameInterpolationEngine.evaluateEligibility(width: 1920, height: 1080, fps: 60, isDolbyVision: false)
        XCTAssertFalse(highFPS.isEligible)

        let fourK = AppleFrameInterpolationEngine.evaluateEligibility(width: 3840, height: 2160, fps: 24, isDolbyVision: false)
        XCTAssertFalse(fourK.isEligible)
    }

    func testBenchmarkResultFormatsScoreSummary() {
        let r = AIFrameInterpolationBenchmarkResult(maxSupportedTier: .p1080, score: 94, averageFrameTimeMs: 6.2)
        XCTAssertEqual(r.summaryLabel, "1080P · 94 分")
    }

    // MARK: - Danmaku Parser

    func testDanmakuParsesDanDanJSONAndBilibiliXML() {
        let jsonStr = """
        {"comments":[{"p":"12.5,1,16777215,u1","m":"前方高能"},{"p":"20.0,5,16711680,u2","m":"顶部弹幕"}]}
        """
        let fromJSON = DanmakuService.parsePayload(Data(jsonStr.utf8))
        XCTAssertEqual(fromJSON.count, 2)
        XCTAssertEqual(fromJSON[0].text, "前方高能")
        XCTAssertEqual(fromJSON[1].mode, .top)

        let xmlStr = """
        <i><d p="33.2,4,25,65280,0,0,0,0">底部弹幕 &amp; 测试</d></i>
        """
        let fromXML = DanmakuService.parsePayload(Data(xmlStr.utf8))
        XCTAssertEqual(fromXML.count, 1)
        XCTAssertEqual(fromXML[0].mode, .bottom)
        XCTAssertEqual(fromXML[0].text, "底部弹幕 & 测试")
    }

    // MARK: - Personal Media Records & Video Notes

    @MainActor
    func testRecordsStorePersistsHistoryFavoritesAndNotes() {
        let suiteName = "plozz.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PersonalMediaRecordsStore(defaults: defaults)
        store.upsertHistory(WatchHistoryEntry(
            id: "v1",
            title: "S01E01",
            fileName: "S01E01.mp4",
            sourceName: "百度网盘",
            byteSize: 2_520_000_000,
            positionSeconds: 1200,
            durationSeconds: 2280
        ))
        XCTAssertEqual(store.history.count, 1)
        XCTAssertEqual(store.history[0].remainingLabel, "还剩 18 分钟")

        store.addNote(mediaID: "v1", mediaTitle: "S01E01", timestampSeconds: 125, content: "经典台词")
        XCTAssertEqual(store.notes.count, 1)
        XCTAssertEqual(store.notes[0].formattedTimestamp, "02:05")

        store.addFavorite(FolderFavoriteEntry(title: "美剧合集", path: "/TV", sourceName: "百度网盘"))
        XCTAssertEqual(store.favorites.count, 1)
    }

    // MARK: - Audio Volume Boost Processor

    func testAudioVolumeBoostProcessorSoftClippingAndNaNSafety() {
        let clampedLow = AudioVolumeBoostProcessor(gainPercent: 50)
        XCTAssertEqual(clampedLow.linearGain, 1.0, accuracy: 0.001)

        let clampedHigh = AudioVolumeBoostProcessor(gainPercent: 500)
        XCTAssertEqual(clampedHigh.linearGain, 3.0, accuracy: 0.001)

        let processor = AudioVolumeBoostProcessor(gainPercent: 300)
        var samples: [Float] = [0.0, 0.2, 0.9, -0.9, .nan, .infinity, -.infinity]
        samples.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            processor.processInPlace(samples: base, count: buffer.count)
        }

        XCTAssertEqual(samples[0], 0.0, accuracy: 0.0001)
        XCTAssertEqual(samples[1], 0.6, accuracy: 0.01)
        XCTAssertTrue(samples[2] > 0.85 && samples[2] <= 1.0)
        XCTAssertTrue(samples[3] < -0.85 && samples[3] >= -1.0)
        XCTAssertEqual(samples[4], 0.0)
        XCTAssertTrue(samples[5].isFinite && samples[5] > 0.0 && samples[5] <= 1.0)
        XCTAssertTrue(samples[6].isFinite && samples[6] < 0.0 && samples[6] >= -1.0)
    }

    // MARK: - Apple AI Subtitle Export SRT

    @MainActor
    func testAppleAISubtitleManagerExportSRT() {
        let suiteName = "plozz.tests.aisub.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = AppleAISubtitleManager(defaults: defaults)
        let first = AISubtitleCue(originalText: "Hello world", timestamp: 1.5)
        let second = AISubtitleCue(originalText: "Second line", translatedText: "第二行", timestamp: 65.25)
        manager.recordCue(first)
        manager.applyTranslatedText("你好世界", for: first.id)
        manager.recordCue(second)

        let srt = manager.exportSRT()
        XCTAssertTrue(srt.contains("1\n"))
        XCTAssertTrue(srt.contains("00:00:01,500 -->"))
        XCTAssertTrue(srt.contains("Hello world"))
        XCTAssertTrue(srt.contains("你好世界"))
        XCTAssertTrue(srt.contains("2\n"))
        XCTAssertTrue(srt.contains("00:01:05,250 -->"))
        XCTAssertTrue(srt.contains("Second line"))
        XCTAssertTrue(srt.contains("第二行"))
    }

    // MARK: - Enhanced Playback Preferences Codable

    func testEnhancedPlaybackPreferencesCodableRoundTrip() throws {
        var original = EnhancedPlaybackPreferences()
        original.autoContinueNextEpisode = false
        original.backgroundPlayback = false
        original.autoEnterPiP = false
        original.preloadNextEpisode = true
        original.shortVideoMode = true
        original.clearVideoCacheOnClose = true
        original.resourceSortOrder = .resolutionDescending
        original.defaultPlaybackSpeed = 1.5
        original.longPressBoostSpeed = 3.0
        original.enabledPlayerButtons = [.danmaku, .aiSubtitle, .videoNote]
        original.rewindSeconds = 15
        original.forwardSeconds = 30
        original.openingAnimationEnabled = false
        original.openingAnimationStyle = .cinemaFade
        original.followDeviceRotation = true
        original.restoreSystemBrightnessOnExit = true
        original.rememberLastPlaybackBrightness = true
        original.savedPlaybackBrightness = 0.42
        original.rememberVideoEnhancementChoice = true
        original.aiFrameInterpolationEnabled = true
        original.defaultAudioLanguage = "日语"
        original.defaultSubtitleLanguage = "繁体中文"
        original.volumeBoost = .boost200
        original.skipSegmentStyle = .automatic
        original.cloudIntroOutroRecognition = false

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(EnhancedPlaybackPreferences.self, from: data)
        XCTAssertEqual(decoded, original)
    }

    // MARK: - WatchHistoryEntry Edge Cases

    func testWatchHistoryEntryProgressAndRemainingEdgeCases() throws {
        let zeroDuration = WatchHistoryEntry(
            title: "Zero",
            fileName: "zero.mp4",
            sourceName: "本机",
            positionSeconds: 100,
            durationSeconds: 0
        )
        XCTAssertEqual(zeroDuration.progressRatio, 0.0)
        XCTAssertFalse(zeroDuration.isCompleted)
        XCTAssertEqual(zeroDuration.remainingLabel, "未播放")

        let negativePos = WatchHistoryEntry(
            title: "Neg",
            fileName: "neg.mp4",
            sourceName: "本机",
            positionSeconds: -30,
            durationSeconds: 600
        )
        XCTAssertEqual(negativePos.progressRatio, 0.0)
        XCTAssertFalse(negativePos.isCompleted)
        XCTAssertEqual(negativePos.remainingLabel, "还剩 10 分钟")

        let completedThreshold = WatchHistoryEntry(
            title: "Done",
            fileName: "done.mp4",
            sourceName: "百度网盘",
            positionSeconds: 950,
            durationSeconds: 1000
        )
        XCTAssertEqual(completedThreshold.progressRatio, 0.95, accuracy: 0.0001)
        XCTAssertTrue(completedThreshold.isCompleted)
        XCTAssertEqual(completedThreshold.remainingLabel, "已看完")

        let overflowPos = WatchHistoryEntry(
            title: "Over",
            fileName: "over.mp4",
            sourceName: "百度网盘",
            positionSeconds: 1500,
            durationSeconds: 1000
        )
        XCTAssertEqual(overflowPos.progressRatio, 1.0)
        XCTAssertTrue(overflowPos.isCompleted)
        XCTAssertEqual(overflowPos.remainingLabel, "已看完")

        let shortRemaining = WatchHistoryEntry(
            title: "Short",
            fileName: "short.mp4",
            sourceName: "本机",
            positionSeconds: 80,
            durationSeconds: 100
        )
        XCTAssertFalse(shortRemaining.isCompleted)
        XCTAssertEqual(shortRemaining.remainingLabel, "还剩 1 分钟")

        let nanPosition = WatchHistoryEntry(
            title: "NaN",
            fileName: "nan.mp4",
            sourceName: "本机",
            positionSeconds: .nan,
            durationSeconds: 600
        )
        XCTAssertEqual(nanPosition.progressRatio, 0.0)
        XCTAssertFalse(nanPosition.isCompleted)
        XCTAssertEqual(nanPosition.remainingLabel, "还剩 10 分钟")

        let infDuration = WatchHistoryEntry(
            title: "Inf",
            fileName: "inf.mp4",
            sourceName: "本机",
            positionSeconds: 100,
            durationSeconds: .infinity
        )
        XCTAssertEqual(infDuration.progressRatio, 0.0)
        XCTAssertFalse(infDuration.isCompleted)
        XCTAssertEqual(infDuration.remainingLabel, "未播放")

        let nanNote = VideoNoteEntry(mediaID: "m1", mediaTitle: "NaN", timestampSeconds: .nan, content: "test")
        XCTAssertEqual(nanNote.formattedTimestamp, "00:00")

        let withPlaybackMeta = WatchHistoryEntry(
            id: "baidu::/movie.mkv",
            title: "movie",
            fileName: "movie.mkv",
            sourceName: "百度网盘",
            sourceKind: "baiduPan",
            positionSeconds: 120,
            durationSeconds: 3600,
            mediaURLString: "https://d.pcs.baidu.com/file/123",
            httpHeaders: ["User-Agent": "pan.baidu.com"]
        )
        let encoded = try JSONEncoder().encode(withPlaybackMeta)
        let decoded = try JSONDecoder().decode(WatchHistoryEntry.self, from: encoded)
        XCTAssertEqual(decoded.mediaURLString, "https://d.pcs.baidu.com/file/123")
        XCTAssertEqual(decoded.httpHeaders?["User-Agent"], "pan.baidu.com")
    }

    // MARK: - Pan Resource Aggregator & Direct Save / Instant Play

    func testPanSouJSONParsingAndDeduplicationRanking() throws {
        let jsonStr = """
        {
          "code": 0,
          "message": "ok",
          "data": {
            "total": 3,
            "merged_by_type": {
              "quark": [
                {
                  "url": "https://pan.quark.cn/s/abc123456789?entry=sj",
                  "password": "",
                  "note": "流浪地球2 4K HDR REMUX 国语中字",
                  "datetime": "2026-12-10T10:00:00Z",
                  "source": "TG_Quark_4K"
                },
                {
                  "url": "https://pan.quark.cn/s/abc123456789",
                  "password": "qwer",
                  "note": "流浪地球2 4K 杜比视界",
                  "datetime": "2026-12-11T10:00:00Z",
                  "source": "Plugin_A"
                }
              ],
              "baidu": [
                {
                  "url": "https://pan.baidu.com/s/1xyz987654321",
                  "password": "8888",
                  "note": "流浪地球2 1080P 全集",
                  "datetime": "2026-12-09T08:00:00Z",
                  "source": "TG_Baidu"
                }
              ]
            }
          }
        }
        """
        let data = try XCTUnwrap(jsonStr.data(using: .utf8))
        let raw = PanResourceSearchService.parsePanSouJSON(
            data: data,
            sourceName: "自建PanSou",
            query: "流浪地球2"
        )
        XCTAssertEqual(raw.count, 3)

        let merged = PanResourceSearchService.mergeAndRank(
            raw,
            query: "流浪地球2",
            loggedInProviders: [.quarkPan],
            boostLoggedIn: true
        )
        XCTAssertEqual(merged.count, 2)
        let top = try XCTUnwrap(merged.first)
        XCTAssertEqual(top.cloudKind, .quark)
        XCTAssertEqual(top.extractionCode, "qwer")
        XCTAssertTrue(top.qualityTags.contains("4K"))
        XCTAssertTrue(top.qualityTags.contains("杜比视界"))
        XCTAssertTrue(top.qualityTags.contains("HDR"))
    }

    func testTelegramChannelHTMLParsingExtractsMultiCloudLinks() throws {
        let html = """
        <div class="tgme_widget_message_wrap">
          <div class="tgme_widget_message_text">
            三体 4K 60FPS 高码全集<br/>
            夸克：https://pan.quark.cn/s/santi4k999 提取码：ab12<br/>
            百度：https://pan.baidu.com/s/1santiBD888 密码: cd34
          </div>
          <time datetime="2026-12-12T06:00:00+00:00"></time>
        </div>
        """
        let items = PanResourceSearchService.parseTelegramWebHTML(
            html,
            sourceName: "TG · 影视频道",
            query: "三体"
        )
        XCTAssertEqual(items.count, 2)
        let quark = try XCTUnwrap(items.first(where: { $0.cloudKind == .quark }))
        let baidu = try XCTUnwrap(items.first(where: { $0.cloudKind == .baidu }))
        XCTAssertEqual(quark.extractionCode, "ab12")
        XCTAssertEqual(baidu.extractionCode, "cd34")
        XCTAssertNotNil(quark.publishedAt)
        XCTAssertTrue(quark.qualityTags.contains("4K"))
        XCTAssertTrue(quark.qualityTags.contains("60FPS"))
    }

    func testTelegramWidgetOpeningAttributesDoNotLeakIntoTitle() throws {
        let html = #"<div class="tgme_widget_message_wrap js-widget_message_wrap"><div class="tgme_widget_message_text js-message_text" dir="auto">好想做一次 第一季-第四季 4K 60FPS 全集<br/>百度：https://pan.baidu.com/s/1abc 提取码: yyds</div><time datetime="2026-12-12T06:00:00+00:00"></time></div>"#
        let item = try XCTUnwrap(PanResourceSearchService.parseTelegramWebHTML(html, sourceName: "TG", query: "好想做一次").first)
        XCTAssertTrue(item.title.hasPrefix("好想做一次"), item.title)
        XCTAssertFalse(item.title.contains("js-widget_message_wrap"), item.title)
        XCTAssertFalse(item.title.contains("\">"), item.title)
    }

    func testMediaTransportErrorsHaveLocalizedDescriptions() {
        XCTAssertEqual((MediaTransportError.protocolViolation(reason: "share_id 缺失") as NSError).localizedDescription, "share_id 缺失")
        XCTAssertEqual((MediaTransportError.transport(code: 7) as NSError).localizedDescription, "传输失败（错误码：7）")
    }

    func testDebugLoggerFiltersAndRedactsSecrets() async {
        let store = PlozzDebugLogStore()
        await store.clear()
        let url = URL(string: "http://192.168.1.9:8766/ingest")
        await store.setPushTargetURL(url)
        let savedPush = await store.currentPushTargetURL()
        XCTAssertEqual(savedPush, url)
        await store.setPushTargetURL(nil)

        await store.record(
            category: "搜盘",
            message: "BDUSS=secret; __puus=private Bearer abc.def access_token=xyz",
            meta: ["Cookie": "Cookie: STOKEN=hidden", "source": "TG"]
        )
        await store.record(category: "转存", message: "done")
        let filtered = await store.entries(since: 1, category: "转存")
        XCTAssertEqual(filtered.count, 1)
        let all = await store.entries()
        XCTAssertEqual(all.count, 2)
        XCTAssertFalse(all[0].message.contains("secret"))
        XCTAssertFalse(all[0].message.contains("private"))
        XCTAssertFalse(all[0].message.contains("abc.def"))
        XCTAssertFalse(all[0].message.contains("xyz"))
        XCTAssertFalse(all[0].message.contains("$1"))
        XCTAssertFalse(all[0].meta["Cookie", default: ""].contains("hidden"))
        XCTAssertFalse(all[0].meta["Cookie", default: ""].contains("$1"))
        let exported = await store.exportText()
        XCTAssertTrue(exported.contains("source=TG"))
    }

    func testCloudMediaLoopbackProxyRegistrationAndDescriptorIfRangeFlag() async throws {
        let remote = URL(string: "https://dl.quark.cn/video/sample.mp4?token=1")!
        let localURL = try await CloudMediaLoopbackProxy.shared.register(
            url: remote,
            headers: ["Cookie": "__puus=test", "Referer": "https://pan.quark.cn/"],
            preferredFileName: "sample.mp4"
        )
        XCTAssertEqual(localURL.host, "127.0.0.1")
        XCTAssertNotNil(localURL.port)
        XCTAssertGreaterThan(localURL.port ?? 0, 0)
        XCTAssertEqual(localURL.pathExtension, "mp4")

        let noIfRange = CloudDriveDownloadDescriptor(
            url: remote,
            byteSize: 1024,
            etag: "\"abc123\"",
            sendIfRangeHeader: false
        )
        XCTAssertFalse(noIfRange.sendIfRangeHeader)
    }

    func testCloudDriveAccountStoreDeduplicatesBaiduAccounts() async throws {
        let suiteName = "plozz.dedup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = CloudDriveAccountStore(defaults: defaults, tokenStorage: InMemoryCloudDriveTokenStorage())
        let legacy = CloudDriveAccount(id: "legacy-1", provider: .baiduPan, displayName: "百度网盘", userName: nil)
        try await store.save(account: legacy, tokens: CloudDriveTokens(accessToken: "stale_oauth_only"))

        let fresh = CloudDriveAccount(id: "new-2", provider: .baiduPan, displayName: "百度网盘", userName: "测试用户")
        let cookieTokens = BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=abc; STOKEN=def")
        try await store.saveDeduplicated(account: fresh, tokens: cookieTokens)

        let remaining = await store.accounts(for: .baiduPan)
        XCTAssertEqual(remaining.count, 1)
        XCTAssertEqual(remaining.first?.userName, "测试用户")

        try await store.saveDeduplicated(
            account: CloudDriveAccount(id: "new-3", provider: .baiduPan, displayName: "百度网盘", userName: "测试用户"),
            tokens: cookieTokens
        )
        let afterRelogin = await store.accounts(for: .baiduPan)
        XCTAssertEqual(afterRelogin.count, 1)
    }

    func testBaiduCookieAuthNeverThrowsRefreshTokenUnavailable() async throws {
        let client = CloudDriveOAuthClient()
        let tokens = BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=invalid")
        do {
            _ = try await client.refreshToken(provider: .baiduPan, currentTokens: tokens)
        } catch let error as MediaTransportError {
            XCTAssertFalse(error.localizedDescription.contains("refresh token unavailable"))
        }
    }

    func testBaiduPanShareParserAndPlayableEpisodeSorting() throws {
        let parsed = try XCTUnwrap(
            BaiduPanShareService.parseShareLink("分享链接 https://pan.baidu.com/s/1AbCdEfGhIjK 提取码: 9x2z")
        )
        XCTAssertEqual(parsed.surl, "AbCdEfGhIjK")
        XCTAssertEqual(parsed.passcode, "9x2z")

        let oauthOnly = CloudDriveTokens(accessToken: "oauth_token_123")
        XCTAssertFalse(BaiduPanShareService.hasWebTransferCookies(in: oauthOnly))
        let cookieTokens = CloudDriveTokens(
            accessToken: "oauth_token_123",
            extraHeaders: ["Cookie": "BDUSS=secret_bduss; STOKEN=secret_stoken"]
        )
        XCTAssertTrue(BaiduPanShareService.hasWebTransferCookies(in: cookieTokens))

        let ep10 = try RemoteFileEntry(relativePath: "Show/S01E10.mkv", kind: .file, size: 1024)
        let ep2 = try RemoteFileEntry(relativePath: "Show/S01E02.mkv", kind: .file, size: 1024)
        let audio = try RemoteFileEntry(relativePath: "Show/01_ost.flac", kind: .file, size: 512)
        let sorted = CloudShareTransferOrchestrator.sortPlayableEntries([audio, ep10, ep2])
        XCTAssertEqual(sorted.map(\.name), ["S01E02.mkv", "S01E10.mkv", "01_ost.flac"])
        XCTAssertTrue(CloudShareTransferOrchestrator.isPlayableMediaFile("movie.mkv"))
        XCTAssertFalse(CloudShareTransferOrchestrator.isPlayableMediaFile("poster.jpg"))
    }

    func testBaiduCookieAuthAndCloud123WebSessionTokenBuilders() {
        let baiduCookie = BaiduPanClient.buildCookieTokens(cookieHeader: "BDUSS=abc123; STOKEN=def456")
        XCTAssertTrue(BaiduPanClient.isWebCookieAuth(baiduCookie))
        XCTAssertTrue(BaiduPanShareService.hasWebTransferCookies(in: baiduCookie))
        XCTAssertEqual(baiduCookie.extraHeaders["Cookie"], "BDUSS=abc123; STOKEN=def456")

        let baiduOAuth = CloudDriveTokens(accessToken: "oauth_access_token_xyz")
        XCTAssertFalse(BaiduPanClient.isWebCookieAuth(baiduOAuth))

        let pan123Web = Cloud123Client.buildWebSessionTokens(bearerToken: "jwt_header.payload.sig", cookieHeader: "sid=1")
        XCTAssertTrue(Cloud123Client.isWebSessionAuth(pan123Web))
        XCTAssertEqual(pan123Web.accessToken, "jwt_header.payload.sig")
        XCTAssertEqual(pan123Web.extraHeaders["Platform"], "web")

        let pan123OpenAPI = CloudDriveTokens(accessToken: "openapi_token")
        XCTAssertFalse(Cloud123Client.isWebSessionAuth(pan123OpenAPI))
    }

    func testFlarumQuark4KAndSquarkNestedJSONParsingAndV1Migration() async throws {
        let flarumJSON = """
        {
          "data": [
            {
              "type": "discussions",
              "id": "42",
              "attributes": {
                "title": "三体 4K 杜比视界 全集",
                "createdAt": "2026-12-10T08:00:00+00:00"
              },
              "relationships": {
                "firstPost": { "data": { "type": "posts", "id": "1001" } }
              }
            }
          ],
          "included": [
            {
              "type": "posts",
              "id": "1001",
              "attributes": {
                "contentHtml": "<p>夸克网盘：<a href=\\"https://pan.quark.cn/s/451eea52759b\\">https://pan.quark.cn/s/451eea52759b</a> 提取码：ab88</p>"
              }
            }
          ]
        }
        """
        let flarumData = try XCTUnwrap(flarumJSON.data(using: .utf8))
        let flarumItems = PanResourceSearchService.parsePanSouJSON(
            data: flarumData,
            sourceName: "直连 · 夸克 4K 社区",
            query: "三体"
        )
        XCTAssertEqual(flarumItems.count, 1)
        XCTAssertEqual(flarumItems.first?.cloudKind, .quark)
        XCTAssertEqual(flarumItems.first?.extractionCode, "ab88")

        let squarkJSON = """
        {
          "code": 200,
          "data": [
            {
              "title": "哪吒之魔童闹海 4K",
              "links": [
                { "type": "quark", "url": "https://pan.quark.cn/s/nezha4k999", "password": "6666" }
              ]
            }
          ]
        }
        """
        let squarkData = try XCTUnwrap(squarkJSON.data(using: .utf8))
        let squarkItems = PanResourceSearchService.parsePanSouJSON(
            data: squarkData,
            sourceName: "直连 · 热门夸克接口",
            query: "哪吒"
        )
        XCTAssertEqual(squarkItems.count, 1)
        XCTAssertEqual(squarkItems.first?.extractionCode, "6666")
        XCTAssertTrue(squarkItems.first?.title.contains("哪吒") == true)

        // Verify v1 -> v2 migration drops dead default channels while keeping user custom sources.
        let suite = "plozz.tests.panmigrate.\(UUID().uuidString)"
        let ud = UserDefaults(suiteName: suite)!
        defer { ud.removePersistentDomain(forName: suite) }
        let legacy = PanSearchPreferences(sources: [
            PanSearchSourceConfig(id: "user-custom-pansou", name: "自建", kind: .panSouAPI, endpoint: "https://my.pansou.local"),
            PanSearchSourceConfig(id: "tg-quark-4k", name: "old dead", kind: .telegramChannel, endpoint: "Aliyundrive_Share_Channel")
        ])
        ud.set(try JSONEncoder().encode(legacy), forKey: "com.thatcube.plozz.panSearchPreferences.v1")
        let store = PanSearchConfigStore(suiteName: suite)
        let migrated = await store.load()
        XCTAssertTrue(migrated.sources.contains(where: { $0.id == "user-custom-pansou" }))
        XCTAssertTrue(migrated.sources.contains(where: { $0.id == "web-quark4k-flarum" }))
        XCTAssertFalse(migrated.sources.contains(where: { $0.id == "tg-quark-4k" }))
    }

    // MARK: - Progressive Pan Search

    private func panCacheResponse() throws -> PanAggregatedSearchResponse {
        let url = try XCTUnwrap(URL(string: "https://pan.quark.cn/s/cachefixture"))
        let item = PanSearchResultItem(id: "cachefixture", title: "庆余年", shareURL: url,
                                       cloudKind: .quark, sourceName: "fixture")
        return PanAggregatedSearchResponse(query: "庆余年", items: [item], sourceStatuses: [], elapsedMs: 5)
    }

    func testPanCacheMemoryDiskStaleExpiryAndClear() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let response = try panCacheResponse()
        let cache = PanSearchResultCache(directory: directory)
        await cache.store(key: "query/../../庆余年", response: response)
        let memory = await cache.lookup(key: "query/../../庆余年")
        XCTAssertTrue(memory?.isFresh == true)
        XCTAssertEqual(memory?.response.items, response.items)
        let disk = PanSearchResultCache(directory: directory)
        let diskHit = await disk.lookup(key: "query/../../庆余年")
        XCTAssertEqual(diskHit?.response.items, response.items)
        XCTAssertTrue(diskHit?.isFresh == true)
        let stale = PanSearchResultCache(directory: directory, freshTTL: -1)
        let staleHit = await stale.lookup(key: "query/../../庆余年")
        XCTAssertFalse(try XCTUnwrap(staleHit).isFresh)
        let expiredMemory = PanSearchResultCache(directory: directory, freshTTL: -1, staleTTL: -1)
        let diskOnly = await expiredMemory.lookup(key: "query/../../庆余年")
        XCTAssertNotNil(diskOnly)
        let expiredDisk = PanSearchResultCache(directory: directory, diskTTL: -1)
        let expired = await expiredDisk.lookup(key: "query/../../庆余年")
        XCTAssertNil(expired)
        await cache.store(key: "second", response: response)
        await cache.clearAll()
        let clearedMemory = await cache.lookup(key: "second")
        let clearedDisk = await PanSearchResultCache(directory: directory).lookup(key: "second")
        XCTAssertNil(clearedMemory)
        XCTAssertNil(clearedDisk)
    }

    func testPanCacheLRUAndDiskLimits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let memory = PanSearchResultCache(directory: nil)
        let disk = PanSearchResultCache(directory: directory)
        let response = try panCacheResponse()
        for index in 0..<130 {
            await memory.store(key: "q\(index)", response: response)
            await disk.store(key: "q\(index)", response: response)
        }
        let evicted = await memory.lookup(key: "q0")
        let retained = await memory.lookup(key: "q129")
        XCTAssertNil(evicted)
        XCTAssertNotNil(retained)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 128)
    }

    func testPanHealthEWMAFailureCooldownAndRecovery() async {
        let tracker = PanSourceHealthTracker()
        func status(_ latency: Int, error: String? = nil) -> PanSearchSourceStatus {
            PanSearchSourceStatus(id: "fixture", sourceName: "fixture", kind: .customJSONTemplate,
                                  resultCount: error == nil ? 3 : 0, elapsedMs: latency, errorMessage: error)
        }
        await tracker.record(status(100))
        await tracker.record(status(200))
        let healthy = await tracker.snapshot(for: "fixture")
        XCTAssertEqual(healthy.ewmaLatencyMs, 130, accuracy: 0.001)
        XCTAssertEqual(healthy.successCount, 2)
        XCTAssertEqual(healthy.totalHits, 6)
        await tracker.record(status(6000, error: "timeout"))
        let firstFailure = await tracker.isCoolingDown(sourceID: "fixture")
        XCTAssertFalse(firstFailure)
        await tracker.record(status(6000, error: "timeout"))
        let broken = await tracker.snapshot(for: "fixture")
        XCTAssertEqual(broken.consecutiveFailures, 2)
        XCTAssertEqual(broken.failureCount, 2)
        XCTAssertNotNil(broken.cooldownUntil)
        XCTAssertEqual(broken.cooldownUntil?.timeIntervalSinceNow ?? 0, 180, accuracy: 2)
        await tracker.record(status(50))
        let recovered = await tracker.isCoolingDown(sourceID: "fixture")
        XCTAssertFalse(recovered)
        await tracker.resetAll()
        let reset = await tracker.snapshot(for: "fixture")
        XCTAssertEqual(reset.successCount, 0)
    }

    func testPanV2MigrationPreservesCustomSourcesAndPreferences() async throws {
        let suite = "plozz.tests.panv3.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let custom = PanSearchSourceConfig(id: "self-hosted", name: "自建", kind: .panSouAPI,
                                          endpoint: "https://fixture.invalid", authToken: "fixture-token")
        var disabled = try XCTUnwrap(PanSearchPreferences.defaultSources.first)
        disabled.isEnabled = false
        let legacy = PanSearchPreferences(sources: [custom, disabled], boostLoggedInProviders: false,
                                          recentKeywords: ["三体"])
        defaults.set(try JSONEncoder().encode(legacy), forKey: "com.thatcube.plozz.panSearchPreferences.v2")
        let migrated = await PanSearchConfigStore(suiteName: suite).load()
        XCTAssertEqual(PanSearchPreferences.defaultSources.count, 109)
        XCTAssertEqual(migrated.sources.count, 110)
        XCTAssertEqual(Set(migrated.sources.map(\.id)).count, 110)
        XCTAssertTrue(migrated.sources.contains(custom))
        XCTAssertFalse(migrated.boostLoggedInProviders)
        XCTAssertEqual(migrated.recentKeywords, ["三体"])
        XCTAssertFalse(try XCTUnwrap(migrated.sources.first { $0.id == disabled.id }).isEnabled)
        for endpoint in ["TG654TG", "bdwpzhpd", "wp123zy", "Lsp115", "yp123pan", "yunpanxunlei", "Baidu_netdisk", "FLMdongtianfudi"] {
            XCTAssertTrue(migrated.sources.contains { $0.endpoint == endpoint })
        }
        for id in ["web-quark4k-flarum", "web-squark-api"] {
            XCTAssertTrue(migrated.sources.contains { $0.id == id })
        }
        XCTAssertNotNil(defaults.data(forKey: "com.thatcube.plozz.panSearchPreferences.v3"))
        let reloaded = await PanSearchConfigStore(suiteName: suite).load()
        XCTAssertEqual(reloaded, migrated)
    }

    func testPanV3DoesNotReenableUserDisabledSources() async throws {
        let suite = "plozz.tests.panv3saved.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var preferences = PanSearchPreferences()
        preferences.sources[0].isEnabled = false
        let store = PanSearchConfigStore(suiteName: suite)
        await store.save(preferences)
        let reloaded = await PanSearchConfigStore(suiteName: suite).load()
        XCTAssertEqual(reloaded, preferences)
        XCTAssertFalse(reloaded.sources[0].isEnabled)
    }

    func testPanStreamNormalizationRecallCacheAndSourceIsolation() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PanSearchFixtureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cache = PanSearchResultCache(directory: nil)
        let tracker = PanSourceHealthTracker()
        let service = PanResourceSearchService(session: session, cache: cache, healthTracker: tracker)
        let sources = [
            PanSearchSourceConfig(id: "fast", name: "fast", kind: .customJSONTemplate,
                                  endpoint: "https://fixture.invalid/fast?kw={query}"),
            PanSearchSourceConfig(id: "slow", name: "slow", kind: .customJSONTemplate,
                                  endpoint: "https://fixture.invalid/slow?kw={query}")
        ]
        XCTAssertEqual(PanResourceSearchService.normalizeQuery(" 庆余年　第二季　２０２４ "), "庆余年 第二季 2024")
        XCTAssertEqual(PanResourceSearchService.coreTitleQuery("庆余年第二季2024"), "庆余年")
        var updates: [PanProgressiveSearchUpdate] = []
        for await update in service.searchStream(query: "庆余年　第二季　２０２４", sources: sources) {
            updates.append(update)
        }
        let final = try XCTUnwrap(updates.last)
        XCTAssertTrue(final.isFinished)
        XCTAssertFalse(final.fromCache)
        XCTAssertEqual(final.items.count, 1)
        XCTAssertEqual(final.completedCount, 4)
        XCTAssertTrue(updates.contains { !$0.isFinished && $0.completedCount > 0 })
        XCTAssertTrue(final.sourceStatuses.contains { $0.id.hasSuffix("-recall") })
        var cached: [PanProgressiveSearchUpdate] = []
        for await update in service.searchStream(query: "庆余年 第二季 2024", sources: sources) { cached.append(update) }
        XCTAssertEqual(cached.count, 1)
        XCTAssertTrue(cached.first?.fromCache == true)
        XCTAssertTrue(cached.first?.isFinished == true)
        for await update in service.searchStream(query: "庆余年 第二季 2024", sources: [], cloudFilter: [.baidu]) {
            XCTAssertTrue(update.items.isEmpty)
            XCTAssertFalse(update.fromCache)
        }
        let response = await service.search(query: "庆余年", sources: sources)
        XCTAssertEqual(response.items.count, 1)
        let success = await service.testSource(sources[0])
        XCTAssertTrue(success.succeeded)
    }

    func testPanStreamDeliversHitsBeforeSlowSourceAndCancels() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PanSearchFixtureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = PanResourceSearchService(session: session, cache: PanSearchResultCache(directory: nil),
                                                healthTracker: PanSourceHealthTracker())
        let sources = [
            PanSearchSourceConfig(id: "fast", name: "fast", kind: .customJSONTemplate,
                                  endpoint: "https://fixture.invalid/fast?kw={query}"),
            PanSearchSourceConfig(id: "slow", name: "slow", kind: .customJSONTemplate,
                                  endpoint: "https://fixture.invalid/slow?kw={query}")
        ]
        var sawPartialHits = false
        for await update in service.searchStream(query: "庆余年", sources: sources) {
            if update.completedCount == 1 && !update.items.isEmpty && !update.isFinished {
                sawPartialHits = true
            }
        }
        XCTAssertTrue(sawPartialHits)
        let consumer = Task {
            var finished = false
            for await update in service.searchStream(query: "取消检索", sources: sources, forceRefresh: true) {
                finished = finished || update.isFinished
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return finished
        }
        let finished = await consumer.value
        XCTAssertFalse(finished)
    }

    func testPanStreamPerSourceDeadline() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PanSearchFixtureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let service = PanResourceSearchService(session: session, perSourceTimeoutSeconds: 0.01,
                                                cache: PanSearchResultCache(directory: nil),
                                                healthTracker: PanSourceHealthTracker())
        let source = PanSearchSourceConfig(id: "slow", name: "slow", kind: .customJSONTemplate,
                                          endpoint: "https://fixture.invalid/slow?kw={query}")
        let status = await service.testSource(source)
        XCTAssertFalse(status.succeeded)
        XCTAssertEqual(status.errorMessage, "请求超时")
    }

    func testPanStreamStaleRevalidationAndForceRefresh() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PanSearchFixtureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let cache = PanSearchResultCache(directory: nil, freshTTL: -1)
        let service = PanResourceSearchService(session: session, cache: cache, healthTracker: PanSourceHealthTracker())
        let sources = [PanSearchSourceConfig(id: "fast", name: "fast", kind: .customJSONTemplate,
                                            endpoint: "https://fixture.invalid/fast?kw={query}")]
        for await _ in service.searchStream(query: "庆余年", sources: sources) {}
        var updates: [PanProgressiveSearchUpdate] = []
        for await update in service.searchStream(query: "庆余年", sources: sources) { updates.append(update) }
        XCTAssertTrue(updates.first?.fromCache == true)
        XCTAssertFalse(try XCTUnwrap(updates.first).isFinished)
        XCTAssertTrue(updates.last?.isFinished == true)
        XCTAssertFalse(try XCTUnwrap(updates.last).fromCache)
        for await update in service.searchStream(query: "庆余年", sources: sources, forceRefresh: true) {
            XCTAssertFalse(update.fromCache)
        }
    }

    func testPanStreamCircuitBreakerAndExplicitTestRecovery() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PanSearchFixtureURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let tracker = PanSourceHealthTracker()
        let service = PanResourceSearchService(session: session, cache: PanSearchResultCache(directory: nil), healthTracker: tracker)
        let failure = PanSearchSourceStatus(id: "broken", sourceName: "broken", kind: .customJSONTemplate,
                                            resultCount: 0, elapsedMs: 6000, errorMessage: "timeout")
        await tracker.record(failure)
        await tracker.record(failure)
        let sources = [
            PanSearchSourceConfig(id: "healthy", name: "healthy", kind: .customJSONTemplate,
                                  endpoint: "https://fixture.invalid/fast?kw={query}"),
            PanSearchSourceConfig(id: "broken", name: "broken", kind: .customJSONTemplate,
                                  endpoint: "https://fixture.invalid/fast?kw={query}")
        ]
        var final: PanProgressiveSearchUpdate?
        for await update in service.searchStream(query: "庆余年", sources: sources) { final = update }
        XCTAssertEqual(final?.totalCount, 1)
        let tested = await service.testAllSources(sources)
        XCTAssertEqual(tested.count, 2)
        let cooled = await tracker.isCoolingDown(sourceID: "broken")
        XCTAssertFalse(cooled)
    }
}

/// Request-derived fixtures avoid global mutable handlers under Swift 6 concurrency.
private final class PanSearchFixtureURLProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "fixture.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let task = Task { [self] in
            do {
                try await Task.sleep(for: request.url?.path == "/slow" ? .milliseconds(80) : .milliseconds(5))
                try Task.checkCancellation()
                guard let url = request.url,
                      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                     headerFields: ["Content-Type": "application/json"]) else { return }
                let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first { $0.name == "kw" }?.value
                let data: Data
                if query == "庆余年" {
                    data = Data(#"{"data":[{"title":"庆余年","url":"https://pan.quark.cn/s/fixture"}]}"#.utf8)
                } else {
                    data = Data(#"{"data":[]}"#.utf8)
                }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {}
        }
        lock.withLock { pending = task }
    }

    override func stopLoading() {
        lock.withLock { pending?.cancel() }
    }
}
