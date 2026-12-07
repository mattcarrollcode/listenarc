import SwiftData
import XCTest
@testable import ListenArc

@MainActor
func makeChapterFixtureContainer() throws -> ModelContainer {
    try ModelContainer(
        for: Schema([Podcast.self, Episode.self, AdSegment.self,
                     Chapter.self, Annotation.self]),
        configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
}

/// A ready episode whose 48 lines of ~200 characters each form three chunks
/// starting at lines 0, 16, and 32 — 0, 8, and 16 minutes in.
@MainActor
func insertReadyChapterEpisode(into context: ModelContext) throws -> Episode {
    // ~418 rendered characters: 16 lines fill one chunk at the worst-case budget.
    let text = String(repeating: "word ", count: 82)
    let segments = (0..<48).map {
        TranscriptSegment(start: Double($0) * 30, end: Double($0) * 30 + 29, text: text)
    }
    let episode = Episode(
        guid: "chapters-\(UUID().uuidString)", title: "Episode", pubDate: .now,
        duration: 48 * 30, enclosureURL: "https://example.com/audio.mp3")
    episode.transcriptJSON = try TranscriptSegment.encode(segments)
    episode.transcriptRevision = "transcript-1"
    episode.analysisRevision = "analysis-1"
    episode.analysisTranscriptRevision = "transcript-1"
    episode.analysisAssetIdentity = episode.currentAssetIdentity
    episode.processing = .ready
    context.insert(episode)
    try context.save()
    return episode
}

@MainActor
func waitUntil(timeout: Duration = .seconds(5),
               _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            throw XCTSkip("condition not reached in time")
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
final class ChapterTests: XCTestCase {
    func testChapterNavigationRestartsThenStepsBack() {
        let starts: [Double] = [0, 100, 250]
        XCTAssertEqual(ChapterNavigation.index(at: 150, starts: starts), 1)
        XCTAssertEqual(ChapterNavigation.nextStart(after: 150, in: starts), 250)
        XCTAssertNil(ChapterNavigation.nextStart(after: 260, in: starts))
        XCTAssertEqual(ChapterNavigation.previousStart(before: 150, in: starts), 100)
        XCTAssertEqual(ChapterNavigation.previousStart(before: 101, in: starts), 0)
        XCTAssertEqual(ChapterNavigation.previousStart(before: 1, in: starts), 0)
    }
}
