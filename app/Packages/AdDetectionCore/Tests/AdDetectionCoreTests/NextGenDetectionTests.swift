import XCTest
@testable import AdDetectionCore

final class NextGenDetectionTests: XCTestCase {
    func testGappedIntervalAndBridgeConfidenceMatchPythonReference() {
        // Frozen from Python HSMMDecoder(implementation="reference"), using
        // synthetic evidence only. This is decoder parity, not quality evidence.
        let times = [(0.0, 3.0), (3.0, 6.0), (12.0, 15.0), (15.0, 18.0)]
        let units = times.enumerated().map { NextGenEvidenceUnit(index: $0.offset, start: $0.element.0,
                                                                 end: $0.element.1, text: "test") }
        let local = units.map { _ in NextGenLocalEvidence(adness: 0.99, paidness: 0.99, skipability: 0.99,
                                                          adStart: 0.9, adEnd: 0.9) }
        let temporal = units.map { _ in NextGenTemporalEvidence(adness: 0.99, paidness: 0.99,
            adStart: 0.9, adEnd: 0.9, bridge: 0.7, typeScores: ["unknown": 1], entityScores: [:], skipability: 0.99) }
        let result = NextGenHSMMDecoder.decode(units: units, local: local, temporal: temporal)
        XCTAssertEqual(result.skipSpans, [.init(start: 0, end: 18)])
        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertEqual(result.blocks.first?.id, "block-1-0")
        XCTAssertEqual(result.blocks.first?.bridgeUnits, [0, 1, 2, 3])
        XCTAssertEqual(result.blocks.first?.confidence ?? 0, 0.9915475113122172, accuracy: 1e-12)
        XCTAssertEqual(result.blocks.first?.skipConfidence ?? 0, 0.8279421719457013, accuracy: 1e-12)
        XCTAssertEqual(result.creatives.first?.type, .unknown)
    }

    func testDecoderCancellationStopsLongEpisodeWithoutCuts() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let units = (0..<1200).map { NextGenEvidenceUnit(index: $0, start: Double($0 * 3),
                                                           end: Double(($0 + 1) * 3), text: "ad") }
            return NextGenHSMMDecoder.decode(units: units,
                local: units.map { _ in .init(adness: 0.99, paidness: 0.99, skipability: 0.99) }, temporal: [])
        }
        let result = await task.value
        XCTAssertTrue(result.skipSpans.isEmpty)
        XCTAssertEqual(result.rejected, ["cancelled"])
    }

    func testCalibrationUsesShippedHeadMap() throws {
        let data = Data(#"{"method":"platt","slope":2,"intercept":-1}"#.utf8)
        let map = try JSONDecoder().decode(NextGenPlattMap.self, from: data)
        XCTAssertTrue(map.isValid)
        XCTAssertEqual(map.probability(logit: 0.5), 0.5, accuracy: 1e-9)
    }

    func testPartialCutRetainsWordsAndResidualCrossingTheCut() {
        let unit = NextGenEvidenceUnit(index: 0, start: 0, end: 3, text: "buy today",
            words: [NextGenWordTiming(text: "buy", start: 0, end: 1), NextGenWordTiming(text: "today", start: 1, end: 3)])
        let masked = NextGenPostCutVerifier.mask(units: [unit], spans: [AdInterval(start: 0, end: 1.5)])
        XCTAssertEqual(masked.count, 1)
        XCTAssertEqual(masked[0].start, 1.5)
        XCTAssertEqual(masked[0].text, "today")
        let residual = NextGenPostCutVerifier.residualCandidates([
            NextGenBlock(id: "ad", start: 0, end: 3, confidence: 0.95, skipConfidence: 0.95)],
            removing: [AdInterval(start: 0, end: 1.5)], threshold: 0.78)
        XCTAssertEqual(residual.first?.start, 1.5)
        XCTAssertEqual(residual.first?.end, 3)
    }

    func testPartialMaskInvalidatesOnlyClippedAudioAndKeepsSourceProvenance() {
        let units = [
            NextGenEvidenceUnit(index: 0, start: 0, end: 4, text: "buy today", sourceIndices: [7],
                words: [.init(text: "buy", start: 0, end: 2), .init(text: "today", start: 2, end: 4)],
                audio: ["missing": 0, "feature_version": 1, "rms": 0.7], audioFingerprint: [0.2, 0.8]),
            NextGenEvidenceUnit(index: 1, start: 4, end: 6, text: "content", sourceIndices: [8],
                audio: ["missing": 0, "feature_version": 1, "rms": 0.3], audioFingerprint: [0.5, 0.1])]
        let masked = NextGenPostCutVerifier.mask(units: units, spans: [.init(start: 1, end: 3)])
        XCTAssertEqual(masked.map(\.index), [0, 1, 2])
        XCTAssertEqual(masked.map(\.sourceIndices), [[7], [7], [8]])
        XCTAssertEqual(masked.map(\.text), ["buy", "today", "content"])
        for fragment in masked.prefix(2) {
            XCTAssertEqual(fragment.audio, ["missing": 1])
            XCTAssertEqual(fragment.audioFingerprint, [])
            XCTAssertEqual(fragment.quality["partial_audio_features"], 1)
        }
        XCTAssertEqual(masked[1].quality["virtual_context_start"], 1)
        XCTAssertEqual(masked[1].quality["virtual_context_end"], 2)
        XCTAssertEqual(masked[2].audio, units[1].audio)
        XCTAssertEqual(masked[2].audioFingerprint, units[1].audioFingerprint)
        XCTAssertNil(masked[2].quality["partial_audio_features"])
        XCTAssertTrue(NextGenPostCutVerifier.mask(units: units, spans: [.init(start: 0, end: 6)]).isEmpty)
    }

    func testDenseBuilderUsesActualWordBoundariesOnLongRows() {
        let times: [(Double, Double)] = [(0, 1), (1, 4), (4, 5), (5, 6), (6, 7), (7, 10)]
        let words = times.enumerated().map { index, value in
            TranscriptWordTiming(start: value.0, end: value.1, text: "w\(index)", confidence: 0.9)
        }
        let units = NextGenEvidenceBuilder.build([
            TranscriptSegment(start: 0, end: 10, text: "w0 w1 w2 w3 w4 w5", words: words)], duration: 10)
        XCTAssertEqual(units.map(\.start), [0, 4, 7])
        XCTAssertEqual(units.map(\.end), [4, 7, 10])
        XCTAssertTrue(units.allSatisfy { $0.quality["synthetic_word_timing"] == 0 })
    }

    func testLongAdDoesNotBecomeSingletonCreatives() {
        let units = (0..<60).map { i in NextGenEvidenceUnit(index: i, start: Double(i * 3), end: Double((i + 1) * 3), text: "ad") }
        let local = units.indices.map { i in NextGenLocalEvidence(adness: 0.98, paidness: 0.98, skipability: 0.98,
            adStart: i == 0 ? 0.95 : 0.05, adEnd: i == 59 ? 0.95 : 0.05) }
        let result = NextGenHSMMDecoder.decode(units: units, local: local, temporal: [])
        XCTAssertEqual(result.creatives.count, 1)
        XCTAssertEqual(result.skipSpans, [AdInterval(start: 0, end: 180)])
    }

    func testDenseBuilderKeepsShortDecisionUnitsAndSourceIdentity() {
        let rows = [
            TranscriptSegment(start: 0, end: 2, text: "hello world"),
            TranscriptSegment(start: 2, end: 17, text: "one two three four five six seven eight nine ten eleven twelve"),
        ]
        let units = NextGenEvidenceBuilder.build(rows, duration: 17)
        XCTAssertGreaterThan(units.count, 3)
        XCTAssertTrue(units.allSatisfy { $0.duration > 0 && $0.duration <= 5.0 })
        XCTAssertTrue(units.contains { $0.sourceIndices == [0] })
        XCTAssertTrue(units.contains { $0.sourceIndices == [1] })
    }

    func testDenseBuilderPreservesWordTimingAndAudioGaps() {
        let rows = [
            TranscriptSegment(
                start: 0, end: 2, text: "hello world",
                words: [
                    TranscriptWordTiming(start: 0, end: 0.9, text: "hello", confidence: 0.9),
                    TranscriptWordTiming(start: 0.9, end: 2, text: "world", confidence: 0.8),
                ]),
            TranscriptSegment(start: 9, end: 10, text: "after")
        ]
        let units = NextGenEvidenceBuilder.build(rows, duration: 12)
        XCTAssertTrue(units.contains { !$0.text.isEmpty && $0.words.count == 2 })
        XCTAssertTrue(units.contains { $0.text.isEmpty && $0.start >= 2 && $0.end <= 7 })
        XCTAssertTrue(zip(units, units.dropFirst()).allSatisfy { $0.end <= $1.start + 0.000001 })
    }

    func testHSMMUsesSeparateEvidenceAndReturnsStructuredBlock() {
        let units = (0..<7).map { index in
            NextGenEvidenceUnit(index: index, start: Double(index * 3), end: Double((index + 1) * 3), text: "unit \(index)")
        }
        let local = units.indices.map { index in
            NextGenLocalEvidence(
                adness: [0.08, 0.92, 0.80, 0.32, 0.84, 0.76, 0.08][index],
                paidness: index > 0 && index < 6 ? 0.85 : 0,
                skipability: index > 0 && index < 6 ? 0.85 : 0,
                adStart: [0.05, 0.92, 0.20, 0.10, 0.20, 0.20, 0.05][index],
                adEnd: [0.05, 0.20, 0.25, 0.10, 0.86, 0.84, 0.05][index],
                adType: .paidHostRead)
        }
        let temporal = units.indices.map { index in
            NextGenTemporalEvidence(adness: local[index].adness, paidness: local[index].paidness, adStart: local[index].adStart,
                                    adEnd: local[index].adEnd, bridge: index == 3 ? 0.92 : 0.05)
        }
        var policy = NextGenHSMMDecoder.Policy()
        policy.minimumSkipConfidence = 0
        let result = NextGenHSMMDecoder.decode(units: units, local: local, temporal: temporal, policy: policy)
        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertLessThanOrEqual(result.blocks[0].start, 3)
        XCTAssertGreaterThanOrEqual(result.blocks[0].end, 18)
    }

    func testHSMMLongEpisodeAdapterKeepsOriginalTimes() {
        let units = (0..<10).map { index in
            NextGenEvidenceUnit(index: index, start: Double(index * 3), end: Double((index + 1) * 3), text: "unit \(index)")
        }
        let local = units.indices.map { index in
            NextGenLocalEvidence(
                adness: [0.05, 0.05, 0.05, 0.90, 0.90, 0.90, 0.05, 0.05, 0.05, 0.05][index],
                paidness: index >= 3 && index <= 5 ? 0.9 : 0.1,
                skipability: index >= 3 && index <= 5 ? 0.9 : 0.1,
                adStart: index == 3 ? 0.9 : 0.1,
                adEnd: index == 5 ? 0.9 : 0.1,
                adType: .paidHostRead)
        }
        var policy = NextGenHSMMDecoder.Policy()
        policy.maximumDecodedUnits = 4
        policy.minimumSkipConfidence = 0
        let result = NextGenHSMMDecoder.decode(units: units, local: local, temporal: [], policy: policy)
        XCTAssertTrue(result.rejected.contains("long_episode_windowing"))
        XCTAssertTrue(result.blocks.allSatisfy { $0.start >= 0 && $0.end <= 30 && $0.start < $0.end })
    }

    func testMalformedEvidenceFailsClosed() {
        let result = NextGenHSMMDecoder.decode(
            units: [NextGenEvidenceUnit(index: 0, start: 0, end: 1, text: "x")],
            local: [], temporal: [])
        XCTAssertTrue(result.blocks.isEmpty)
        XCTAssertEqual(result.rejected, ["invalid_evidence_lengths"])
    }

    func testBoundaryRefinerUsesSeparateEdgeEvidence() {
        let units = (0..<6).map { index in
            NextGenEvidenceUnit(index: index, start: Double(index * 3), end: Double((index + 1) * 3), text: "unit \(index)")
        }
        let local = units.indices.map { index in
            NextGenLocalEvidence(
                adness: [0.05, 0.92, 0.84, 0.82, 0.78, 0.05][index],
                skipability: index == 1 ? 0.9 : 0.7,
                adStart: [0.05, 0.95, 0.20, 0.10, 0.10, 0.05][index],
                adEnd: [0.05, 0.10, 0.10, 0.20, 0.95, 0.05][index],
                adType: .paidHostRead)
        }
        let result = NextGenHSMMDecoder.decode(units: units, local: local, temporal: [])
        let unchanged = NextGenBoundaryRefiner.refine(units: units, local: local, temporal: [], result: result)
        XCTAssertEqual(unchanged.skipSpans, result.skipSpans)
        var policy = NextGenBoundaryRefiner.Policy()
        policy.enabled = true
        let refined = NextGenBoundaryRefiner.refine(units: units, local: local, temporal: [], result: result, policy: policy)
        XCTAssertEqual(refined.creatives.count, result.creatives.count)
        XCTAssertEqual(refined.blocks.count, result.blocks.count)
        XCTAssertTrue(refined.diagnostics["boundary_refiner"] == "deterministic-v1")
    }

    func testPostCutVerifierRepairsAResidualWithBoundedIterations() throws {
        final class Counter: @unchecked Sendable {
            var value = 0
        }
        let units = (0..<4).map { index in
            NextGenEvidenceUnit(index: index, start: Double(index * 3), end: Double((index + 1) * 3), text: "unit \(index)")
        }
        let local = units.map { _ in NextGenLocalEvidence(adness: 0.1) }
        let initial = NextGenDetectionResult(
            units: units, local: local, temporal: [], creatives: [], blocks: [], skipSpans: [], rejected: [])
        let counter = Counter()
        let output = NextGenPostCutVerifier.verify(initial: initial, maxIterations: 2) { masked in
            counter.value += 1
            guard counter.value == 1 else {
                return NextGenDetectionResult(units: masked, local: [], temporal: [], creatives: [], blocks: [], skipSpans: [], rejected: [])
            }
            let block = NextGenBlock(
                id: "residual", start: 3, end: 9, confidence: 0.95, skipConfidence: 0.95,
                creativeIDs: [], bridgeUnits: [], abstained: false)
            return NextGenDetectionResult(
                units: masked, local: local, temporal: [], creatives: [], blocks: [block],
                skipSpans: [AdInterval(start: 3, end: 9)], rejected: [])
        }
        XCTAssertEqual(counter.value, 2)
        XCTAssertEqual(output.report.repairedSpans.count, 1)
        XCTAssertTrue(output.result.skipSpans.contains { $0.start <= 3 && $0.end >= 9 })
    }
}
