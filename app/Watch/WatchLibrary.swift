import Foundation
import Observation

/// The episodes on this watch: audio files in Documents/Episodes and their
/// details, ads included, in a JSON index beside them.
@MainActor
@Observable
final class WatchLibrary {
    static let shared = WatchLibrary()

    private(set) var episodes: [WatchEpisode] = []
    @ObservationIgnored private let directory = URL.documentsDirectory
        .appending(path: "Episodes", directoryHint: .isDirectory)
    private var indexURL: URL { directory.appending(path: "Library.json") }

    init() {
        load()
    }

    func fileURL(for episode: WatchEpisode) -> URL {
        directory.appending(path: episode.fileName)
    }

    func episode(_ id: String) -> WatchEpisode? {
        episodes.first { $0.id == id }
    }

    /// Adopts a delivered file. A copy the watch already has keeps its own
    /// progress, since this watch is where it was listened to.
    func add(_ episode: WatchEpisode, from staged: URL) {
        guard episode.isValid else { return }
        let manager = FileManager.default
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = fileURL(for: episode)
        let existing = self.episode(episode.id)
        if WatchPlayer.shared.current?.id == episode.id { WatchPlayer.shared.stop() }
        do {
            if manager.fileExists(atPath: destination.path) {
                _ = try manager.replaceItemAt(destination, withItemAt: staged)
            } else {
                try manager.moveItem(at: staged, to: destination)
            }
        } catch {
            try? manager.removeItem(at: staged)
            return
        }
        if let existing, existing.fileName != episode.fileName {
            try? manager.removeItem(at: fileURL(for: existing))
        }
        var incoming = episode
        if let existing = self.episode(episode.id) {
            incoming.position = existing.position
            incoming.played = existing.played
        }
        episodes.removeAll { $0.id == episode.id }
        episodes.append(incoming)
        episodes.sort { $0.published > $1.published }
        save()
        publish()
    }

    func remove(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        if let current = WatchPlayer.shared.current, ids.contains(current.id) {
            WatchPlayer.shared.stop()
        }
        for episode in episodes where ids.contains(episode.id) {
            try? FileManager.default.removeItem(at: fileURL(for: episode))
        }
        episodes.removeAll { ids.contains($0.id) }
        save()
        publish()
    }

    /// Deleted here by hand, as opposed to removed by the iPhone.
    func delete(_ ids: Set<String>) {
        remove(ids)
        WatchSession.shared.reportDeleted(Array(ids))
    }

    /// Ads corrected on iPhone after the episode was sent.
    func updateAds(_ corrections: [String: [Double]]) {
        for (id, values) in corrections {
            guard let index = episodes.firstIndex(where: { $0.id == id }) else { continue }
            episodes[index].ads = WatchEpisode.ads(flattened: values)
            WatchPlayer.shared.updateAds(episodes[index].ads, for: id)
        }
        save()
    }

    func updateArtwork(_ artwork: [String: Data]) {
        for (id, data) in artwork where data.count <= 64_000 {
            guard let index = episodes.firstIndex(where: { $0.id == id }) else { continue }
            episodes[index].artworkData = data
            WatchPlayer.shared.updateArtwork(data, for: id)
        }
        save()
    }

    func updatePlayback(_ id: String, position: Double, played: Bool) {
        guard let index = episodes.firstIndex(where: { $0.id == id }) else { return }
        episodes[index].position = position
        episodes[index].played = played
        save()
    }

    var storageBytes: Int64 {
        episodes.reduce(0) { total, episode in
            let size = (try? fileURL(for: episode).resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            return total + Int64(size ?? 0)
        }
    }

    /// Tells the iPhone what is here, so it shows "On Apple Watch" and keeps
    /// Up Next in step.
    func publish() {
        WatchSession.shared.publish(ids: episodes.map(\.id),
                                    managed: episodes.filter(\.managed).map(\.id))
    }

    private func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([WatchEpisode].self, from: data) else {
            return
        }
        episodes = decoded.filter { $0.isValid && FileManager.default.fileExists(atPath: fileURL(for: $0).path) }
    }

    private func save() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(episodes) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }
}
