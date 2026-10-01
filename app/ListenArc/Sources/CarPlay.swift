import CarPlay
import SwiftData
import UIKit

/// Configured at process launch, not by a phone view: CarPlay may be the only scene.
@MainActor
final class CarPlayLibrary {
    static let shared = CarPlayLibrary()
    private(set) var context: ModelContext?
    private(set) var player: PlayerService?

    func configure(context: ModelContext, player: PlayerService) {
        self.context = context
        self.player = player
        player.attach(modelContext: context)
    }

    enum Collection { case upNext, downloads }

    func episodes(in collection: Collection) -> [Episode] {
        guard let context else { return [] }
        let predicate: Predicate<Episode>
        switch collection {
        case .upNext: predicate = #Predicate { $0.addedToQueueAt != nil && !$0.isPlayed }
        case .downloads: predicate = #Predicate { $0.localFileName != nil && !$0.isPlayed }
        }
        let descriptor = FetchDescriptor<Episode>(predicate: predicate,
            sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
        let episodes = ((try? context.fetch(descriptor)) ?? []).filter { !$0.isCompleted }
        switch collection {
        case .upNext: return episodes.sorted(by: Episode.queuePrecedes)
        case .downloads: return episodes.filter { $0.verifiedLocalURL != nil }
        }
    }

    func episodes(for podcast: Podcast) -> [Episode] {
        guard let context else { return [] }
        let id = podcast.persistentModelID
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.podcast?.persistentModelID == id },
            sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
        descriptor.fetchLimit = CPListTemplate.maximumItemCount
        return (try? context.fetch(descriptor)) ?? []
    }

    /// Playlists set to appear in CarPlay, other than the Queue (its own tab).
    func playlists() -> [Playlist] {
        PlaylistStore.shared.playlists.filter { $0.kind != .queue && $0.inCarPlay }
    }

    var showsQueue: Bool { PlaylistStore.shared.playlist(Playlist.queueID)?.inCarPlay ?? true }

    func episodes(in playlist: Playlist) -> [Episode] {
        guard let context else { return [] }
        return PlaylistContents.episodes(playlist, in: context)
    }

    func shows() -> [Podcast] {
        guard let context else { return [] }
        return (try? context.fetch(FetchDescriptor<Podcast>(predicate: #Predicate { $0.isFollowed },
            sortBy: [SortDescriptor(\Podcast.title)]))) ?? []
    }

    @discardableResult
    func play(_ episode: Episode, from source: PlaybackSource? = nil, order: [Episode] = []) -> Bool {
        guard !episode.isDeleted, let player else { return false }
        if player.current?.episodeID == episode.episodeID { player.play(); return true }
        return player.load(episode, from: source, order: order)
    }
}

@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private weak var controller: CPInterfaceController?
    private let queue = CPListTemplate(title: "Queue", sections: [])
    private let downloads = CPListTemplate(title: "Downloads", sections: [])
    private let playlists = CPListTemplate(title: "Playlists", sections: [])
    private var playlistList: (String, CPListTemplate)?
    private let shows = CPListTemplate(title: "Shows", sections: [])
    private var refreshTimer: Timer?
    private var showList: (Podcast, CPListTemplate)?

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        controller = interfaceController
        queue.tabImage = UIImage(systemName: "text.line.first.and.arrowtriangle.forward")
        downloads.tabImage = UIImage(systemName: "arrow.down.circle")
        shows.tabImage = UIImage(systemName: "square.grid.2x2")
        playlists.tabImage = UIImage(systemName: "music.note.list")
        refresh()
        // At most four tabs for an audio app.
        let tabs = (CarPlayLibrary.shared.showsQueue ? [queue] : []) + [playlists, downloads, shows]
        interfaceController.setRootTemplate(CPTabBarTemplate(templates: tabs), animated: false, completion: nil)
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        refreshTimer?.invalidate()
        refreshTimer = nil
        CarPlayLibrary.shared.player?.persistPositionNow()
        controller = nil
        showList = nil
        playlistList = nil
        // Disconnecting the screen does not interrupt an ongoing listening session.
    }

    private func refresh() {
        let library = CarPlayLibrary.shared
        setEpisodes(library.episodes(in: .upNext), on: queue, empty: "Queue episodes on your iPhone", source: .queue)
        let lists = library.playlists().prefix(CPListTemplate.maximumItemCount).map { playlist in
            let item = CPListItem(text: playlist.name, detailText: nil)
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, done in
                defer { done() }
                guard let self else { return }
                let list = CPListTemplate(title: playlist.name, sections: [])
                self.playlistList = (playlist.id, list)
                self.setPlaylist(playlist, on: list)
                self.controller?.pushTemplate(list, animated: true, completion: nil)
            }
            return item
        }
        playlists.updateSections([CPListSection(items: lists.isEmpty ? [emptyItem("Choose playlists for CarPlay on your iPhone")] : Array(lists))])
        addNowPlaying(to: playlists)
        if let (id, list) = playlistList, let playlist = PlaylistStore.shared.playlist(id) {
            setPlaylist(playlist, on: list)
        }
        setEpisodes(library.episodes(in: .downloads), on: downloads, empty: "Download episodes on your iPhone")
        let items = library.shows().prefix(CPListTemplate.maximumItemCount).map { podcast in
            let item = CPListItem(text: podcast.title, detailText: podcast.author)
            item.handler = { [weak self] _, done in
                defer { done() }
                guard let self, !podcast.isDeleted else { return }
                let list = CPListTemplate(title: podcast.title, sections: [])
                self.showList = (podcast, list)
                self.setEpisodes(library.episodes(for: podcast), on: list, empty: "No episodes yet")
                self.controller?.pushTemplate(list, animated: true, completion: nil)
            }
            return item
        }
        shows.updateSections([CPListSection(items: items.isEmpty ? [emptyItem("Follow shows on your iPhone")] : items)])
        addNowPlaying(to: shows)
        if let (podcast, list) = showList, !podcast.isDeleted {
            setEpisodes(library.episodes(for: podcast), on: list, empty: "No episodes yet")
        }
    }

    private func setPlaylist(_ playlist: Playlist, on template: CPListTemplate) {
        setEpisodes(CarPlayLibrary.shared.episodes(in: playlist), on: template, empty: "Nothing in this playlist",
                    source: .playlist(id: playlist.id, name: playlist.name))
    }

    private func setEpisodes(_ episodes: [Episode], on template: CPListTemplate, empty: String,
                             source: PlaybackSource? = nil) {
        let player = CarPlayLibrary.shared.player
        let items = episodes.prefix(CPListTemplate.maximumItemCount).map { episode in
            let item = CPListItem(text: episode.title, detailText: episode.podcast?.title)
            item.isPlaying = player?.current?.episodeID == episode.episodeID && player?.isPlaying == true
            item.playbackProgress = episode.duration > 0 ? min(1, max(0, episode.playPosition / episode.duration)) : 0
            item.handler = { [weak self] _, done in
                defer { done() }
                guard let self else { return }
                if CarPlayLibrary.shared.play(episode, from: source, order: episodes) { self.showNowPlaying() }
                else {
                    let alert = CPAlertTemplate(titleVariants: ["This episode is unavailable."],
                        actions: [CPAlertAction(title: "OK", style: .default) { [weak self] _ in
                            self?.controller?.dismissTemplate(animated: true, completion: nil)
                        }])
                    self.controller?.presentTemplate(alert, animated: true, completion: nil)
                }
            }
            return item
        }
        template.updateSections([CPListSection(items: items.isEmpty ? [emptyItem(empty)] : items)])
        addNowPlaying(to: template)
    }

    private func emptyItem(_ title: String) -> CPListItem {
        let item = CPListItem(text: title, detailText: nil)
        item.isEnabled = false
        return item
    }

    private func addNowPlaying(to template: CPListTemplate) {
        let button = CPBarButton(title: "Now Playing") { [weak self] _ in self?.showNowPlaying() }
        button.isEnabled = CarPlayLibrary.shared.player?.current != nil
        template.trailingNavigationBarButtons = [button]
    }

    private func showNowPlaying() {
        guard controller?.topTemplate !== CPNowPlayingTemplate.shared else { return }
        controller?.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }
}
