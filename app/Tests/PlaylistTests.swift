import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class PlaylistTests: XCTestCase {
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: Schema([Podcast.self, Episode.self, AdSegment.self, Chapter.self, Annotation.self]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    private func episode(_ id: String, show: Podcast, daysAgo: Double, minutes: Double = 40,
                         position: Double = 0, in context: ModelContext) -> Episode {
        let episode = Episode(guid: id, title: id, pubDate: Date(timeIntervalSince1970: 1_000_000 - daysAgo * 86_400),
                              duration: minutes * 60, enclosureURL: "https://example.com/\(id).mp3")
        episode.internalID = id
        episode.playPosition = position
        episode.podcast = show
        context.insert(episode)
        return episode
    }

    func testRulesFilterThenOrderWithPriorityShowsFirst() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let news = Podcast(feedURL: "https://news.example/feed", title: "News")
        let talk = Podcast(feedURL: "https://talk.example/feed", title: "Talk")
        let gone = Podcast(feedURL: "https://gone.example/feed", title: "Gone")
        gone.isFollowed = false
        [news, talk, gone].forEach(context.insert)
        let now = Date(timeIntervalSince1970: 1_000_000)
        let candidates = [
            episode("news-old", show: news, daysAgo: 5, in: context),
            episode("news-new", show: news, daysAgo: 1, in: context),
            episode("talk-new", show: talk, daysAgo: 0.5, in: context),
            episode("talk-long", show: talk, daysAgo: 2, minutes: 90, in: context),
            episode("talk-started", show: talk, daysAgo: 3, position: 600, in: context),
            episode("unfollowed", show: gone, daysAgo: 1, in: context),
        ]
        let finished = episode("talk-played", show: talk, daysAgo: 1, in: context)
        finished.isPlayed = true

        var rules = Playlist.Rules()
        let ids = { PlaylistContents.arrange(candidates + [finished], rules: rules, now: now).map(\.episodeID) }
        XCTAssertEqual(ids(), ["talk-new", "news-new", "talk-long", "talk-started", "news-old"])

        rules.priorityShows = [news.feedURL]
        XCTAssertEqual(ids(), ["news-new", "news-old", "talk-new", "talk-long", "talk-started"])

        rules = Playlist.Rules(releasedWithinDays: 2, maximumMinutes: 60, order: .oldestFirst)
        XCTAssertEqual(ids(), ["news-new", "talk-new"])

        rules = Playlist.Rules(shows: [talk.feedURL], include: .inProgress)
        XCTAssertEqual(ids(), ["talk-started"])
    }

    func testHandBuiltPlaylistKeepsItsOrderAndHidesPlayedEpisodes() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let show = Podcast(feedURL: "https://show.example/feed", title: "Show")
        context.insert(show)
        let first = episode("first", show: show, daysAgo: 3, in: context)
        let second = episode("second", show: show, daysAgo: 1, in: context)
        let played = episode("played", show: show, daysAgo: 2, in: context)
        played.isPlayed = true
        _ = (first, second)
        try context.save()

        let playlist = Playlist(id: "mine", name: "Mine", kind: .manual,
                                episodeIDs: ["second", "missing", "played", "first"])
        XCTAssertEqual(PlaylistContents.episodes(playlist, in: context).map(\.episodeID), ["second", "first"])
    }

    func testFirstEpisodesMatchTheFullListAcrossOrders() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let show = Podcast(feedURL: "https://show.example/feed", title: "Show")
        context.insert(show)
        for index in 0..<30 {
            let item = episode("e\(index)", show: show, daysAgo: Double(index), in: context)
            item.isPlayed = index % 3 == 0
        }
        try context.save()
        let now = Date(timeIntervalSince1970: 1_000_000)
        for order in Playlist.Order.allCases {
            var playlist = Playlist.newRules()
            playlist.rules.order = order
            playlist.rules.releasedWithinDays = 20
            let full = PlaylistContents.episodes(playlist, in: context, now: now).map(\.episodeID)
            XCTAssertEqual(PlaylistContents.first(4, of: playlist, in: context, now: now).map(\.episodeID),
                           Array(full.prefix(4)), "\(order)")
        }
    }

    func testPlaylistsStoredByAnOlderBuildDecodeWithDefaults() throws {
        let json = #"[{"id":"x","name":"Old","kind":"rules","rules":{"order":"oldestFirst"},"prepareAhead":2}]"#
        let decoded = try JSONDecoder().decode([Playlist].self, from: Data(json.utf8))
        XCTAssertEqual(decoded.first?.rules.order, .oldestFirst)
        XCTAssertEqual(decoded.first?.rules.include, .unplayed)
        XCTAssertEqual(decoded.first?.prepareAhead, 2)
        XCTAssertEqual(decoded.first?.inCarPlay, true)
        XCTAssertEqual(decoded.first?.watchCount, 0)
        XCTAssertEqual(decoded.first?.episodeIDs, [])
    }

    func testPinningAnotherPlaylistReplacesThePinAndDeletingUnpins() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PlaylistTests-\(UUID().uuidString)"))
        let store = PlaylistStore(defaults: defaults)
        XCTAssertEqual(store.playlists.map(\.id), [Playlist.queueID, Playlist.allEpisodesID])
        XCTAssertEqual(store.pinnedID, Playlist.queueID)

        let news = Playlist.newRules(name: "News")
        store.save(news)
        store.setPinned(news.id)
        XCTAssertEqual(store.pinnedID, news.id)
        XCTAssertEqual(PlaylistStore(defaults: defaults).pinnedID, news.id)

        store.delete(news.id)
        XCTAssertEqual(store.pinnedID, Playlist.queueID)
        store.delete(Playlist.queueID)
        XCTAssertNotNil(store.playlist(Playlist.queueID), "built-ins cannot be deleted")

        store.setPinned(nil)
        XCTAssertNil(PlaylistStore(defaults: defaults).pinnedID)
    }
}
