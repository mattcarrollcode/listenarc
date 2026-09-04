import Foundation
import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class AdFusionTests: XCTestCase {
    func testUnionMergesWithinOneSecondAndTagsLexicalContribution() {
        let result = AdFusion.union(
            lexical: [AdFusion.Interval(start: 10, end: 20)],
            model: [
                AdFusion.Interval(start: 21, end: 25),
                AdFusion.Interval(start: 40, end: 50)
            ])

        XCTAssertEqual(result, [
            AdFusion.Block(start: 10, end: 25, includesLexical: true),
            AdFusion.Block(start: 40, end: 50, includesLexical: false)
        ])
    }

    func testEveryRandomLexicalIntervalIsContainedInExactlyOneFusedBlock() {
        var generator = SplitMix64(seed: 0x4D495632)

        for _ in 0..<2_000 {
            let lexical = randomIntervals(using: &generator)
            let model = randomIntervals(using: &generator)
            let fused = AdFusion.union(lexical: lexical, model: model)

            for interval in lexical {
                let containing = fused.filter {
                    $0.start <= interval.start && $0.end >= interval.end
                }
                XCTAssertEqual(
                    containing.count,
                    1,
                    "lexical interval \(interval) was not preserved exactly once in \(fused)")
                if let block = containing.first {
                    XCTAssertTrue(block.includesLexical)
                }
            }
        }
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
        let suite = "AdFusionTests.\(UUID().uuidString)"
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
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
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

    private func randomIntervals(using generator: inout SplitMix64) -> [AdFusion.Interval] {
        let count = Int(generator.next() % 9)
        return (0..<count).map { _ in
            let start = Double(generator.next() % 240)
            let length = Double(generator.next() % 45)
            return AdFusion.Interval(start: start, end: start + length)
        }
    }
}

private struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        return value ^ (value >> 31)
    }
}
