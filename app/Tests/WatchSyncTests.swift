import XCTest
@testable import ListenArc

/// The Apple Watch transfer format and which episodes Up Next sync moves.
final class WatchSyncTests: XCTestCase {
    func testEpisodeMetadataRoundTripsAsAPropertyList() throws {
        let episode = WatchEpisode(
            id: "feed/episode 1", title: "74. Fonts", show: "The Economics of Everyday Things",
            duration: 1_320, published: Date(timeIntervalSince1970: 1_700_000_000),
            ads: [.init(start: 10, end: 70), .init(start: 600, end: 648)],
            chapters: [.init(start: 0, title: "Intro")],
            position: 42, played: false, managed: true,
            fileName: WatchEpisode.fileName(for: "feed/episode 1", extension: "MP3"))

        XCTAssertTrue(PropertyListSerialization.propertyList(episode.metadata(), isValidFor: .binary),
                      "WCSession rejects metadata that is not a property list")
        XCTAssertEqual(WatchEpisode(metadata: episode.metadata()), episode)
        XCTAssertTrue(episode.fileName.hasSuffix(".mp3"))
        XCTAssertEqual(episode.fileName.count, 68)
        XCTAssertEqual(episode.adSeconds, 108, accuracy: 0.001)
        XCTAssertEqual(WatchEpisode.ads(flattened: WatchEpisode.flatten(episode.ads)), episode.ads)
        XCTAssertNil(WatchEpisode(metadata: ["something": "else"]))
        var invalid = episode
        invalid.fileName = "../Library.json"
        XCTAssertNil(WatchEpisode(metadata: invalid.metadata()))
        invalid = episode
        invalid.position = .infinity
        XCTAssertNil(WatchEpisode(metadata: invalid.metadata()))
    }

    func testFileNamesDoNotCollideOrEscapeTheLibrary() {
        XCTAssertNotEqual(WatchEpisode.fileName(for: "feed/a", extension: "mp3"),
                          WatchEpisode.fileName(for: "feed-a", extension: "mp3"))
        let prefix = String(repeating: "x", count: 100)
        XCTAssertNotEqual(WatchEpisode.fileName(for: prefix + "a", extension: "mp3"),
                          WatchEpisode.fileName(for: prefix + "b", extension: "mp3"))
        XCTAssertFalse(WatchEpisode.fileName(for: "../a", extension: "../../bad").contains("/"))
    }

    func testMalformedAdCorrectionsCannotProduceInvalidSeeks() {
        XCTAssertEqual(WatchEpisode.ads(flattened: []), [])
        XCTAssertEqual(WatchEpisode.ads(flattened: [1]), [])
        XCTAssertEqual(WatchEpisode.ads(flattened: [-1, 2, 4, 3, .nan, 8, 10, 20, 30]),
                       [.init(start: 10, end: 20)])
    }

    func testUpNextSyncSendsTheFirstReadyEpisodesAndRemovesWhatLeft() {
        let plan = WatchSyncPlan.make(
            queue: [("a", true), ("b", false), ("c", true), ("d", true), ("e", true)],
            onWatch: ["c", "x", "y"], managed: ["c", "x"], sending: ["d"], limit: 3)
        // a, c, d are the first three ready: c is there, d is on its way.
        XCTAssertEqual(plan.send, ["a"])
        // x was put there by the sync and left Up Next; y was sent by hand.
        XCTAssertEqual(plan.remove, ["x"])

        let off = WatchSyncPlan.make(queue: [("a", true)], onWatch: ["a", "m"],
                                     managed: ["a"], sending: [], limit: 0)
        XCTAssertEqual(off, WatchSyncPlan(send: [], remove: ["a"]),
                       "turning the setting off takes only synced episodes off the watch")
    }
}
