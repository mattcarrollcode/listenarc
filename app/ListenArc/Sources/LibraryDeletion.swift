import Foundation
import SwiftData

extension EpisodeRepository {
    /// Deletes a show and everything derived from it. The synchronous main-actor
    /// transaction commits before canceling work and erasing files; callbacks
    /// cannot resume between the commit and cancellation. Failed deletion rolls
    /// back without leaving a pending delete for an unrelated autosave.
    func unsubscribe(_ podcast: Podcast, player: PlayerService?) throws {
        let episodes = Array(podcast.episodes)
        let ids = Set(episodes.map(\.episodeID))
        let audio = episodes.compactMap(\.localURL)
        Diagnostics.emit("library.delete_show", fields: [
            "episodes": "\(episodes.count)", "downloaded": "\(audio.count)"])
        if let current = player?.current, ids.contains(current.episodeID) {
            player?.stop()
        }
        try saveRequired("Save library before unsubscribe")
        let transferIDs = ids.union(episodes.map(\.guid))
        context.delete(podcast)
        do {
            try saveRequired("Unsubscribe podcast")
        } catch {
            context.rollback()
            throw error
        }
        pipeline?.forget(ids)
        BackgroundDownloader.shared.cancelTransfers(for: transferIDs)
        for id in ids { DiagnosticRecorder.shared.eraseTraining(episode: id) }
        for url in audio { try? FileManager.default.removeItem(at: url) }
    }
}
