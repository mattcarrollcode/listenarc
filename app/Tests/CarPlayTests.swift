import CarPlay
import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class CarPlayTests: XCTestCase {
    func testCarPlaySceneDeclaresBothAudioLifecycleSelectors() {
        let scene = CarPlaySceneDelegate()
        XCTAssertTrue(scene.responds(to: NSSelectorFromString("templateApplicationScene:didConnectInterfaceController:")))
        XCTAssertTrue(scene.responds(to: NSSelectorFromString("templateApplicationScene:didDisconnectInterfaceController:")))
        let manifest = Bundle.main.infoDictionary?["UIApplicationSceneManifest"] as? [String: Any]
        let configurations = manifest?["UISceneConfigurations"] as? [String: Any]
        let car = configurations?["CPTemplateApplicationSceneSessionRoleApplication"] as? [[String: Any]]
        XCTAssertEqual(car?.first?["UISceneClassName"] as? String, "CPTemplateApplicationScene")
        XCTAssertTrue((car?.first?["UISceneDelegateClassName"] as? String)?.hasSuffix(".CarPlaySceneDelegate") == true)
    }

    func testCarPlayUsesPersistentQueueOrderAndFollowedShowsWithoutPhoneView() throws {
        let container = try ModelContainer(for: Podcast.self, Episode.self, AdSegment.self, Chapter.self, Annotation.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = container.mainContext
        let show = Podcast(feedURL: "https://example.test/feed", title: "Show")
        let unfollowed = Podcast(feedURL: "https://example.test/other", title: "Other"); unfollowed.isFollowed = false
        context.insert(show); context.insert(unfollowed)
        func episode(_ id: String, queued: Double?, completed: Bool = false) -> Episode {
            let e = Episode(guid: id, title: id, pubDate: .now, duration: 600,
                enclosureURL: "https://example.test/\(id).mp3")
            e.internalID = id; e.podcast = show
            e.addedToQueueAt = queued.map(Date.init(timeIntervalSince1970:))
            e.isPlayed = completed
            if completed { e.playPosition = 600 }
            context.insert(e)
            return e
        }
        _ = episode("later", queued: 20)
        _ = episode("first", queued: 10)
        _ = episode("done", queued: 5, completed: true)
        _ = episode("not-queued", queued: nil)
        try context.save()
        let library = CarPlayLibrary()
        library.configure(context: context, player: PlayerService())
        XCTAssertEqual(library.episodes(in: .upNext).map(\.episodeID), ["first", "later"])
        XCTAssertTrue(library.episodes(in: .downloads).isEmpty)
        XCTAssertEqual(library.shows().map(\.title), ["Show"])
        XCTAssertNotNil(library.player)
    }
}
