//
//  PlaybackProgressStoreTests.swift
//  PatreonTVTests
//
//  Uses an injected UserDefaults suite so test runs are hermetic and never
//  touch real watch progress on a dev device.
//

import XCTest
@testable import PatreonTV

@MainActor
final class PlaybackProgressStoreTests: XCTestCase {

    private var defaults: UserDefaults!
    private var store: PlaybackProgressStore!
    private let suiteName = "com.patreontv.tests.playback"

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        store = PlaybackProgressStore(defaults: defaults)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func test_record_and_retrieve() {
        let p = PlaybackProgress(
            postID: "abc",
            positionSeconds: 42,
            durationSeconds: 100,
            lastUpdated: Date()
        )
        store.record(p)

        let out = store.progress(for: "abc")
        XCTAssertEqual(out?.positionSeconds, 42)
        XCTAssertEqual(out?.durationSeconds, 100)
    }

    func test_persists_across_instances() {
        store.record(.init(postID: "persisted", positionSeconds: 30, durationSeconds: 90, lastUpdated: Date()))

        let secondStore = PlaybackProgressStore(defaults: defaults)
        XCTAssertEqual(secondStore.progress(for: "persisted")?.positionSeconds, 30)
    }

    func test_isFinished_thresholds() {
        let notDone = PlaybackProgress(postID: "a", positionSeconds: 94, durationSeconds: 100, lastUpdated: Date())
        XCTAssertFalse(notDone.isFinished)

        let done = PlaybackProgress(postID: "b", positionSeconds: 96, durationSeconds: 100, lastUpdated: Date())
        XCTAssertTrue(done.isFinished)

        let zeroDuration = PlaybackProgress(postID: "c", positionSeconds: 50, durationSeconds: 0, lastUpdated: Date())
        XCTAssertFalse(zeroDuration.isFinished)
    }

    func test_isStarted_thresholds() {
        let notStarted = PlaybackProgress(postID: "a", positionSeconds: 4, durationSeconds: 100, lastUpdated: Date())
        XCTAssertFalse(notStarted.isStarted)

        let started = PlaybackProgress(postID: "b", positionSeconds: 5, durationSeconds: 100, lastUpdated: Date())
        XCTAssertTrue(started.isStarted)

        let zeroDuration = PlaybackProgress(postID: "c", positionSeconds: 50, durationSeconds: 0, lastUpdated: Date())
        XCTAssertFalse(zeroDuration.isStarted)
    }

    func test_continueWatching_excludes_finished_and_unknown() {
        let now = Date()
        store.record(.init(postID: "watching-1", positionSeconds: 10, durationSeconds: 100, lastUpdated: now))
        store.record(.init(postID: "watching-2", positionSeconds: 40, durationSeconds: 100, lastUpdated: now))
        store.record(.init(postID: "finished", positionSeconds: 99, durationSeconds: 100, lastUpdated: now))

        // Ask only about IDs we know exist
        let list = store.continueWatching(matching: ["watching-1", "watching-2", "finished"])
        XCTAssertEqual(list.map(\.postID).sorted(), ["watching-1", "watching-2"])
    }

    func test_continueWatching_filters_by_matching_ids() {
        store.record(.init(postID: "known", positionSeconds: 10, durationSeconds: 100, lastUpdated: Date()))
        store.record(.init(postID: "stale", positionSeconds: 10, durationSeconds: 100, lastUpdated: Date()))

        let list = store.continueWatching(matching: ["known"])
        XCTAssertEqual(list.map(\.postID), ["known"])
    }

    func test_inProgress_excludes_finished_and_sorts_recent_first() {
        let older = Date().addingTimeInterval(-120)
        let newer = Date().addingTimeInterval(-60)
        store.record(.init(postID: "older", positionSeconds: 10, durationSeconds: 100, lastUpdated: older))
        store.record(.init(postID: "newer", positionSeconds: 20, durationSeconds: 100, lastUpdated: newer))
        store.record(.init(postID: "finished", positionSeconds: 99, durationSeconds: 100, lastUpdated: newer))
        store.record(.init(postID: "barely-started", positionSeconds: 3, durationSeconds: 100, lastUpdated: newer))

        XCTAssertEqual(store.inProgress().map(\.postID), ["newer", "older"])
    }

    func test_clear_removes_single_entry() {
        store.record(.init(postID: "x", positionSeconds: 10, durationSeconds: 100, lastUpdated: Date()))
        XCTAssertNotNil(store.progress(for: "x"))
        store.clear(postID: "x")
        XCTAssertNil(store.progress(for: "x"))
    }

    func test_markWatched_then_markUnwatched() {
        store.markWatched(postID: "m")
        XCTAssertEqual(store.progress(for: "m")?.isFinished, true)

        store.markUnwatched(postID: "m")
        XCTAssertNil(store.progress(for: "m"))
    }

    func test_bulk_markWatched_marks_all_and_last_is_most_recent() {
        store.markWatched(postIDs: ["ep1", "ep2", "ep3"])

        for id in ["ep1", "ep2", "ep3"] {
            XCTAssertEqual(store.progress(for: id)?.isFinished, true)
        }
        XCTAssertEqual(store.mostRecent(in: ["ep1", "ep2", "ep3"])?.postID, "ep3")
    }

    func test_bulk_markUnwatched_clears_all() {
        store.markWatched(postIDs: ["ep1", "ep2", "ep3"])

        store.markUnwatched(postIDs: ["ep1", "ep2", "ep3"])

        for id in ["ep1", "ep2", "ep3"] {
            XCTAssertNil(store.progress(for: id))
        }
    }

    func test_bulk_markWatched_persists_across_instances() {
        store.markWatched(postIDs: ["ep1", "ep2"])

        let secondStore = PlaybackProgressStore(defaults: defaults)
        XCTAssertEqual(secondStore.progress(for: "ep1")?.isFinished, true)
        XCTAssertEqual(secondStore.progress(for: "ep2")?.isFinished, true)
    }

    func test_bulk_markWatched_keeps_all_episodes_beyond_cap() {
        let ids = (0..<250).map { "ep\($0)" }
        store.markWatched(postIDs: ids)

        for id in ids {
            XCTAssertEqual(store.progress(for: id)?.isFinished, true, "\(id) was evicted")
        }
        XCTAssertEqual(store.mostRecent(in: ids)?.postID, "ep249")
    }

    func test_prune_never_evicts_finished_records() {
        let oldFinished = PlaybackProgress(
            postID: "watched-old",
            positionSeconds: 100,
            durationSeconds: 100,
            lastUpdated: Date().addingTimeInterval(-100 * 24 * 60 * 60)
        )
        store.record(oldFinished)

        let base = Date()
        for index in 0..<205 {
            store.record(PlaybackProgress(
                postID: "u\(index)",
                positionSeconds: 10,
                durationSeconds: 100,
                lastUpdated: base.addingTimeInterval(Double(index))
            ))
        }

        XCTAssertEqual(store.progress(for: "watched-old")?.isFinished, true)
        // The cap still applies to unfinished resume positions.
        XCTAssertNil(store.progress(for: "u0"))
        XCTAssertNotNil(store.progress(for: "u5"))
    }

    func test_prune_keeps_watched_episodes_when_new_progress_fills_store() {
        let episodes = (0..<70).map { "ep\($0)" }
        store.markWatched(postIDs: episodes)

        let base = Date().addingTimeInterval(1)
        for index in 0..<130 {
            store.record(PlaybackProgress(
                postID: "other\(index)",
                positionSeconds: 10,
                durationSeconds: 100,
                lastUpdated: base.addingTimeInterval(Double(index))
            ))
        }
        // Watching a new post used to evict the earliest-marked episodes.
        store.record(PlaybackProgress(
            postID: "new-watch",
            positionSeconds: 10,
            durationSeconds: 100,
            lastUpdated: base.addingTimeInterval(200)
        ))
        for id in episodes {
            XCTAssertEqual(store.progress(for: id)?.isFinished, true, "\(id) was evicted")
        }

        // Re-marking the first episodes must not push out the next ones.
        store.markWatched(postIDs: ["ep0", "ep1", "ep2"])
        for id in episodes {
            XCTAssertEqual(store.progress(for: id)?.isFinished, true, "\(id) was evicted")
        }
    }
}
