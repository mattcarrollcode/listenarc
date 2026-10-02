import Foundation
import Observation

/// The episodes on this watch: audio files in Documents/Episodes and their
/// details, ads included, in a JSON index beside them.
@MainActor
@Observable
final class WatchLibrary {
    static let shared = WatchLibrary()

    private(set) var episodes: [WatchEpisode] = []
    private(set) var storageError: String?
    @ObservationIgnored private let directory: URL
    private var indexURL: URL { directory.appending(path: "Library.json") }
    private struct Index: Codable {
        var episodes: [WatchEpisode]
        var deletions: [String: WatchRemoval]
    }
    private(set) var deletions: [String: WatchRemoval] = [:]

    init(directory: URL = URL.documentsDirectory.appending(path: "Episodes", directoryHint: .isDirectory)) {
        self.directory = directory
        load()
        cleanupOrphans()
    }

    func clearStorageError() { storageError = nil }
    func reportStorageFailure(_ message: String) { storageError = message }

    func applyRemoval(_ removal: WatchRemoval) -> Bool {
        if let current = episode(removal.episodeID) {
            guard removal.matches(current) else { return true }
            return remove([current.id], recordDeletion: true)
        }
        // Cancellation can arrive before the associated file transfer.
        var proposed = deletions; proposed[removal.episodeID] = removal
        return commit(episodes, deletions: proposed)
    }

    func fileURL(for episode: WatchEpisode) -> URL {
        directory.appending(path: episode.fileName)
    }

    func episode(_ id: String) -> WatchEpisode? {
        episodes.first { $0.id == id }
    }

    /// Adopts a delivered file. A copy the watch already has keeps its own
    /// progress, since this watch is where it was listened to.
    @discardableResult
    func add(_ episode: WatchEpisode, from staged: URL) -> Bool {
        let manager = FileManager.default
        guard episode.isValid else { return false }
        if let removed = deletions[episode.id], removed.selection == episode.selection {
            // A retry from the same selection cannot undo a Watch deletion.
            try? manager.removeItem(at: staged)
            return true
        }
        let existing = self.episode(episode.id)
        if let existing, let oldVersion = existing.metadataVersion,
           episode.metadataVersion == nil || episode.metadataVersion?.isNewer(than: oldVersion) == false {
            try? manager.removeItem(at: staged)
            return true
        }
        if WatchPlayer.shared.current?.id == episode.id { WatchPlayer.shared.stop() }
        var incoming = episode
        // Never replace an index-referenced recording before its new metadata
        // is durable. A crash or full disk can leave only an unreferenced file,
        // never old skip times paired with replacement audio.
        incoming.fileName = WatchEpisode.fileName(for: episode.id + UUID().uuidString,
            extension: URL(fileURLWithPath: episode.fileName).pathExtension)
        let destination = fileURL(for: incoming)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            do { try manager.linkItem(at: staged, to: destination) }
            catch { try manager.copyItem(at: staged, to: destination) }
        } catch {
            storageError = "The episode could not be saved. Check available storage and try sending it again."
            return false
        }
        if let existing = self.episode(episode.id), existing.assetIdentity == incoming.assetIdentity {
            incoming.position = existing.position
            incoming.played = existing.played
            if existing.selection == incoming.selection, let incomingVersion = incoming.metadataVersion {
                // File and small-message queues can arrive in either order.
                if let version = existing.adsVersion, version.author == incomingVersion.author,
                   version.isNewer(than: incomingVersion) {
                    incoming.ads = existing.ads; incoming.adsVersion = version
                }
                if let version = existing.artworkVersion, version.author == incomingVersion.author,
                   version.isNewer(than: incomingVersion) {
                    incoming.artworkData = existing.artworkData; incoming.artworkVersion = version
                }
            }
        }
        if incoming.adsVersion == nil { incoming.adsVersion = incoming.metadataVersion }
        if incoming.artworkVersion == nil { incoming.artworkVersion = incoming.metadataVersion }
        if let update = incoming.playback {
            PlaybackHandoffStore.shared.accept(update, asset: incoming.assetIdentity, activelyPlaying: false)
        }
        if let update = PlaybackHandoffStore.shared.values[incoming.id], update.matches(asset: incoming.assetIdentity) {
            incoming.position = update.position
            incoming.played = update.played
        }
        let updated = (episodes.filter { $0.id != episode.id } + [incoming]).sorted { $0.published > $1.published }
        var remainingDeletions = deletions; remainingDeletions.removeValue(forKey: episode.id)
        guard commit(updated, deletions: remainingDeletions) else {
            try? manager.removeItem(at: destination)
            return false
        }
        try? manager.removeItem(at: staged)
        if let existing { try? manager.removeItem(at: fileURL(for: existing)) }
        publish()
        return true
    }

    @discardableResult
    func remove(_ ids: Set<String>, recordDeletion: Bool = false) -> Bool {
        guard !ids.isEmpty else { return true }
        if let current = WatchPlayer.shared.current, ids.contains(current.id) {
            WatchPlayer.shared.stop()
        }
        let removed = episodes.filter { ids.contains($0.id) }
        var proposedDeletions = deletions
        if recordDeletion {
            for episode in removed {
                proposedDeletions[episode.id] = WatchRemoval(episodeID: episode.id, assetIdentity: episode.assetIdentity, selection: episode.selection)
            }
        }
        guard commit(episodes.filter { !ids.contains($0.id) }, deletions: proposedDeletions) else { return false }
        for episode in removed {
            try? FileManager.default.removeItem(at: fileURL(for: episode))
        }
        publish()
        return true
    }

    /// Deleted here by hand, as opposed to removed by the iPhone.
    func delete(_ ids: Set<String>) {
        guard remove(ids, recordDeletion: true) else { return }
        WatchSession.shared.reportDeleted(Array(ids))
    }

    /// Ads corrected on iPhone after the episode was sent.
    @discardableResult func updateAds(_ corrections: [WatchAdCorrection], version: WatchFieldVersion? = nil) -> Bool {
        var proposed = episodes
        var changed = Set<String>()
        for correction in corrections {
            guard let index = proposed.firstIndex(where: { $0.id == correction.episodeID }),
                  let updated = correction.applying(to: proposed[index]) else { continue }
            if let version, !version.isNewer(than: proposed[index].adsVersion ?? proposed[index].metadataVersion) { continue }
            proposed[index] = updated; changed.insert(updated.id)
            proposed[index].adsVersion = version
        }
        guard !changed.isEmpty else { return true }
        guard commit(proposed) else { return false }
        for episode in episodes where changed.contains(episode.id) {
            WatchPlayer.shared.updateAds(episode.ads, for: episode.id)
        }
        return true
    }

    @discardableResult func updateArtwork(_ artwork: [String: Data], version: WatchFieldVersion? = nil) -> Bool {
        var proposed = episodes
        var changed = Set<String>()
        for (id, data) in artwork where data.count <= 64_000 {
            guard let index = proposed.firstIndex(where: { $0.id == id }) else { continue }
            if let version, !version.isNewer(than: proposed[index].artworkVersion ?? proposed[index].metadataVersion) { continue }
            proposed[index].artworkData = data
            proposed[index].artworkVersion = version
            changed.insert(id)
        }
        guard !changed.isEmpty else { return true }
        guard commit(proposed) else { return false }
        for episode in episodes where changed.contains(episode.id) {
            if let data = episode.artworkData { WatchPlayer.shared.updateArtwork(data, for: episode.id) }
        }
        return true
    }

    func updatePlayback(_ id: String, position: Double, played: Bool) {
        guard position.isFinite, position >= 0,
              let index = episodes.firstIndex(where: { $0.id == id }) else { return }
        var proposed = episodes
        proposed[index].position = position
        proposed[index].played = played
        _ = commit(proposed)
    }

    @discardableResult func applyPlayback(_ updates: [PlaybackHandoff]) -> Bool {
        var succeeded = true
        for update in updates {
            let existing = episode(update.episodeID)
            let active = WatchPlayer.shared.current?.id == update.episodeID && WatchPlayer.shared.isPlaying
            guard update.isValid, update.matches(asset: existing?.assetIdentity),
                  update.isNewer(than: PlaybackHandoffStore.shared.values[update.episodeID]) else { continue }
            if active { succeeded = false; continue }
            if let index = episodes.firstIndex(where: { $0.id == update.episodeID }) {
                var proposed = episodes
                proposed[index].position = update.position; proposed[index].played = update.played
                guard commit(proposed) else { succeeded = false; continue }
            }
            PlaybackHandoffStore.shared.accept(update, asset: existing?.assetIdentity, activelyPlaying: false)
            WatchPlayer.shared.applyRemotePlayback(update)
        }
        return succeeded
    }

    var storageBytes: Int64 {
        episodes.reduce(0) { total, episode in
            let size = (try? fileURL(for: episode).resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            return total + Int64(size ?? 0)
        }
    }

    /// Tells the iPhone what is here, so it shows "On Apple Watch" and keeps
    /// the Queue in step.
    func publish() {
        WatchSession.shared.publish(ids: episodes.map(\.id),
                                    managed: episodes.filter(\.managed).map(\.id))
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: indexURL.path) else { return }
        guard let data = try? Data(contentsOf: indexURL) else {
            storageError = "The Watch library index could not be read. Its audio has been kept."
            return
        }
        let index = try? JSONDecoder().decode(Index.self, from: data)
        guard let decoded = index?.episodes ?? (try? JSONDecoder().decode([WatchEpisode].self, from: data)) else {
            storageError = "The Watch library index could not be read. Its audio has been kept."
            return
        }
        deletions = index?.deletions ?? [:]
        episodes = decoded.filter { $0.isValid && FileManager.default.fileExists(atPath: fileURL(for: $0).path) }
        // Recover a received handoff even if the process stopped before the
        // separate library index finished writing.
        for index in episodes.indices {
            if let update = PlaybackHandoffStore.shared.values[episodes[index].id],
               update.matches(asset: episodes[index].assetIdentity) {
                episodes[index].position = update.position
                episodes[index].played = update.played
            }
        }
    }

    private func commit(_ proposed: [WatchEpisode], deletions proposedDeletions: [String: WatchRemoval]? = nil) -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let pending = proposedDeletions ?? deletions
            let data = try JSONEncoder().encode(Index(episodes: proposed, deletions: pending))
            try data.write(to: indexURL, options: .atomic)
            episodes = proposed
            deletions = pending
            storageError = nil
            return true
        } catch {
            storageError = "Your library changes could not be saved. Check available storage and try again."
            return false
        }
    }

    /// Only old, unreferenced generated audio names are eligible. A corrupt
    /// index disables cleanup so recovery bytes can never be mistaken for junk.
    func cleanupOrphans(now: Date = .now, limit: Int = 32) {
        guard storageError == nil, limit > 0 else { return }
        let referenced = Set(episodes.map(\.fileName))
        let candidates = (try? FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey])) ?? []
        var removed = 0
        for file in candidates where !referenced.contains(file.lastPathComponent) {
            guard removed < limit else { return }
            let stem = file.deletingPathExtension().lastPathComponent
            guard stem.count == 64, stem.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let date = values.contentModificationDate, now.timeIntervalSince(date) > 86_400 else { continue }
            if (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
        }
    }
}
