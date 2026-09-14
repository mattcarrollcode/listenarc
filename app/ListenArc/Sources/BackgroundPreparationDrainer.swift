import Foundation
import SwiftData

struct BackgroundRefreshPass {
    static let budget: TimeInterval = 20
    static let cursorKey = "backgroundRefreshCursor"

    static func hasTimeRemaining(startedAt: Date, now: Date = .now,
                                 budget: TimeInterval = budget) -> Bool {
        now.timeIntervalSince(startedAt) < budget
    }

    static func ordered(_ podcasts: [Podcast],
                        defaults: UserDefaults = .standard) -> [Podcast] {
        let staleFirst = podcasts.sorted {
            ($0.lastRefreshedAt ?? .distantPast) < ($1.lastRefreshedAt ?? .distantPast)
        }
        guard staleFirst.count > 1,
              let cursor = defaults.string(forKey: cursorKey),
              let index = staleFirst.firstIndex(where: { $0.feedURL == cursor }) else {
            return staleFirst
        }
        let next = staleFirst.index(after: index)
        return Array(staleFirst[next...]) + Array(staleFirst[..<next])
    }

    static func markAttempt(_ podcast: Podcast,
                            defaults: UserDefaults = .standard) {
        defaults.set(podcast.feedURL, forKey: cursorKey)
    }
}
struct BackgroundPreparationDrainResult: Equatable {
    let attempted: Int
    let advanced: Int
    let expired: Bool
    let remaining: Int
    var failed: Int = 0
}

/// Shared queue-draining loop for processing tasks and Simulator logic
/// tests. It re-fetches after every episode so work requested during a live
/// pass joins that same grant, while the attempted set prevents a retryable
/// failure from spinning forever inside one grant.
@MainActor
enum BackgroundPreparationDrainer {
    /// `isRetired` names episodes deleted while the drain was running; they
    /// are not read after `process` returns.
    static func run(
        fetchPending: () -> [Episode],
        isExpired: () -> Bool,
        isRetired: (String) -> Bool = { _ in false },
        willProcess: (Episode, Int, Int) -> Void = { _, _, _ in },
        process: (Episode) async -> Void
    ) async -> BackgroundPreparationDrainResult {
        var attemptedGUIDs: Set<String> = []
        var attempted = 0
        var advanced = 0
        var failed = 0
        var seenGUIDs = Set(fetchPending().map(\.episodeID))

        while !isExpired() {
            let pending = fetchPending()
            seenGUIDs.formUnion(pending.map(\.episodeID))
            guard let episode = pending.first(where: {
                !attemptedGUIDs.contains($0.episodeID)
            }) else { break }

            let id = episode.episodeID
            willProcess(episode, attempted, max(1, seenGUIDs.count))
            attemptedGUIDs.insert(id)
            let before = episode.processing
            await process(episode)
            attempted += 1
            guard !isRetired(id) else { continue }
            if episode.processing != before { advanced += 1 }
            if episode.processing != .ready || episode.analysisDegradation != nil { failed += 1 }
        }

        return BackgroundPreparationDrainResult(
            attempted: attempted,
            advanced: advanced,
            expired: isExpired(),
            remaining: fetchPending().count, failed: failed)
    }
}
