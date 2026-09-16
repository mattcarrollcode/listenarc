import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class EpisodeFlowTests: XCTestCase {
    func testBrowsingAndQueueingDoesNotFollowOrAddToLatest() throws {
        let container = try makeChapterFixtureContainer()
        let context = container.mainContext
        let feed = ParsedFeed(title: "Unfollowed show", items: [ParsedItem(
            guid: "one", title: "One episode", pubDate: .now, duration: 60,
            enclosureURL: "https://example.com/one.mp3")])
        let podcast = try addPodcast(feed: "https://example.com/feed", parsed: feed,
                                     context: context, follow: false)
        let episode = try XCTUnwrap(podcast.episodes.first)
        let id = episode.episodeID
        XCTAssertFalse(podcast.isFollowed)
        XCTAssertNil(episode.addedToQueueAt)

        let suite = "EpisodeFlowTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppModel(defaults: defaults)
        app.autoPrepareQueuedEpisodes = true
        EpisodeAutomation.queue(episode, context: context, app: app, pipeline: nil)
        XCTAssertNotNil(episode.addedToQueueAt)
        XCTAssertNotNil(episode.preparationRequestedAt)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Podcast>(
            predicate: #Predicate { $0.isFollowed })), 0)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<Episode>(
            predicate: #Predicate { $0.podcast?.isFollowed == true })), 0)

        let followed = try addPodcast(feed: podcast.feedURL, parsed: feed, context: context)
        XCTAssertTrue(followed.isFollowed)
        XCTAssertEqual(followed.podcastID, podcast.podcastID)
        XCTAssertEqual(followed.episodes.count, 1)
        XCTAssertEqual(followed.episodes.first?.episodeID, id)
        XCTAssertNotNil(followed.episodes.first?.addedToQueueAt)
        _ = try addPodcast(feed: podcast.feedURL, parsed: feed, context: context, follow: false)
        XCTAssertTrue(podcast.isFollowed, "Browsing again must not unfollow the show")
    }

    func testChaptersFinishTheFourthStageBeforeReadiness() async throws {
        let container = try makeChapterFixtureContainer()
        let episode = try insertReadyChapterEpisode(into: container.mainContext)
        let pipeline = Pipeline(context: container.mainContext,
                                chapterGenerator: ScriptedChapterGenerator(),
                                chapterAdmitted: { _ in true })
        let before = pipeline.preparationProgress(for: episode)
        XCTAssertTrue(before.analyze.isDone)
        XCTAssertFalse(before.isComplete)
        XCTAssertFalse(Readiness.of(episode, progress: before).isReady)

        pipeline.requestChapters(episode)
        await pipeline.chapterWork.waitUntilIdle()
        let after = pipeline.preparationProgress(for: episode)
        XCTAssertTrue(after.chapters.isDone)
        XCTAssertTrue(after.isComplete)
        XCTAssertTrue(Readiness.of(episode, progress: after).isReady)
        XCTAssertFalse(episode.chapters.isEmpty)
    }

    func testChapterPauseFailureAndUnavailableRemainHonest() throws {
        let container = try makeChapterFixtureContainer()
        let episode = try insertReadyChapterEpisode(into: container.mainContext)
        let running = ChapterPreparation.state(for: episode, status: .running(completed: 1, total: 4))
        XCTAssertTrue(running.isActive)
        XCTAssertEqual(running.fraction, 0.25)
        XCTAssertEqual(ChapterPreparation.state(for: episode, status: .paused).message, "Paused")
        episode.chapterAttemptRevision = ChapterService.attemptKey(transcriptRevision: episode.transcriptRevision)
        episode.chapterOutcome = ChapterOutcome.failed.rawValue
        XCTAssertEqual(Readiness.of(episode, progress: nil), .needsRetry)
        episode.chapterOutcome = ChapterOutcome.unavailable.rawValue
        XCTAssertEqual(ChapterPreparation.state(for: episode).phase, .skipped)
        XCTAssertTrue(Pipeline.forecast(for: episode).isComplete)
        episode.transcriptRevision = "replacement"
        XCTAssertEqual(ChapterPreparation.state(for: episode).phase, .waiting)
    }

    func testRetiredSearchTabOpensLibrary() throws {
        let suite = "EpisodeFlowTests.tabs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("search", forKey: AppDefaults.selectedTabKey)
        AppTabMigration.migrate(defaults: defaults)
        XCTAssertEqual(defaults.string(forKey: AppDefaults.selectedTabKey), "library")
    }
}
