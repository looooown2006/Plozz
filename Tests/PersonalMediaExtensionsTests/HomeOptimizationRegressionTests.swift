import XCTest
import Foundation
@testable import FeaturePersonalMedia

final class HomeOptimizationRegressionTests: XCTestCase {

    private actor CounterState {
        var current = 0
        var peak = 0
        var calls = 0

        func enter() {
            calls += 1
            current += 1
            if current > peak { peak = current }
        }

        func leave() {
            current -= 1
        }
    }

    func testBoundedWorkQueueRespectsConcurrencyCapAndFollowUps() async {
        let state = CounterState()
        let initial: [BoundedWorkQueue.WorkItem<String>] = (0..<6).map { idx in
            .catching(priority: 0, order: idx) {
                await state.enter()
                do {
                    try await Task.sleep(for: .milliseconds(30))
                    if idx == 2 {
                        throw URLError(.timedOut)
                    }
                    let followUps: [BoundedWorkQueue.WorkItem<String>] = idx == 0 ? [
                        .catching(priority: 1, order: 0) {
                            await state.enter()
                            try await Task.sleep(for: .milliseconds(15))
                            await state.leave()
                            return (["sub-0"], [])
                        }
                    ] : []
                    await state.leave()
                    return (["item-\(idx)"], followUps)
                } catch {
                    await state.leave()
                    throw error
                }
            }
        }

        let results = await BoundedWorkQueue.run(maxConcurrency: 4, initial: initial)
        let peak = await state.peak
        let calls = await state.calls

        XCTAssertLessThanOrEqual(peak, 4)
        XCTAssertEqual(calls, 7)
        XCTAssertTrue(results.contains("item-0"))
        XCTAssertTrue(results.contains("item-5"))
        XCTAssertTrue(results.contains("sub-0"))
        XCTAssertFalse(results.contains("item-2"))
    }

    func testSnapshotStoreRejectsUnsafeURLsAndSignatureMismatch() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plozz-snapshot-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = HomeShowcaseSnapshotStore(directoryURL: tempDir, maxItems: 2)
        let sigA = HomeShowcaseSnapshotStore.sourceSignature(cloudIDs: ["c1"], localIDs: ["l1"], fnOSIDs: [])
        let sigB = HomeShowcaseSnapshotStore.sourceSignature(cloudIDs: ["c2"], localIDs: ["l1"], fnOSIDs: [])

        let safeURL = "https://image.tmdb.org/t/p/w500/abc.jpg"
        let signedURL = "https://cdn.example.com/poster.jpg?token=secret123&expires=99999"
        XCTAssertTrue(HomeShowcaseSnapshotRecord.isSafePersistableArtworkURL(safeURL))
        XCTAssertFalse(HomeShowcaseSnapshotRecord.isSafePersistableArtworkURL(signedURL))
        XCTAssertFalse(HomeShowcaseSnapshotRecord.isSafePersistableArtworkURL("http://image.tmdb.org/t/p/w500/abc.jpg"))

        let rec1 = HomeShowcaseSnapshotRecord(
            id: "c1::/a.mkv",
            title: "Movie A",
            fileName: "Movie.A.2024.mkv",
            relativePath: "a.mkv",
            sourceLabel: "Quark",
            badgeText: "4K",
            metaLine: "电影 · Quark",
            overview: nil,
            categoryRawValue: "电影",
            byteSize: 1024,
            posterURLString: safeURL,
            backdropURLString: signedURL,
            releaseDate: "2024-01-01",
            richOverview: "Overview",
            originKind: "cloud",
            originAccountID: "c1",
            originFileID: "fid-1",
            originStablePath: "a.mkv"
        )
        let rec2 = HomeShowcaseSnapshotRecord(
            id: "l1::b.mp4",
            title: "Movie B",
            fileName: "b.mp4",
            relativePath: "b.mp4",
            sourceLabel: "Local",
            badgeText: "MP4",
            metaLine: "电影 · Local",
            overview: nil,
            categoryRawValue: "电影",
            byteSize: 2048,
            posterURLString: nil,
            backdropURLString: nil,
            releaseDate: nil,
            richOverview: nil,
            originKind: "local",
            originAccountID: "l1",
            originFileID: nil,
            originStablePath: "b.mp4"
        )
        let rec3 = rec2

        await store.save(records: [rec1, rec2, rec3], sourceSignature: sigA)
        let mismatch = await store.load(expectedSignature: sigB)
        XCTAssertNil(mismatch)

        let loaded = await store.load(expectedSignature: sigA)
        XCTAssertEqual(loaded?.count, 2)
        XCTAssertEqual(loaded?.first?.posterURLString, safeURL)
        XCTAssertNil(loaded?.first?.backdropURLString)
    }

    func testMetadataDiskCacheLRUAndVersionIsolation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plozz-meta-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = MediaPosterMetadataDiskCache(directoryURL: tempDir, maxEntries: 2)
        let hitA = CachedMetadataRecord(
            schemaVersion: MediaPosterMetadataDiskCache.schemaVersion,
            posterURLString: "https://image.tmdb.org/t/p/w500/a.jpg",
            backdropURLString: nil,
            overview: "A",
            releaseDate: "2024-01-01",
            isSeries: false,
            status: .hit,
            expiresAt: now.timeIntervalSince1970 + 3600
        )
        let hitB = CachedMetadataRecord(
            schemaVersion: hitA.schemaVersion,
            posterURLString: "https://image.tmdb.org/t/p/w500/b.jpg",
            backdropURLString: nil,
            overview: "B",
            releaseDate: "2024-01-02",
            isSeries: false,
            status: .hit,
            expiresAt: now.timeIntervalSince1970 + 3600
        )
        let hitC = CachedMetadataRecord(
            schemaVersion: hitA.schemaVersion,
            posterURLString: "https://image.tmdb.org/t/p/w500/c.jpg",
            backdropURLString: nil,
            overview: "C",
            releaseDate: "2024-01-03",
            isSeries: false,
            status: .hit,
            expiresAt: now.timeIntervalSince1970 + 3600
        )

        await cache.store(hitA, for: "a", now: now)
        await cache.store(hitB, for: "b", now: now)
        // Touch "a" so "b" becomes LRU tail.
        let touchedA = await cache.entry(for: "a", now: now)
        XCTAssertNotNil(touchedA)
        await cache.store(hitC, for: "c", now: now)
        await cache.flushNow()

        let reloaded = MediaPosterMetadataDiskCache(directoryURL: tempDir, maxEntries: 2)
        let reloadedA = await reloaded.entry(for: "a", now: now)
        let reloadedB = await reloaded.entry(for: "b", now: now)
        let reloadedC = await reloaded.entry(for: "c", now: now)
        XCTAssertNotNil(reloadedA)
        XCTAssertNil(reloadedB)
        XCTAssertNotNil(reloadedC)

        // Schema mismatch file must be safely discarded without crashing.
        let badDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plozz-meta-badver-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: badDir) }
        try FileManager.default.createDirectory(at: badDir, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion":999,"entries":{},"lruKeys":[]}"#.utf8)
            .write(to: badDir.appendingPathComponent("v1_cache.json"))
        let badCache = MediaPosterMetadataDiskCache(directoryURL: badDir, maxEntries: 2)
        let missing = await badCache.entry(for: "a", now: now)
        XCTAssertNil(missing)
    }

    func testMetadataResolverCoalescesConcurrentRequestsAndExpiresTransientFailure() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plozz-resolver-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let diskCache = MediaPosterMetadataDiskCache(directoryURL: tempDir)
        let counter = CounterState()
        let parsed = ParsedMediaFilename(
            title: "Interstellar",
            year: 2014,
            season: nil,
            episode: nil,
            resolution: "4K",
            hdrTag: nil,
            codec: nil
        )
        let resolver = MediaPosterMetadataResolver(
            diskCache: diskCache,
            hitTTL: 60,
            negativeTTL: 60,
            transientTTL: 0.15,
            loader: { _, _, _ in
                await counter.enter()
                try? await Task.sleep(for: .milliseconds(40))
                let count = await counter.calls
                if count == 1 {
                    return nil
                }
                return HomeMediaMetadata(
                    posterURL: URL(string: "https://image.tmdb.org/t/p/w500/interstellar.jpg"),
                    backdropURL: nil,
                    overview: "Sci-fi",
                    releaseDate: "2014-11-05",
                    isSeries: false
                )
            },
            transientErrorLoader: { _, _, _ in
                let count = await counter.calls
                return count == 1
            }
        )

        let outcomes = await withTaskGroup(of: HomeMediaMetadata?.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await resolver.resolveRichMetadata(for: parsed)
                }
            }
            var list: [HomeMediaMetadata?] = []
            for await item in group { list.append(item) }
            return list
        }
        let firstCalls = await counter.calls
        XCTAssertEqual(firstCalls, 1)
        XCTAssertTrue(outcomes.allSatisfy { $0 == nil })

        // Wait for transient failure TTL (0.15s) to expire and verify retry succeeds.
        try await Task.sleep(for: .milliseconds(250))
        let retried = await resolver.resolveRichMetadata(for: parsed)
        let secondCalls = await counter.calls
        XCTAssertEqual(secondCalls, 2)
        XCTAssertEqual(retried?.releaseDate, "2014-11-05")
    }

    func testBangumiHintAndITunesStorefrontsSkipCN() {
        XCTAssertTrue(BangumiMetadataProvider.containsCJKOrAnimeHint("流浪地球2"))
        XCTAssertTrue(BangumiMetadataProvider.containsCJKOrAnimeHint("Frieren Anime"))
        XCTAssertFalse(BangumiMetadataProvider.containsCJKOrAnimeHint("Interstellar"))
        XCTAssertEqual(MediaPosterMetadataResolver.iTunesStorefronts(for: "Interstellar", isSeries: false), ["us"])
        XCTAssertEqual(MediaPosterMetadataResolver.iTunesStorefronts(for: "流浪地球2", isSeries: false), ["hk", "us"])
        XCTAssertFalse(MediaPosterMetadataResolver.iTunesStorefronts(for: "西游记", isSeries: true).contains("cn"))
    }

    @MainActor
    func testRecordsStoreBackfillThumbnailIfEmptyPreservesProgressAndCover() {
        let suiteName = "plozz.tests.backfill.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("plozz-records-backfill-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = PersonalMediaRecordsStore(defaults: defaults, storageDirectory: tempDir)
        let playedAt = Date(timeIntervalSince1970: 1_800_000_000)
        store.upsertHistory(WatchHistoryEntry(
            id: "c1::/movie.mkv",
            title: "Movie",
            fileName: "movie.mkv",
            sourceName: "Quark",
            positionSeconds: 123.0,
            durationSeconds: 3600.0,
            thumbnailURLString: nil,
            lastPlayedAt: playedAt
        ))

        store.backfillThumbnailIfEmpty(id: "c1::/movie.mkv", thumbnailURLString: "https://image.tmdb.org/t/p/w500/m.jpg")
        let afterFill = store.historyEntry(for: "c1::/movie.mkv")
        XCTAssertEqual(afterFill?.thumbnailURLString, "https://image.tmdb.org/t/p/w500/m.jpg")
        XCTAssertEqual(afterFill?.positionSeconds, 123.0)
        XCTAssertEqual(afterFill?.lastPlayedAt, playedAt)

        // Must NOT overwrite existing cover.
        store.backfillThumbnailIfEmpty(id: "c1::/movie.mkv", thumbnailURLString: "https://image.tmdb.org/t/p/w500/other.jpg")
        XCTAssertEqual(store.historyEntry(for: "c1::/movie.mkv")?.thumbnailURLString, "https://image.tmdb.org/t/p/w500/m.jpg")
    }
}
