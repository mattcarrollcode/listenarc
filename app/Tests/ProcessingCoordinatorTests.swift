import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class ProcessingCoordinatorTests: XCTestCase {
    private nonisolated(unsafe) var container: ModelContainer?

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    private func makeEpisode() throws -> Episode {
        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self])
        let opened = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        container = opened
        let episode = Episode(
            guid: "chapter-guard", title: "Episode", pubDate: .now,
            duration: 60, enclosureURL: "https://example.com/audio.mp3")
        episode.transcriptRevision = "transcript-1"
        episode.transcriptJSON = try TranscriptSegment.encode([
            TranscriptSegment(start: 0, end: 1, text: "fixture")])
        episode.analysisRevision = "analysis-1"
        episode.analysisTranscriptRevision = "transcript-1"
        episode.analysisAssetIdentity = episode.currentAssetIdentity
        episode.processing = .ready
        opened.mainContext.insert(episode)
        return episode
    }

    func testCancellationBeforeTranscriptionAdmissionResumesExactlyOnce() async {
        let capacity = TranscriptionCapacityCoordinator(capacity: 1)
        let runningWasAdmitted = await capacity.acquire("running")
        XCTAssertTrue(runningWasAdmitted)

        var queuedPosition: Int?
        let waiting = Task { @MainActor in
            await capacity.acquire("cancelled") { queuedPosition = $0 }
        }
        while capacity.waitingEpisodeIDs.isEmpty { await Task.yield() }
        XCTAssertEqual(queuedPosition, 1)

        capacity.cancel("cancelled")
        let cancelledWasAdmitted = await waiting.value
        XCTAssertFalse(cancelledWasAdmitted)
        XCTAssertTrue(capacity.waitingEpisodeIDs.isEmpty)

        capacity.release("running")
        let replacementWasAdmitted = await capacity.acquire("replacement")
        XCTAssertTrue(replacementWasAdmitted,
                      "cancelled admission must not consume a slot")
    }

    func testTranscriptionWaiterIsPromotedInOrder() async {
        let capacity = TranscriptionCapacityCoordinator(capacity: 1)
        let firstWasAdmitted = await capacity.acquire("first")
        XCTAssertTrue(firstWasAdmitted)
        let second = Task { @MainActor in await capacity.acquire("second") }
        while capacity.waitingEpisodeIDs.isEmpty { await Task.yield() }

        capacity.release("first")

        let secondWasAdmitted = await second.value
        XCTAssertTrue(secondWasAdmitted)
        XCTAssertEqual(capacity.running, ["second"])
        XCTAssertTrue(capacity.waitingEpisodeIDs.isEmpty)
    }

    func testSupersededPreparationRejectsDelayedCallbackAndFinish() {
        var generations = PreparationGenerationRegistry()
        let old = generations.begin("episode", generation: "old")
        let replacement = generations.begin("episode", generation: "replacement")

        XCTAssertFalse(generations.accepts(old, for: "episode"))
        XCTAssertFalse(generations.finish(old, for: "episode"))
        XCTAssertTrue(generations.accepts(replacement, for: "episode"))
        XCTAssertTrue(generations.finish(replacement, for: "episode"))
    }

}
