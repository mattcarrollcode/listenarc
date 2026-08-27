import Foundation
import XCTest
@testable import ListenArc

final class AdEngineTests: XCTestCase {
    func testExactCounterfactualIsVetoedAndRecorded() {
        let lines = [line(0, 2, "That would be sponsored by XYZ")]
        let result = AdEngine.detect(
            transcript: lines,
            episodeDuration: 100,
            lexical: [lexical(0, 2)],
            modelProbabilities: nil,
            policy: policy())

        XCTAssertTrue(AdRules.counterfactualVeto(
            lines,
            markers: policy().rules.counterfactualMarkers,
            ifWereWindowCharacters: policy().rules.counterfactualWindowCharacters))
        XCTAssertTrue(result.blocks.isEmpty)
        XCTAssertEqual(result.rejected.first?.reason, "rule:counterfactualVeto")
        XCTAssertEqual(result.trace.first?.reasons, ["rule:counterfactualVeto"])
    }

    func testCounterfactualContextOnThePrecedingTranscriptLineIsVetoed() {
        let lines = [
            line(0, 2, "That would be"),
            line(2, 15, "sponsored by XYZ")
        ]
        let result = AdEngine.detect(
            transcript: lines,
            episodeDuration: 100,
            lexical: [AdDetector.Block(
                startLine: 1, endLine: 1, startSec: 2, endSec: 15,
                openerHits: 1, ctaHits: 0, commercialHits: 0,
                evidence: ["sponsored by"])],
            modelProbabilities: nil,
            policy: policy())

        XCTAssertTrue(result.blocks.isEmpty)
        XCTAssertEqual(result.rejected.first?.reason, "rule:counterfactualVeto")
        // The context row is rule-only and must not leak into attribution.
        XCTAssertEqual(result.trace.first?.lineEvidence.map(\.lineIndex), [1])
    }

    func testPrecedingRowDoesNotLeakIntoOtherRules() {
        let lines = [
            line(0, 5, "What is sponsored by Acme?"),
            line(5, 13, "This episode is sponsored by XYZ."),
            line(13, 21, "XYZ makes useful products.")
        ]
        let result = AdEngine.detect(
            transcript: lines,
            episodeDuration: 100,
            lexical: [AdDetector.Block(
                startLine: 1, endLine: 2, startSec: 5, endSec: 21,
                openerHits: 1, ctaHits: 0, commercialHits: 0,
                evidence: ["sponsored by"])],
            modelProbabilities: nil,
            policy: policy())

        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertFalse(result.trace[0].reasons.contains("rule:interrogativeVeto"))
        XCTAssertEqual(result.trace[0].lineEvidence.map(\.lineIndex), [1, 2])
    }

    func testOrdinaryOpenerWithCTASurvivesLexicalUnion() {
        let lines = [
            line(10, 18, "This episode is sponsored by XYZ."),
            line(18, 26, "Visit xyz.com to learn more.")
        ]
        let result = AdEngine.detect(
            transcript: lines,
            episodeDuration: 100,
            lexical: [lexical(10, 26)],
            modelProbabilities: [0.01, 0.01],
            policy: policy())

        XCTAssertFalse(AdRules.counterfactualVeto(
            lines,
            markers: policy().rules.counterfactualMarkers,
            ifWereWindowCharacters: policy().rules.counterfactualWindowCharacters))
        XCTAssertFalse(AdRules.interrogativeVeto(
            lines, leads: policy().rules.interrogativeLeads))
        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertEqual(result.blocks[0].source, .detector)
        XCTAssertEqual(result.blocks[0].start, 10)
        XCTAssertEqual(result.blocks[0].end, 26)
        XCTAssertTrue(result.blocks[0].evidence.contains("prior:pre-roll"))
        XCTAssertTrue(result.blocks[0].evidence.contains("lexical:opener-survival"))
    }

    func testLexicalCandidateSurvivesScoreGateWithoutAnOpener() {
        let lines = [
            line(300, 305, "Use the code below for a special offer."),
            line(305, 310, "The details are in the show notes.")
        ]
        let result = AdEngine.detect(
            transcript: lines,
            episodeDuration: 1_000,
            lexical: [AdDetector.Block(
                startLine: 0, endLine: 1, startSec: 300, endSec: 310,
                openerHits: 0, ctaHits: 2, commercialHits: 0,
                evidence: ["promo code", "terms apply"])],
            modelProbabilities: nil,
            policy: policy())

        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertEqual(result.blocks[0].source, .detector)
        XCTAssertTrue(result.blocks[0].evidence.contains("lexical:union-survival"))
    }

    func testCandidateAtTranscriptBoundaryUsesOnlyThePositiveOverlapRow() {
        let lines = [
            line(0, 10, "content immediately before the break"),
            line(10, 25, "content immediately after the break")
        ]
        let result = AdEngine.detect(
            transcript: lines,
            episodeDuration: 1_000,
            lexical: [AdDetector.Block(
                startLine: 1, endLine: 1, startSec: 10, endSec: 25,
                openerHits: 1, ctaHits: 1, commercialHits: 0,
                evidence: ["sponsored by", "visit example.com"])],
            modelProbabilities: nil,
            policy: policy())

        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertEqual(result.blocks[0].lineRange, 1...1)
        XCTAssertEqual(result.trace[0].lineEvidence.map(\.lineIndex), [1])
    }

    func testInterrogativeOpenerIsVetoedWithoutCTA() {
        let lines = [line(20, 35, "What is sponsored by XYZ?")]
        let result = AdEngine.detect(
            transcript: lines,
            episodeDuration: 100,
            lexical: [lexical(20, 35)],
            modelProbabilities: nil,
            policy: policy())

        XCTAssertTrue(AdRules.interrogativeVeto(
            lines, leads: policy().rules.interrogativeLeads))
        XCTAssertEqual(result.rejected.first?.reason, "rule:interrogativeVeto")
    }

    func testLongSingleLineNeedsOpenerAndCTA() {
        let lines = [line(300, 315, "This episode is sponsored by XYZ.")]
        let result = AdEngine.detect(
            transcript: lines,
            episodeDuration: 1_000,
            lexical: [lexical(300, 315)],
            modelProbabilities: nil,
            policy: policy())

        XCTAssertTrue(result.blocks.isEmpty)
        XCTAssertEqual(result.rejected.first?.reason, "gate:singleLine")
    }

    func testAbsoluteFloorRejectsEdgeFragmentDespiteOpener() {
        let lines = [line(0, 2, "This episode is sponsored by XYZ.")]
        let result = AdEngine.detect(
            transcript: lines,
            episodeDuration: 1_000,
            lexical: [lexical(0, 2)],
            modelProbabilities: nil,
            policy: policy())

        XCTAssertTrue(result.blocks.isEmpty)
        XCTAssertEqual(result.rejected.first?.reason, "gate:absoluteDuration")
    }

    func testPositionPriorMakesEquivalentMidEpisodeBlockScoreLower() {
        let early = [line(30, 38, "ordinary words here"),
                     line(38, 46, "ordinary words there")]
        let late = [line(1_500, 1_508, "ordinary words here"),
                    line(1_508, 1_516, "ordinary words there")]
        let earlyResult = AdEngine.detect(
            transcript: early, episodeDuration: 3_000, lexical: [],
            modelProbabilities: [0.99, 0.99], policy: policy())
        let lateResult = AdEngine.detect(
            transcript: late, episodeDuration: 3_000, lexical: [],
            modelProbabilities: [0.99, 0.99], policy: policy())

        XCTAssertEqual(earlyResult.blocks.count, 1)
        XCTAssertEqual(lateResult.blocks.count, 1)
        XCTAssertTrue(earlyResult.trace[0].score > lateResult.trace[0].score)
        XCTAssertEqual(earlyResult.trace[0].lineEvidence[0].position, "pre-roll")
        XCTAssertEqual(lateResult.trace[0].lineEvidence[0].position, "mid-roll")
    }

    func testHysteresisStartsAtEnterAndStaysAtStayThreshold() {
        let lines = (0..<8).map { index in
            line(Double(index * 5), Double(index * 5 + 5), "neutral line \(index)")
        }
        let result = AdEngine.detect(
            transcript: lines, episodeDuration: 100, lexical: [],
            modelProbabilities: [0.97, 0.60, 0.10, 0.10, 0.10, 0.10, 0.97, 0.10],
            policy: policy())

        // The first run is a two-line candidate. The second is one line and
        // is rejected by the hard single-line sanity rule.
        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertEqual(result.blocks[0].start, 0)
        XCTAssertEqual(result.blocks[0].end, 10)
        XCTAssertEqual(result.rejected.count, 1)
        XCTAssertEqual(result.rejected[0].reason, "gate:singleLine")
    }

    func testSemiMarkovDurationModelHoldsThroughLowProbabilityDip() {
        let lines = (0..<6).map { index in
            line(Double(index * 5), Double(index * 5 + 5), "neutral line \(index)")
        }
        let decode = AdEnginePolicy.Decode(
            mode: .semiCRF,
            enterThreshold: 0.96,
            stayThreshold: 0.50,
            mergeGapLines: 3,
            maxSegmentLines: 250,
            enterAdCost: 2.5,
            leaveAdCost: 2.5,
            durationBinsSeconds: [4, 8, 15, 25, 40, 60],
            durationLogMass: [-5.15, -3.90, -3.07, -3.20, -1.97, -2.01])
        let result = AdEngine.detect(
            transcript: lines, episodeDuration: 100, lexical: [],
            modelProbabilities: [0.99, 0.40, 0.40, 0.99, 0.99, 0.10],
            policy: policy(decode: decode))

        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertEqual(result.blocks[0].start, 0)
        XCTAssertEqual(result.blocks[0].end, 30)
        XCTAssertTrue(result.blocks[0].evidence.contains("decode:semiCRF"))
        XCTAssertTrue(result.blocks[0].evidence.contains("duration-bin:4"))
    }

    func testSemiMarkovContinuationKeepsAnAdContiguousPastLineCap() {
        let lines = (0..<6).map { index in
            line(Double(index * 5), Double(index * 5 + 5), "sponsor line \(index)")
        }
        let decode = AdEnginePolicy.Decode(
            mode: .semiCRF,
            enterThreshold: 0.96,
            stayThreshold: 0.50,
            mergeGapLines: 0,
            maxSegmentLines: 2,
            enterAdCost: 2.5,
            leaveAdCost: 2.5,
            durationBinsSeconds: [4, 8, 15],
            durationLogMass: [-5.15, -3.90, -3.07])
        let result = AdEngine.detect(
            transcript: lines, episodeDuration: 100, lexical: [],
            modelProbabilities: Array(repeating: 0.99, count: lines.count),
            policy: policy(decode: decode))

        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertEqual(result.blocks[0].start, 0)
        XCTAssertEqual(result.blocks[0].end, 30)
    }

    func testModelOnlyEmissionSwitchAndUncalibratedOverride() {
        let lines = [line(200, 208, "neutral line one"),
                     line(208, 216, "neutral line two")]
        let hidden = AdEngine.detect(
            transcript: lines, episodeDuration: 1_000, lexical: [],
            modelProbabilities: [0.99, 0.99], policy: policy(),
            modelIsCalibrated: true, emitModelOnly: false)
        XCTAssertTrue(hidden.blocks.isEmpty)
        XCTAssertEqual(hidden.rejected.first?.reason, "policy:modelOnlyDisabled")

        let uncalibrated = AdEngine.detect(
            transcript: lines, episodeDuration: 1_000, lexical: [],
            modelProbabilities: [0.99, 0.99], policy: policy(),
            modelIsCalibrated: false, emitModelOnly: false)
        XCTAssertTrue(uncalibrated.blocks.isEmpty)
        XCTAssertEqual(uncalibrated.rejected.first?.reason,
                       "policy:uncalibratedModelShadow")
    }

    func testUncalibratedModelCannotExtendAnActiveLexicalBlock() {
        let lines = [
            line(0, 10, "content before the lexical block"),
            line(10, 18, "This episode is sponsored by XYZ."),
            line(18, 26, "Visit xyz.com to learn more."),
            line(26, 36, "content after the lexical block")
        ]
        let lexicalBlock = AdDetector.Block(
            startLine: 1, endLine: 2, startSec: 10, endSec: 26,
            openerHits: 1, ctaHits: 1, commercialHits: 0,
            evidence: ["sponsored by", "visit xyz.com"])
        let result = AdEngine.detect(
            transcript: lines,
            episodeDuration: 100,
            lexical: [lexicalBlock],
            modelProbabilities: [0.99, 0.99, 0.99, 0.99],
            policy: policy(),
            modelIsCalibrated: false,
            emitModelOnly: true)

        XCTAssertEqual(result.blocks.count, 1)
        XCTAssertEqual(result.blocks[0].start, 10)
        XCTAssertEqual(result.blocks[0].end, 26)
        XCTAssertTrue(result.rejected.contains {
            $0.reason == "policy:uncalibratedModelShadow"
        })
    }

    func testSelfPromotionDemotesAndEntityRepetitionConfirms() {
        let selfPromo = [line(200, 208, "Support the show on Patreon."),
                         line(208, 216, "Patreon helps us make this podcast.")]
        XCTAssertTrue(AdRules.selfPromoDemote(
            selfPromo,
            phrases: policy().rules.selfPromotionPhrases,
            actionWords: policy().rules.selfPromotionActionWords))

        let entityLines = [line(200, 208, "Ploopy is easy to use."),
                           line(208, 216, "Ploopy keeps your files safe."),
                           line(216, 224, "Try Ploopy today.")]
        XCTAssertTrue(AdRules.entityRepetitionConfirm(
            entityLines,
            minimumRepetitions: policy().rules.entityRepetitionMinimum,
            stopwords: Set(policy().brandStopwords),
            minimumTokenLength: policy().rules.entityMinimumTokenLength))
        let result = AdEngine.detect(
            transcript: entityLines, episodeDuration: 1_000, lexical: [],
            modelProbabilities: [0.99, 0.99, 0.99], policy: policy())
        XCTAssertTrue(result.trace[0].reasons.contains("rule:entityRepetitionConfirm"))
        XCTAssertTrue(result.trace[0].lineEvidence.dropFirst().contains {
            $0.persistentEntityCount > 0
        })
    }

    func testThreeLongRangeSignalsArePresentInTrace() {
        let lines = [
            line(20, 30, "This episode is sponsored by Ploopy."),
            line(30, 40, "Ploopy keeps your work moving."),
            line(40, 50, "Ploopy is ready whenever you are."),
            line(50, 60, "Visit ploopy.com to learn more.")
        ]
        let result = AdEngine.detect(
            transcript: lines, episodeDuration: 1_000, lexical: [],
            modelProbabilities: [0.99, 0.99, 0.99, 0.99], policy: policy())
        let trace = result.trace[0]
        XCTAssertTrue(trace.lineEvidence.contains { $0.secondsSinceLastOpener == 0 })
        XCTAssertTrue(trace.lineEvidence.dropFirst().contains {
            $0.persistentEntityCount > 0
        })
        XCTAssertTrue(trace.lineEvidence.contains { $0.secondsToNearestCTA == 0 })
        XCTAssertTrue(result.blocks[0].evidence.contains("feature:opener-recency"))
        XCTAssertTrue(result.blocks[0].evidence.contains("feature:entity-persistence"))
        XCTAssertTrue(result.blocks[0].evidence.contains("feature:cta-proximity"))
    }

    func testPolicyResourceCanBeDecodedAndValidated() throws {
        let bundles = [Bundle.main, Bundle(for: Self.self)] + Bundle.allBundles + Bundle.allFrameworks
        let url = try XCTUnwrap(bundles.compactMap {
            $0.url(forResource: "engine-policy", withExtension: "json")
        }.first)
        let policy = try AdEnginePolicy.load(from: url)
        XCTAssertEqual(policy.policyVersion, "engine-v1")
        XCTAssertEqual(policy.absoluteMinBlockSeconds, 4)
        XCTAssertEqual(policy.decode.mode, .semiCRF)
        XCTAssertEqual(policy.rules.entityRepetitionMinimum, 3)
    }

    func testPolicyStorePrefersAnImportedValidatedPolicy() async throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "listenarc-engine-policy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let imported = policy(version: "imported-test")
        try JSONEncoder().encode(imported).write(to: url, options: .atomic)
        let store = AdEnginePolicyStore(importedURL: url, bundle: Bundle(for: Self.self))

        let loaded = try await store.load()
        XCTAssertEqual(loaded.policyVersion, "imported-test")
    }

    func testPolicyStoreInvalidatesCacheWhenImportedFileChanges() async throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "listenarc-engine-policy-cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        try JSONEncoder().encode(policy(version: "cache-one"))
            .write(to: url, options: .atomic)
        let store = AdEnginePolicyStore(importedURL: url, bundle: Bundle(for: Self.self))
        let first = try await store.load()
        XCTAssertEqual(first.policyVersion, "cache-one")

        try JSONEncoder().encode(policy(version: "cache-two"))
            .write(to: url, options: .atomic)
        try FileManager.default.setAttributes(
            [.modificationDate: Date.now.addingTimeInterval(2)],
            ofItemAtPath: url.path)
        let second = try await store.load()
        XCTAssertEqual(second.policyVersion, "cache-two")
    }

    func testPolicyStoreRejectsAnInvalidImportedPolicyInsteadOfFallingBack() async throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "listenarc-engine-invalid-policy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let invalidDecode = AdEnginePolicy.Decode(
            mode: .hysteresis,
            durationBinsSeconds: [4, 8],
            durationLogMass: [0.0])
        let data = try JSONEncoder().encode(
            policy(version: "invalid-test", decode: invalidDecode))
        try data.write(to: url, options: .atomic)

        let store = AdEnginePolicyStore(importedURL: url, bundle: Bundle(for: Self.self))
        do {
            _ = try await store.load()
            XCTAssertTrue(false, "an invalid imported policy must fail closed")
        } catch let error as AdEnginePolicyError {
            // Expected: imported policy errors must not silently select a
            // different bundled policy.
            XCTAssertEqual(error, .invalidValues)
        } catch {
            XCTAssertTrue(false, "unexpected policy-store error: \(error)")
        }
    }

    private func policy(
        version: String = "test",
        decode: AdEnginePolicy.Decode = .init(mode: .hysteresis)
    ) -> AdEnginePolicy {
        AdEnginePolicy(
            policyVersion: version,
            minBlockSeconds: 8,
            minBlockSecondsAtEdge: 6,
            absoluteMinBlockSeconds: 4,
            singleLine: .init(minSeconds: 12, requireOpenerAndCTA: true),
            mergeGapSeconds: 1,
            acceptLogOdds: 1,
            prior: .init(),
            evidence: .init(),
            decode: decode,
            rules: .init(
                counterfactualMarkers: [
                    "would be", "would have been", "could be", "imagine", "hypothetically",
                    "let's say", "suppose", "if ... were"
                ],
                counterfactualWindowCharacters: 180,
                interrogativeLeads: ["is this", "are you", "who", "what"],
                selfPromotionPhrases: [
                    "patreon", "our merch", "our merchandise", "subscribe to the show",
                    "subscribe to this show", "subscribe to our show", "subscribe to the podcast",
                    "subscribe to this podcast", "listen to our podcast", "support the show",
                    "support our show", "support this show"
                ],
                selfPromotionActionWords: ["subscribe", "support", "follow", "listen"]),
            modelCandidateProbabilityFloor: 0.5,
            modelOnly: .init(emit: true, emitWhenUncalibrated: false),
            longRange: .init(),
            brandStopwords: ["the", "a", "an", "is", "to", "our", "this", "show", "podcast"])
    }

    private func line(_ start: Double, _ end: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(start: start, end: end, text: text)
    }

    private func lexical(_ start: Double, _ end: Double) -> AdDetector.Block {
        AdDetector.Block(startLine: 0, endLine: 0, startSec: start, endSec: end,
                         openerHits: 1, ctaHits: 0, commercialHits: 0,
                         evidence: ["sponsored by"])
    }
}
