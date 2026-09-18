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
        let descriptor = FetchDescriptor<Episode>(sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
        let episodes = (try? context.fetch(descriptor)) ?? []
        switch collection {
        case .upNext:
            return episodes.filter { $0.addedToQueueAt != nil && !$0.isCompleted }
                .sorted { ($0.addedToQueueAt ?? .distantFuture) < ($1.addedToQueueAt ?? .distantFuture) }
        case .downloads:
            return episodes.filter { !$0.isCompleted && $0.verifiedLocalURL != nil }
        }
    }

    func shows() -> [Podcast] {
        guard let context else { return [] }
        return (try? context.fetch(FetchDescriptor<Podcast>(predicate: #Predicate { $0.isFollowed },
            sortBy: [SortDescriptor(\Podcast.title)]))) ?? []
    }

    @discardableResult
    func play(_ episode: Episode) -> Bool {
        guard !episode.isDeleted, let player else { return false }
        if player.current?.episodeID == episode.episodeID { player.play(); return true }
        return player.load(episode)
    }
}

@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private weak var controller: CPInterfaceController?
    private let queue = CPListTemplate(title: "Up Next", sections: [])
    private let downloads = CPListTemplate(title: "Downloads", sections: [])
    private let shows = CPListTemplate(title: "Shows", sections: [])
    private var refreshTimer: Timer?
    private var showList: (Podcast, CPListTemplate)?

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        controller = interfaceController
        queue.tabImage = UIImage(systemName: "text.line.first.and.arrowtriangle.forward")
        downloads.tabImage = UIImage(systemName: "arrow.down.circle")
        shows.tabImage = UIImage(systemName: "square.grid.2x2")
        refresh()
        interfaceController.setRootTemplate(CPTabBarTemplate(templates: [queue, downloads, shows]), animated: false, completion: nil)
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
        // Disconnecting the screen does not interrupt an ongoing listening session.
    }

    private func refresh() {
        let library = CarPlayLibrary.shared
        setEpisodes(library.episodes(in: .upNext), on: queue, empty: "Queue episodes on your iPhone")
        setEpisodes(library.episodes(in: .downloads), on: downloads, empty: "Download episodes on your iPhone")
        let items = library.shows().prefix(CPListTemplate.maximumItemCount).map { podcast in
            let item = CPListItem(text: podcast.title, detailText: podcast.author)
            item.handler = { [weak self] _, done in
                defer { done() }
                guard let self, !podcast.isDeleted else { return }
                let list = CPListTemplate(title: podcast.title, sections: [])
                self.showList = (podcast, list)
                self.setEpisodes(podcast.episodes.sorted { $0.pubDate > $1.pubDate }, on: list, empty: "No episodes yet")
                self.controller?.pushTemplate(list, animated: true, completion: nil)
            }
            return item
        }
        shows.updateSections([CPListSection(items: items.isEmpty ? [emptyItem("Follow shows on your iPhone")] : items)])
        addNowPlaying(to: shows)
        if let (podcast, list) = showList, !podcast.isDeleted {
            setEpisodes(podcast.episodes.sorted { $0.pubDate > $1.pubDate }, on: list, empty: "No episodes yet")
        }
    }

    private func setEpisodes(_ episodes: [Episode], on template: CPListTemplate, empty: String) {
        let player = CarPlayLibrary.shared.player
        let items = episodes.prefix(CPListTemplate.maximumItemCount).map { episode in
            let item = CPListItem(text: episode.title, detailText: episode.podcast?.title)
            item.isPlaying = player?.current?.episodeID == episode.episodeID && player?.isPlaying == true
            item.playbackProgress = episode.duration > 0 ? min(1, max(0, episode.playPosition / episode.duration)) : 0
            item.handler = { [weak self] _, done in
                defer { done() }
                guard let self else { return }
                if CarPlayLibrary.shared.play(episode) { self.showNowPlaying() }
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
