import Foundation
import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class AdSegmentBehaviorTests: XCTestCase {
    func testBoundaryCorrectionPreservesProvenanceAndUndo() {
        let episode = makeEpisode()
        episode.analysisAssetIdentity = "original-audio"
        episode.transcriptRevision = "original-transcript"
        let segment = addSegment(to: episode, start: 10, end: 20, source: .model)
        let correction = AdBoundaryCorrection(segment: segment, episode: episode, start: 8, end: 23)
        correction.apply()
        XCTAssertEqual(segment.start, 8)
        XCTAssertEqual(segment.end, 23)
        XCTAssertEqual(segment.override, .adjusted)
        episode.analysisAssetIdentity = "new-audio"
        XCTAssertEqual(correction.annotation.capturedAssetIdentity, "original-audio")
        XCTAssertEqual(correction.annotation.previousStart, 10)
        XCTAssertTrue(correction.annotation.needsReview)
        correction.restore()
        XCTAssertEqual(segment.start, 10)
        XCTAssertEqual(segment.end, 20)
        XCTAssertEqual(segment.override, .none)
        XCTAssertFalse(AdBoundaryCorrection.valid(start: .nan, end: 20, duration: 30))
        XCTAssertFalse(AdBoundaryCorrection.valid(start: 10, end: 31, duration: 30))
    }

    func testActiveSegmentsUseOnlyTheDurableUserOverride() {
        let previous = AdModelSettings.skipModelBlocks
        defer { AdModelSettings.skipModelBlocks = previous }

        let episode = makeEpisode()
        let lexical = addSegment(to: episode, start: 10, end: 20, source: .detector)
        let user = addSegment(to: episode, start: 30, end: 40, source: .user)
        let model = addSegment(to: episode, start: 50, end: 60, source: .model)

        AdModelSettings.skipModelBlocks = false
        XCTAssertEqual(episode.activeAdSegments.map(\.source), [.detector, .user, .model])
        XCTAssertEqual(episode.activeAdSegments.map(\.start), [
            lexical.start, user.start, model.start
        ])

        AdModelSettings.skipModelBlocks = true
        XCTAssertEqual(
            episode.activeAdSegments.map(\.source), [.detector, .user, .model])
        XCTAssertEqual(episode.activeAdSegments.map(\.start), [
            lexical.start, user.start, model.start
        ])

        model.override = .notAnAd
        XCTAssertEqual(episode.activeAdSegments.map(\.source), [.detector, .user])
    }

    /// The switch ships on. Registration is what makes that true for an
    /// install that has never touched it, so assert the registration rather
    /// than the `@AppStorage` literal, which is only a fallback.
    func testSkipModelBlocksDefaultsToOnForAFreshInstall() throws {
        let suite = "AdSegmentBehaviorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // No "unregistered reads false" assertion here: these tests are hosted
        // by the app, so `ListenArcApp.init()` has already registered the key
        // into the process-wide registration domain that every UserDefaults
        // instance consults — which is itself the behaviour being relied on.
        AdModelSettings.registerDefaults(defaults)
        XCTAssertTrue(defaults.bool(forKey: AdModelSettings.skipModelBlocksKey))

        // An explicit opt-out still wins over the registered default.
        defaults.set(false, forKey: AdModelSettings.skipModelBlocksKey)
        XCTAssertFalse(defaults.bool(forKey: AdModelSettings.skipModelBlocksKey))
    }

    func testAnnotationExportIncludesModelSource() throws {
        let episode = makeEpisode()
        let detector = addSegment(to: episode, start: 10, end: 20, source: .detector)
        let model = addSegment(to: episode, start: 30, end: 40, source: .model)
        let annotation = Annotation(start: 10, end: 20, kind: "not_an_ad")
        annotation.episode = episode
        if !episode.annotations.contains(where: { $0 === annotation }) {
            episode.annotations.append(annotation)
        }

        let line = try XCTUnwrap(AnnotationExport.build(episodes: [episode]).data(using: .utf8))
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: line) as? [String: Any])
        let predictions = try XCTUnwrap(payload["predictions"] as? [[String: Any]])
        XCTAssertEqual(predictions.count, 2)
        XCTAssertEqual(predictions[0]["start"] as? Double, detector.start)
        XCTAssertEqual(predictions[0]["source"] as? String, "detector")
        XCTAssertEqual(predictions[1]["start"] as? Double, model.start)
        XCTAssertEqual(predictions[1]["source"] as? String, "model")
    }

    func testReprocessingKeepsLastDurableRowsUntilReplacementCommits() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let container = try ModelContainer(
            for: Schema([
                Podcast.self, Episode.self, AdSegment.self,
                Chapter.self, Annotation.self
            ]), configurations: configuration)
        let context = ModelContext(container)
        let episode = makeEpisode()
        episode.transcriptJSON = try JSONEncoder().encode([
            TranscriptSegment(start: 0, end: 10, text: "ordinary transcript")
        ])
        context.insert(episode)
        let stale = AdSegment(start: 0, end: 10, source: .model)
        stale.episode = episode
        if !episode.adSegments.contains(where: { $0 === stale }) {
            episode.adSegments.append(stale)
        }
        context.insert(stale)
        try context.save()

        let pipeline = Pipeline(context: context)
        pipeline.reprocess(episode, from: .adDetection)

        let rows = try context.fetch(FetchDescriptor<AdSegment>())
        XCTAssertEqual(rows.filter { $0.source == .model }.count, 1)
    }

    func testReanalysisCannotRestoreAnAdjustedBoundary() throws {
        let container = try ModelContainer(for: Schema([Podcast.self, Episode.self, AdSegment.self,
            Chapter.self, Annotation.self]), configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let context = ModelContext(container)
        let episode = makeEpisode(); context.insert(episode)
        let segment = addSegment(to: episode, start: 10, end: 30, source: .model)
        context.insert(segment)
        let correction = AdBoundaryCorrection(segment: segment, episode: episode, start: 15, end: 25)
        context.insert(correction.annotation); correction.apply(); try context.save()
        try EpisodeRepository(context: context).replaceDetectionResults(episode,
            segments: [.init(start: 10, end: 30, evidence: [], source: .model),
                       .init(start: 50, end: 70, evidence: [], source: .model)],
            policyVersion: "test", modelVersion: "test", buildIdentity: "test")
        let active = episode.activeAdSegments.sorted { $0.start < $1.start }
        XCTAssertEqual(active.map(\.start), [15, 50])
        XCTAssertEqual(active.map(\.end), [25, 70])
    }

    private func makeEpisode() -> Episode {
        Episode(
            guid: UUID().uuidString,
            title: "Test episode",
            pubDate: .now,
            duration: 120,
            enclosureURL: "https://example.com/audio.mp3")
    }

    @discardableResult
    private func addSegment(
        to episode: Episode,
        start: Double,
        end: Double,
        source: SegmentSource
    ) -> AdSegment {
        let segment = AdSegment(start: start, end: end, source: source)
        segment.episode = episode
        if !episode.adSegments.contains(where: { $0 === segment }) {
            episode.adSegments.append(segment)
        }
        return segment
    }
}
