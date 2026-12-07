import XCTest
import SwiftData
@testable import ListenArc

@MainActor
final class AppAuditBehaviorTests: XCTestCase {
    /// The model's chapters skip whole ad breaks, edge to edge, rather than
    /// the detector's tighter segments with audio playing between them.
    func testSkipsFollowTheChapterRows() throws {
        let container = try ModelContainer(
            for: Schema([Podcast.self, Episode.self, AdSegment.self, Chapter.self, Annotation.self]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = container.mainContext
        let episode = Episode(guid: "rows", title: "Rows", pubDate: .now, duration: 300,
                              enclosureURL: "https://example.com/rows.mp3")
        context.insert(episode)
        episode.setSkipTypes([.ad, .outro])
        episode.chapters = [Chapter(start: 0, title: "Show", kind: .content),
                            Chapter(start: 100, title: "U.S. Bank", kind: .ad),
                            Chapter(start: 130, title: "Hotels.com", kind: .ad),
                            Chapter(start: 200, title: "More show", kind: .content),
                            Chapter(start: 280, title: "Bye", kind: .outro)]
        let notAnAd = AdSegment(start: 160, end: 170)
        notAnAd.override = .notAnAd
        episode.adSegments = [AdSegment(start: 104, end: 125), AdSegment(start: 133, end: 195), notAnAd]
        try context.save()

        let skipped = EpisodeOutline.plan(episode, duration: 300).filter(\.skipped)
        XCTAssertEqual(skipped.map { [$0.start, $0.end] }, [[100, 160], [170, 200], [280, 300]])

        // Publisher chapters carry no ad breaks: the detected ads are skipped.
        for chapter in episode.chapters { chapter.source = .publisher }
        let detected = EpisodeOutline.plan(episode, duration: 300).filter(\.skipped)
        XCTAssertEqual(detected.map { [$0.start, $0.end] }, [[104, 125], [133, 195], [280, 300]])
    }

    func testUndoSuppressionCoversTheRestOfTheSkippedSegment() {
        let segment = PlaybackSkipPolicy.Segment(start: 10, end: 30)

        // The old one-second suppression re-skipped here.
        XCTAssertEqual(
            PlaybackSkipPolicy.target(
                at: 14, segments: [segment], suppressedUntil: 13),
            30)
        // Undo now suppresses through the original segment boundary.
        XCTAssertNil(PlaybackSkipPolicy.target(
            at: 14, segments: [segment], suppressedUntil: 30))
    }

    func testFeedParserIsForgivingAndUsesDocumentedFallbacks() throws {
        let xml = """
        <rss><channel>
          <title>Example Show</title>
          <itunes:author>Example Author</itunes:author>
          <itunes:image href="https://example.com/show.jpg" />
          <item>
            <title>Playable</title>
            <pubDate>Tue, 01 Sep 2026 12:00:00 -0700</pubDate>
            <itunes:duration>1:02:03</itunes:duration>
            <enclosure url="https://example.com/episode.mp3" length="123" />
          </item>
          <item>
            <title>Not audio</title>
            <enclosure url="https://example.com/video.mp4" type="video/mp4" />
          </item>
        </channel></rss>
        """
        let feed = try XCTUnwrap(FeedParser.parse(Data(xml.utf8)))

        XCTAssertEqual(feed.title, "Example Show")
        XCTAssertEqual(feed.author, "Example Author")
        XCTAssertEqual(feed.artworkURL, "https://example.com/show.jpg")
        XCTAssertEqual(feed.items.count, 1)
        XCTAssertEqual(feed.items[0].guid, "https://example.com/episode.mp3")
        XCTAssertEqual(feed.items[0].duration, 3_723)
        XCTAssertEqual(feed.items[0].enclosureLength, 123)
    }

    func testOPMLParserFlattensFoldersAndDeduplicatesFeeds() {
        let xml = """
        <opml><body><outline text="Folder">
          <outline title="One" xmlUrl="https://example.com/feed.xml" />
          <outline title="Duplicate" xmlURL="https://example.com/feed.xml" />
          <outline title="Two" xmlurl="https://example.org/rss" />
          <outline title="Invalid" xmlUrl="   " />
        </outline></body></opml>
        """

        XCTAssertEqual(OPMLParser.parse(Data(xml.utf8)), [
            OPMLSubscription(title: "One", feedURL: "https://example.com/feed.xml"),
            OPMLSubscription(title: "Two", feedURL: "https://example.org/rss")
        ])
    }

    func testPlayedRetentionUsesInjectedClockAndKeepsCurrentEpisodeEligible() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let episode = Episode(
            guid: "retention", title: "Retention", pubDate: now,
            duration: 100, enclosureURL: "https://example.com/audio.mp3")
        episode.isPlayed = true
        episode.playedAt = now.addingTimeInterval(-86_401)

        XCTAssertTrue(EpisodeAutomation.retentionLapsed(
            episode, now: now, retention: .oneDay))
        XCTAssertFalse(EpisodeAutomation.retentionLapsed(
            episode, now: now, retention: .threeDays))
    }

    func testCleanupPlayedEvictsAudioPreservesArtifactsAndKeepsCurrentEpisode() throws {
        let previousRetention = PlayedRetention.current
        PlayedRetention.current = .immediately
        defer { PlayedRetention.current = previousRetention }

        let container = try ModelContainer(
            for: Schema([
                Podcast.self, Episode.self, AdSegment.self,
                Chapter.self, Annotation.self
            ]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = container.mainContext
        let stale = Episode(
            guid: "cleanup-stale", title: "Stale", pubDate: .now,
            duration: 100, enclosureURL: "https://example.com/stale.mp3")
        let current = Episode(
            guid: "cleanup-current", title: "Current", pubDate: .now,
            duration: 100, enclosureURL: "https://example.com/current.mp3")
        var audioFiles: [URL] = []
        defer { for file in audioFiles { try? FileManager.default.removeItem(at: file) } }
        for episode in [stale, current] {
            episode.isPlayed = true
            episode.playedAt = .distantPast
            episode.transcriptJSON = Data("transcript".utf8)
            episode.processing = .ready
            episode.addedToQueueAt = .now
            episode.localFileName = "retention-test-\(UUID().uuidString).mp3"
            let audio = try XCTUnwrap(episode.localURL)
            try FileManager.default.createDirectory(at: audio.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("synthetic audio".utf8).write(to: audio)
            audioFiles.append(audio)
            context.insert(episode)

            let segment = AdSegment(start: 10, end: 20)
            segment.episode = episode
            context.insert(segment)
            let chapter = Chapter(start: 0, title: "Opening")
            chapter.episode = episode
            context.insert(chapter)
        }
        // Every logical artifact survives audio eviction, including generated
        // results. Current playback retains both its file and runtime state.
        let correction = AdSegment(start: 30, end: 40, source: .user)
        correction.episode = stale
        context.insert(correction)
        let rejected = AdSegment(start: 50, end: 60)
        rejected.override = .notAnAd
        rejected.episode = stale
        context.insert(rejected)
        let published = Chapter(start: 0, title: "Cold open", source: .publisher)
        published.episode = stale
        context.insert(published)
        try context.save()

        EpisodeAutomation.cleanupPlayed(
            context: context, keeping: current.episodeID)

        XCTAssertNil(stale.localFileName)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioFiles[0].path))
        XCTAssertEqual(stale.transcriptJSON, Data("transcript".utf8))
        XCTAssertEqual(stale.processing, .none)
        XCTAssertNotNil(stale.addedToQueueAt)
        XCTAssertEqual(Set(stale.adSegments.map(\.start)), [10, 30, 50])
        XCTAssertEqual(Set(stale.chapters.map(\.source)), [.publisher, .generated])
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioFiles[1].path))
        XCTAssertNotNil(current.transcriptJSON)
        XCTAssertEqual(current.processing, .ready)
        XCTAssertFalse(current.adSegments.isEmpty)
        XCTAssertFalse(current.chapters.isEmpty)
    }
}
