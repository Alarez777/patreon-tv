//
//  PlaybackProgressStore.swift
//  PatreonTV
//
//  Persists "how far did I get" for each post the user has watched.
//  Backed by UserDefaults for MVP — a Core Data / SwiftData store can come
//  later if the list grows large.
//
//  Finished/watched records are permanent user state: they are never evicted
//  by age or count, only by an explicit unwatched/clear action. Unfinished
//  resume positions expire after 90 days and are capped separately.
//

import Foundation
import Observation

struct PlaybackProgress: Codable, Hashable {
    let postID: String
    let positionSeconds: Double
    let durationSeconds: Double
    let lastUpdated: Date

    /// True if the user watched past ~95% — we consider these done and hide
    /// them from Continue Watching.
    var isFinished: Bool {
        guard durationSeconds > 0 else { return false }
        return positionSeconds / durationSeconds >= 0.95
    }

    /// Fraction of the runtime that counts as "started". Below it the post still
    /// reads as not started, so a brief tap or a couple of seconds of playback
    /// don't make a card look watched.
    static let startedFraction: Double = 0.05

    /// True once playback has meaningfully begun (past `startedFraction`).
    var isStarted: Bool {
        guard durationSeconds > 0 else { return false }
        return positionSeconds / durationSeconds >= Self.startedFraction
    }
}

@MainActor
@Observable
final class PlaybackProgressStore {

    static let shared = PlaybackProgressStore()

    private let key = "playback_progress_v1"
    private let maxUnfinishedEntries = 200
    private let retention: TimeInterval = 60 * 60 * 24 * 90  // 90 days
    private let defaults: UserDefaults

    private var records: [String: PlaybackProgress] = [:]

    /// Injectable for tests — pass `UserDefaults(suiteName:)` so test runs
    /// never touch the real store on a dev device.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    func progress(for postID: String) -> PlaybackProgress? {
        records[postID]
    }

    func record(_ progress: PlaybackProgress) {
        records[progress.postID] = progress
        prune()
        save()
    }

    /// Posts currently in "continue watching" — not finished, sorted most-recent first.
    func continueWatching(matching postIDs: some Collection<String>) -> [PlaybackProgress] {
        records.values
            .filter { !$0.isFinished }
            .filter { postIDs.contains($0.postID) }
            .sorted { $0.lastUpdated > $1.lastUpdated }
    }

    /// Every meaningfully-started, unfinished post, most-recent first —
    /// independent of the current feed. The caller resolves each postID to a
    /// Post (fetching if it isn't already loaded), so older off-feed videos
    /// still surface in Continue Watching.
    func inProgress(limit: Int = 15) -> [PlaybackProgress] {
        records.values
            .filter { !$0.isFinished && $0.positionSeconds > 5 }
            .sorted { $0.lastUpdated > $1.lastUpdated }
            .prefix(limit)
            .map { $0 }
    }

    /// The most recently watched post among the given ids (finished or not) —
    /// used to put initial focus on the last episode played.
    func mostRecent(in postIDs: some Collection<String>) -> PlaybackProgress? {
        let set = Set(postIDs)
        return records.values
            .filter { set.contains($0.postID) }
            .max { $0.lastUpdated < $1.lastUpdated }
    }

    func clear(postID: String) {
        records.removeValue(forKey: postID)
        save()
    }

    /// Marks a post as watched without knowing its runtime: store a record at
    /// 100% so it reads as finished (hides the resume bar / unwatched corner,
    /// and drops it from Continue Watching).
    func markWatched(postID: String) {
        markWatched(postIDs: [postID])
    }

    /// Clears any progress so the post reads as "not started" again.
    func markUnwatched(postID: String) {
        markUnwatched(postIDs: [postID])
    }

    /// Marks several posts as watched in a single persistence write.
    ///
    /// The order of `postIDs` is meaningful: later IDs get a newer
    /// `lastUpdated`, so the last one is what `mostRecent(in:)` reports. Callers
    /// marking a whole collection should pass oldest→newest, leaving the newest
    /// episode as the one watched last.
    func markWatched(postIDs: [String]) {
        guard !postIDs.isEmpty else { return }

        let now = Date()
        let lastIndex = postIDs.count - 1

        for (index, postID) in postIDs.enumerated() {
            records[postID] = PlaybackProgress(
                postID: postID,
                positionSeconds: 1,
                durationSeconds: 1,
                lastUpdated: now.addingTimeInterval(Double(index - lastIndex) * 0.001)
            )
        }

        prune()
        save()
    }

    /// Clears progress for several posts in a single persistence write.
    func markUnwatched(postIDs: [String]) {
        var changed = false
        for postID in postIDs {
            if records.removeValue(forKey: postID) != nil {
                changed = true
            }
        }
        if changed { save() }
    }

    func clearAll() {
        records.removeAll()
        save()
    }

    // MARK: - Persistence

    private func load() {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode([String: PlaybackProgress].self, from: data)
        else { return }
        records = decoded
        prune()
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: key)
    }

    private func prune() {
        let cutoff = Date().addingTimeInterval(-retention)

        // Finished records are explicit watch state (played to the end or
        // marked watched). Never evict them automatically: dropping one makes
        // the episode silently read as unwatched again.
        records = records.filter { $0.value.isFinished || $0.value.lastUpdated > cutoff }

        let unfinished = records.values.filter { !$0.isFinished }
        if unfinished.count > maxUnfinishedEntries {
            let sorted = unfinished.sorted { $0.lastUpdated > $1.lastUpdated }
            let keep = Set(sorted.prefix(maxUnfinishedEntries).map(\.postID))
            records = records.filter { $0.value.isFinished || keep.contains($0.key) }
        }
    }
}
