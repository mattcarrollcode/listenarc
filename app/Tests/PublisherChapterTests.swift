import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class PublisherChapterTests: XCTestCase {
    private nonisolated(unsafe) var container: ModelContainer?

    nonisolated override func tearDown() {
        container = nil
        super.tearDown()
    }

    func testPodcastNamespaceJSONIsNormalized() {
        let json = """
        {"version":"1.2.0","chapters":[
          {"startTime":"300.5","title":"Second"},
          {"startTime":0,"title":"  Cold   open "},
          {"startTime":0.4,"title":"Too close"},
          {"startTime":120,"title":"Hidden","toc":false},
          {"startTime":true,"title":"Boolean"},
          {"startTime":600}
        ]}
        """
        XCTAssertEqual(PublisherChapters.parseJSON(Data(json.utf8)), [
            ExternalChapter(start: 0, title: "Cold open"),
            ExternalChapter(start: 300.5, title: "Second"),
            ExternalChapter(start: 600, title: "Chapter 3")
        ])
    }

    func testFeedRecordsPublisherChapterInputs() throws {
        let xml = """
        <rss version="2.0" xmlns:podcast="https://podcastindex.org/namespace/1.0" \
        xmlns:psc="http://podlove.org/simple-chapters">
        <channel><title>Show</title>
        <item><title>One</title><guid>one</guid>
          <enclosure url="https://example.com/one.mp3" type="audio/mpeg" length="1"/>
          <podcast:chapters url="https://example.com/one.json" type="application/json+chapters"/>
          <psc:chapters version="1.2">
            <psc:chapter start="00:00:00.000" title="Intro"/>
            <psc:chapter start="1:02:03.5" title="Deep dive"/>
            <psc:chapter start="bogus" title="Skipped"/>
          </psc:chapters>
        </item></channel></rss>
        """
        let item = try XCTUnwrap(FeedParser.parse(Data(xml.utf8))?.items.first)
        XCTAssertEqual(item.chaptersURL, "https://example.com/one.json")
        XCTAssertEqual(item.inlineChapters, [
            ExternalChapter(start: 0, title: "Intro"),
            ExternalChapter(start: 3_723.5, title: "Deep dive")
        ])
        XCTAssertEqual(PublisherChapters.parseTime("12:34"), 754)
        XCTAssertNil(PublisherChapters.parseTime("1.5:00"))
    }

    func testPublisherChaptersWinWithoutGeneration() async throws {
        let opened = try makeChapterFixtureContainer()
        container = opened
        let context = opened.mainContext
        let episode = try insertReadyChapterEpisode(into: context)
        episode.publisherChaptersJSON = PublisherChapters.encode([
            ExternalChapter(start: 0, title: "Cold open"),
            ExternalChapter(start: 300, title: "Interview")
        ])
        try context.save()
        let generator = ScriptedChapterGenerator()
        let pipeline = Pipeline(
            context: context, chapterGenerator: generator, chapterAdmitted: { _ in true })

        pipeline.requestChapters(episode)
        await pipeline.chapterWork.waitUntilIdle()

        let calls = await generator.calls
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(episode.chapters.sorted { $0.start < $1.start }.map(\.title),
                       ["Cold open", "Interview"])
        XCTAssertEqual(Set(episode.chapters.map(\.source)), [.publisher])
        XCTAssertEqual(ChapterPlanner.work(for: episode, retry: true), .none,
                       "exact chapters are never regenerated")
    }
}
