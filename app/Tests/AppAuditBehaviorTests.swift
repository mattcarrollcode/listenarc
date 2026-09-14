import XCTest
import SwiftData
@testable import ListenArc

@MainActor
final class AppAuditBehaviorTests: XCTestCase {
    func testPlaybackSegmentsRejectInvalidRowsAndCoalesceSmallSeams() {
        let first = AdSegment(start: 10, end: 20)
        let tail = AdSegment(start: 20.5, end: 31)
        let rejected = AdSegment(start: 40, end: 60)
        rejected.override = .notAnAd
        let invalid = AdSegment(start: 80, end: 70)

        XCTAssertEqual(
            PlaybackSkipPolicy.validSegments([tail, rejected, invalid, first]),
            [PlaybackSkipPolicy.Segment(start: 10, end: 31)])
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

    func testCleanupPlayedDeletesDerivedDataButKeepsCurrentEpisode() throws {
        let previousRetention = PlayedRetention.current
        PlayedRetention.current = .immediately
        defer { PlayedRetention.current = previousRetention }

        let container = try ModelContainer(
            for: Schema([
                Podcast.self, Episode.self, AdSegment.self,
                Chapter.self, Annotation.self
            ]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let stale = Episode(
            guid: "cleanup-stale", title: "Stale", pubDate: .now,
            duration: 100, enclosureURL: "https://example.com/stale.mp3")
        let current = Episode(
            guid: "cleanup-current", title: "Current", pubDate: .now,
            duration: 100, enclosureURL: "https://example.com/current.mp3")
        for episode in [stale, current] {
            episode.isPlayed = true
            episode.playedAt = .distantPast
            episode.transcriptJSON = Data("transcript".utf8)
            episode.processing = .ready
            episode.addedToQueueAt = .now
            context.insert(episode)

            let segment = AdSegment(start: 10, end: 20)
            segment.episode = episode
            context.insert(segment)
            let chapter = Chapter(start: 0, title: "Opening")
            chapter.episode = episode
            context.insert(chapter)
        }
        // Ground truth and exact chapters outlive the released transcript.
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

        XCTAssertNil(stale.transcriptJSON)
        XCTAssertEqual(stale.processing, .none)
        XCTAssertNil(stale.addedToQueueAt)
        XCTAssertEqual(Set(stale.adSegments.map(\.start)), [30, 50],
                       "user segments and overrides survive retention cleanup")
        XCTAssertEqual(stale.chapters.map(\.source), [.publisher])
        XCTAssertNotNil(current.transcriptJSON)
        XCTAssertEqual(current.processing, .ready)
        XCTAssertFalse(current.adSegments.isEmpty)
        XCTAssertFalse(current.chapters.isEmpty)
    }

    func testChapterReducerExcludesAdsAndSnapsNearbyBoundaries() {
        let chapters = [
            ChapterCandidate(start: 0, title: "Opening", sourceChunk: 0),
            ChapterCandidate(start: 80, title: "Advertisement", sourceChunk: 0),
            ChapterCandidate(start: 205, title: "First topic", sourceChunk: 1),
            ChapterCandidate(start: 400, title: "Second topic", sourceChunk: 1)
        ]

        let reduced = ChapterReducer.reduce(
            chapters, excluding: [(start: 50, end: 200)])
        XCTAssertEqual(reduced.map(\.start), [0, 200, 400])
        XCTAssertEqual(reduced.map(\.title), ["Opening", "First topic", "Second topic"])
    }
}
