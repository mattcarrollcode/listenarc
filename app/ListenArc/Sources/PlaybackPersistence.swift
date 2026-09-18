import Foundation
import SwiftData

/// Owns throttled position writes and the durable completion transition.
/// PlayerService decides *when* playback events occur; this type decides when
/// they become storage mutations.
@MainActor
final class PlaybackPositionPersistence {
    private var modelContext: ModelContext?
    private var lastWrite = Date.distantPast
    var didCheckpoint: ((Episode) -> Void)?

    func attach(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    func resetInterval() { lastWrite = .distantPast }

    func checkpoint(
        episode: Episode,
        position: Double,
        measuredDuration: Double?,
        force: Bool = false,
        now: Date = .now
    ) {
        guard PlaybackPositionPolicy.shouldWrite(
            lastWrite: lastWrite, now: now, force: force) else { return }

        episode.playPosition = position
        let bestKnownDuration = measuredDuration ?? episode.duration
        if !episode.isPlayed,
           PlaybackQueuePolicy.shouldComplete(
            position: position, duration: bestKnownDuration) {
            episode.isPlayed = true
            episode.playedAt = now
        }
        lastWrite = now
        if let modelContext {
            let saved = Persistence.save(modelContext, operation: "Checkpoint playback position")
            if saved { didCheckpoint?(episode) } else { lastWrite = .distantPast }
            Diagnostics.emit("playback.checkpoint", outcome: saved ? "succeeded" : "failed", episode: episode.episodeID,
                             fields: ["position_seconds": "\(position)", "duration": "\(bestKnownDuration)"])
        } else { didCheckpoint?(episode) }
    }

    func finish(episode: Episode, measuredDuration: Double?, now: Date = .now) {
        let diagnosticSpan = DiagnosticSpan.begin("PlaybackPersistence.finish")
        defer { diagnosticSpan?.end() }
        episode.isPlayed = true
        if episode.playedAt == nil { episode.playedAt = now }
        episode.playPosition = measuredDuration ?? episode.duration
        episode.addedToQueueAt = nil
        lastWrite = now
        if let modelContext {
            if Persistence.save(modelContext, operation: "Finish episode playback") { didCheckpoint?(episode) }
        } else { didCheckpoint?(episode) }
    }
}

/// SwiftData boundary for queue ordering. Filtering remains in the pure queue
/// policy so it can be exercised without a database.
@MainActor
final class PlaybackQueueStore {
    private var modelContext: ModelContext?

    var isAttached: Bool { modelContext != nil }

    func attach(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    func nextEpisodes(excluding episodeID: String?) -> [Episode] {
        guard let modelContext else { return [] }
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.addedToQueueAt != nil },
            sortBy: [SortDescriptor(\Episode.addedToQueueAt)])
        let episodes = (try? modelContext.fetch(descriptor)) ?? []
        return PlaybackQueuePolicy.eligible(episodes, excluding: episodeID)
    }
}
