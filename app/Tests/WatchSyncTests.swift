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

    func testArtworkRoundTripsAndOldLibrariesWithoutArtworkStillDecode() throws {
        var episode = WatchEpisode(id: "legacy", title: "Episode", show: "Show", duration: 60,
            published: Date(timeIntervalSince1970: 1_700_000_000), ads: [], chapters: [],
            position: 12, played: false, managed: true, fileName: "episode.mp3")
        let oldJSON = try JSONEncoder().encode(episode)
        let oldDictionary = try XCTUnwrap(JSONSerialization.jsonObject(with: oldJSON) as? [String: Any])
        XCTAssertNil(oldDictionary["artworkData"])
        XCTAssertEqual(try JSONDecoder().decode(WatchEpisode.self, from: oldJSON), episode)
        episode.artworkData = Data([0xFF, 0xD8, 0xFF, 0xD9])
        XCTAssertEqual(WatchEpisode(metadata: episode.metadata()), episode)
        XCTAssertEqual(try JSONDecoder().decode(WatchEpisode.self,
            from: JSONEncoder().encode(episode)), episode)
    }

    func testWatchSpeedRecoversInvalidPreferencesAndClampsSteps() {
        XCTAssertEqual(WatchPlaybackSpeed.normalized(0), 1)
        XCTAssertEqual(WatchPlaybackSpeed.normalized(.nan), 1)
        XCTAssertEqual(WatchPlaybackSpeed.normalized(.infinity), 1)
        XCTAssertEqual(WatchPlaybackSpeed.normalized(-2), 1)
        XCTAssertEqual(WatchPlaybackSpeed.normalized(0.25), 0.5)
        XCTAssertEqual(WatchPlaybackSpeed.normalized(3.25), 3)
        XCTAssertEqual(WatchPlaybackSpeed.normalized(1.3), 1.25)
        XCTAssertEqual(WatchPlaybackSpeed.normalized(2.5), 2.5)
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

    func testOnlySelectedReadyEpisodesSendAndLeavingQueueRemovesCopies() {
        let plan = WatchSyncPlan.make(
            queue: [("a", true), ("b", false), ("c", true), ("d", true), ("e", true)],
            selected: ["a", "b", "c", "d"], onWatch: ["c", "x"], sending: ["d", "y"])
        XCTAssertEqual(plan.send, ["a"])
        XCTAssertEqual(plan.remove, ["x", "y"])
        let noSelection = WatchSyncPlan.make(queue: [("a", true)], selected: [],
                                             onWatch: [], sending: [])
        XCTAssertTrue(noSelection.send.isEmpty, "Queueing alone never sends to Watch")
    }
}
