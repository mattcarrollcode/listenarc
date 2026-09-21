import Foundation
import SwiftData

/// Owns throttled position writes and the durable completion transition.
/// PlayerService decides *when* playback events occur; this type decides when
/// they become storage mutations.
@MainActor
final class PlaybackPositionPersistence {
    private var modelContext: ModelContext?
    private var lastWrite = Date.distantPast
    private var retryReopening = false
    var didCheckpoint: ((Episode) -> Void)?

    func attach(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    func resetInterval() { lastWrite = .distantPast; retryReopening = false }

    func checkpoint(
        episode: Episode,
        position: Double,
        measuredDuration: Double?,
        force: Bool = false,
        reopening: Bool = false,
        now: Date = .now
    ) {
        guard position.isFinite, position >= 0, PlaybackPositionPolicy.shouldWrite(
            lastWrite: lastWrite, now: now, force: force) else { return }
        let bestKnownDuration = measuredDuration ?? episode.duration
        let reopen = reopening || retryReopening
        let saved = write(episode, operation: "Checkpoint playback position", now: now) {
            episode.playPosition = position
            if reopen { episode.isPlayed = false; episode.playedAt = nil }
            if !episode.isPlayed, PlaybackQueuePolicy.shouldComplete(position: position, duration: bestKnownDuration) {
                episode.isPlayed = true
                episode.playedAt = now
            }
        }
        retryReopening = !saved && reopen
        Diagnostics.emit("playback.checkpoint", outcome: saved ? "succeeded" : "failed", episode: episode.episodeID,
                         fields: ["position_seconds": "\(position)", "duration": "\(bestKnownDuration)"])
    }

    @discardableResult
    func finish(episode: Episode, measuredDuration: Double?, now: Date = .now) -> Bool {
        let diagnosticSpan = DiagnosticSpan.begin("PlaybackPersistence.finish")
        defer { diagnosticSpan?.end() }
        let duration = measuredDuration ?? episode.duration
        guard duration.isFinite, duration >= 0 else { return false }
        return write(episode, operation: "Finish episode playback", now: now) {
            episode.isPlayed = true
            if episode.playedAt == nil { episode.playedAt = now }
            episode.playPosition = duration
            episode.addedToQueueAt = nil
        }
    }

    private func write(_ episode: Episode, operation: String, now: Date, mutate: () -> Void) -> Bool {
        do {
            if let modelContext { try Persistence.transaction(modelContext, operation: operation, playbackOnly: episode, mutate) }
            else { mutate() }
            lastWrite = now
            didCheckpoint?(episode)
            return true
        } catch {
            lastWrite = .distantPast
            return false
        }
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
        let episodes = ((try? modelContext.fetch(descriptor)) ?? []).sorted(by: Episode.queuePrecedes)
        return PlaybackQueuePolicy.eligible(episodes, excluding: episodeID)
    }
}
