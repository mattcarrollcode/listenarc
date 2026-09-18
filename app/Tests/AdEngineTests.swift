import enum AdDetectionCore.AdSpanDecoder
import Foundation
import XCTest
@testable import ListenArc

final class AdEngineTests: XCTestCase {
    func testBundledBoundaryBetaHasSeparateExperimentalPolicyAndWeights() throws {
        let bundle = Bundle.main
        let configURL = try XCTUnwrap(bundle.url(forResource: "admodel-beta-config", withExtension: "json"))
        let config = try JSONDecoder().decode(AdModelConfig.self, from: Data(contentsOf: configURL))
        let policy = try AdEnginePolicy.load(from: XCTUnwrap(bundle.url(forResource: "admodel-beta-policy", withExtension: "json")))
        XCTAssertEqual(config.schemaVersion, 5)
        XCTAssertTrue(config.experimental)
        XCTAssertFalse(config.gatePassed)
        XCTAssertEqual(policy.policyVersion, config.modelVersion)
        XCTAssertEqual(policy.decode.mode, .span)
        XCTAssertEqual(policy.decode.enterThreshold, 0.8)
        XCTAssertEqual(policy.decode.stayThreshold, 0.35)
        XCTAssertFalse(policy.passthrough)
        XCTAssertNotNil(bundle.url(forResource: "AdClassifierBeta", withExtension: "mlmodelc"))
        XCTAssertNotNil(bundle.url(forResource: "AdEpisodeBeta", withExtension: "mlmodelc"))
        XCTAssertNotNil(bundle.url(forResource: "AdClassifier", withExtension: "mlmodelc"))
        XCTAssertNotNil(config.startCalibration)
        XCTAssertNotNil(config.endCalibration)
        XCTAssertNil(config.verifierModelSHA256)
        try policy.validate()
    }

    func testPreparationPassesCalibratedBoundaryScoresToSharedDecoder() async {
        let lines = [line(0, 5, "Ordinary conversation"), line(5, 10, "Another sentence"),
                     line(10, 15, "More conversation")]
        var span = AdSpanDecoder.Policy(); span.shortSpanSeconds = 0
        let candidate = policy(decode: .init(mode: .span, enterThreshold: 0.9, stayThreshold: 0.5, span: span))
        let result = await Pipeline.runDetection(transcript: lines, episodeDuration: 15,
            modelProbabilities: [0.6, 0.99, 0.6], policy: candidate, modelIsCalibrated: true,
            emitModelOnly: true, showTitle: nil,
            trainedBoundaries: .init(starts: [0, 1, 0], ends: [0, 1, 0]))
        XCTAssertEqual(result.result.blocks.map { [$0.start, $0.end] }, [[5, 10]])
    }

    func testMalformedSpanScoresStillAllowLexicalFallback() {
        let lines = [line(0, 20, "This episode is sponsored by Acme.")]
        let result = AdEngine.detect(transcript: lines, episodeDuration: 20,
            lexical: [lexical(0, 20)], modelProbabilities: [.nan],
            policy: policy(decode: .init(mode: .span)))
        XCTAssertEqual(result.blocks.map { [$0.start, $0.end] }, [[0, 20]])
    }

    func testExactCounterfactualIsVetoedAndRecorded() {
        let lines = [line(0, 2, "That would be sponsored by XYZ")]
        let result = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        let earlyResult = AdEngine.audit(
            transcript: early, episodeDuration: 3_000, lexical: [],
            modelProbabilities: [0.99, 0.99], policy: policy())
        let lateResult = AdEngine.audit(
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
            let start = Double(index * 5)
            return line(start, start + 5, "neutral line \(index)")
        }
        let result = AdEngine.audit(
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
            let start = Double(index * 5)
            return line(start, start + 5, "neutral line \(index)")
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
        let result = AdEngine.audit(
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
            let start = Double(index * 5)
            return line(start, start + 5, "sponsor line \(index)")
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
        let result = AdEngine.audit(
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
        let hidden = AdEngine.audit(
            transcript: lines, episodeDuration: 1_000, lexical: [],
            modelProbabilities: [0.99, 0.99], policy: policy(),
            modelIsCalibrated: true, emitModelOnly: false)
        XCTAssertTrue(hidden.blocks.isEmpty)
        XCTAssertEqual(hidden.rejected.first?.reason, "policy:modelOnlyDisabled")

        let uncalibrated = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        let result = AdEngine.audit(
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
        XCTAssertFalse(policy.policyVersion.isEmpty)
        // The shipped policy tags everything the detector and the model find.
        // The gated values below are retained so a policy import can turn
        // filtering back on without also having to restate them.
        XCTAssertTrue(policy.passthrough)
        XCTAssertEqual(policy.absoluteMinBlockSeconds, 4)
        XCTAssertEqual(policy.decode.mode, .semiCRF)
        XCTAssertEqual(policy.rules.entityRepetitionMinimum, 3)
    }

    func testPolicyStorePrefersAnImportedValidatedPolicy() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "listenarc-engine-policy-\(UUID().uuidString)")
        let url = directory.appending(path: "engine-policy.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        let imported = policy(version: "imported-test")
        try makeStructurallyCompleteRelease(at: directory, policy: imported)
        let store = AdEnginePolicyStore(importedURL: url, bundle: Bundle(for: Self.self))

        let loaded = try await store.load()
        XCTAssertEqual(loaded.policyVersion, "imported-test")
    }

    func testPolicyStoreDoesNotMixAStandaloneImportedPolicyWithBundle() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "listenarc-stray-policy-\(UUID().uuidString)")
        let url = directory.appending(path: "engine-policy.json")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(policy(version: "stray-import"))
            .write(to: url, options: .atomic)

        let store = AdEnginePolicyStore(
            importedURL: url, bundle: Bundle(for: Self.self))
        let loaded = try await store.load()
        XCTAssertNotEqual(loaded.policyVersion, "stray-import")
    }

    func testPolicyStoreInvalidatesCacheWhenImportedFileChanges() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "listenarc-engine-policy-cache-\(UUID().uuidString)")
        let url = directory.appending(path: "engine-policy.json")
        defer { try? FileManager.default.removeItem(at: directory) }

        try makeStructurallyCompleteRelease(
            at: directory, policy: policy(version: "cache-one"))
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

    func testPolicyStoreFallsBackAsAUnitFromInvalidImportedPolicy() async throws {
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
        let loaded = try await store.load()
        XCTAssertNotEqual(loaded.policyVersion, "invalid-test")
    }

    private func makeStructurallyCompleteRelease(
        at directory: URL, policy: AdEnginePolicy
    ) throws {
        let manager = FileManager.default
        try manager.createDirectory(
            at: directory.appending(path: "AdClassifier.mlpackage"),
            withIntermediateDirectories: true)
        try manager.createDirectory(
            at: directory.appending(path: "tokenizer"),
            withIntermediateDirectories: true)
        try Data("test-model".utf8).write(
            to: directory.appending(path: "AdClassifier.mlpackage/weights.bin"))
        try Data(#"{"schemaVersion":2,"modelVersion":"test","experimental":true,"gatePassed":false,"failedCriteria":[],"windowTokens":512,"strideTokens":256}"#.utf8)
            .write(to: directory.appending(path: "config.json"))
        try Data("[PAD]\n[UNK]\n".utf8).write(
            to: directory.appending(path: "tokenizer/vocab.txt"))
        try JSONEncoder().encode(policy).write(
            to: directory.appending(path: "engine-policy.json"), options: .atomic)
    }

    // MARK: - Pass-through

    /// Every gate that the gated policy applies must stop applying, and the
    /// rejection reason must not merely change — the block has to be emitted.
    func testPassthroughEmitsBlocksEveryGateWouldHaveRejected() {
        let cases: [(name: String, lines: [TranscriptSegment], lexical: [AdDetector.Block])] = [
            ("counterfactual",
             [line(0, 20, "That would be sponsored by XYZ")],
             [AdDetector.Block(startLine: 0, endLine: 0, startSec: 0, endSec: 20,
                               openerHits: 1, ctaHits: 0, commercialHits: 0,
                               evidence: ["sponsored by"])]),
            ("interrogative",
             [line(0, 20, "Is this sponsored by XYZ?")],
             [AdDetector.Block(startLine: 0, endLine: 0, startSec: 0, endSec: 20,
                               openerHits: 1, ctaHits: 0, commercialHits: 0,
                               evidence: ["sponsored by"])]),
            ("absoluteDuration",
             [line(0, 1, "This episode is sponsored by XYZ.")],
             [AdDetector.Block(startLine: 0, endLine: 0, startSec: 0, endSec: 1,
                               openerHits: 1, ctaHits: 0, commercialHits: 0,
                               evidence: ["sponsored by"])]),
            ("singleLine",
             [line(0, 6, "This episode is sponsored by XYZ.")],
             [AdDetector.Block(startLine: 0, endLine: 0, startSec: 0, endSec: 6,
                               openerHits: 1, ctaHits: 0, commercialHits: 0,
                               evidence: ["sponsored by"])])
        ]

        for testCase in cases {
            let gated = AdEngine.audit(
                transcript: testCase.lines, episodeDuration: 100,
                lexical: testCase.lexical, modelProbabilities: nil,
                policy: policy())
            XCTAssertTrue(gated.blocks.isEmpty,
                          "\(testCase.name): expected the gated policy to reject this")

            let open = AdEngine.audit(
                transcript: testCase.lines, episodeDuration: 100,
                lexical: testCase.lexical, modelProbabilities: nil,
                policy: policy(passthrough: true))
            XCTAssertEqual(open.blocks.count, 1, "\(testCase.name): not tagged")
            XCTAssertTrue(open.rejected.isEmpty, "\(testCase.name): still rejected")
            XCTAssertEqual(open.blocks.first?.source, .detector)
            XCTAssertTrue(open.trace.first?.reasons.contains("policy:passthrough") ?? false)
        }
    }

    /// A short model-only run is dropped by the safety floor the gated engine
    /// calls non-negotiable, so it is the clearest proof the floors are gone.
    func testPassthroughTagsAShortModelOnlyRunTheDurationFloorWouldReject() {
        let lines = [
            line(0, 5, "ordinary content line"),
            line(5, 7, "buy this now"),
            line(7, 12, "ordinary content line")
        ]
        let probabilities = [0.1, 0.99, 0.1]
        let decode = AdEnginePolicy.Decode(mode: .hysteresis, enterThreshold: 0.88)

        let gated = AdEngine.audit(
            transcript: lines, episodeDuration: 600, lexical: [],
            modelProbabilities: probabilities, policy: policy(decode: decode))
        XCTAssertTrue(gated.blocks.isEmpty)
        XCTAssertEqual(gated.rejected.first?.reason, "gate:absoluteDuration")

        let open = AdEngine.audit(
            transcript: lines, episodeDuration: 600, lexical: [],
            modelProbabilities: probabilities,
            policy: policy(decode: decode, passthrough: true))
        XCTAssertEqual(open.blocks.count, 1)
        XCTAssertTrue(open.rejected.isEmpty)
        XCTAssertEqual(open.blocks.first?.source, .model)
        XCTAssertEqual(open.blocks.first?.start, 5)
        XCTAssertEqual(open.blocks.first?.end, 7)
    }

    /// Pass-through bypasses the model decoder entirely, so the decode mode
    /// stops mattering: a line at or above the operating point is tagged at
    /// face value whichever decoder the policy names.
    func testPassthroughIgnoresTheDecodeMode() {
        let lines = (0..<8).map { index in
            let start = Double(index * 5)
            return line(start, start + 5, "ordinary content line")
        }
        let probabilities = [0.0, 0.0, 0.95, 0.95, 0.0, 0.0, 0.0, 0.0]

        func blocks(_ mode: AdEnginePolicy.Decode.Mode) -> [AdEngineResult.Block] {
            AdEngine.audit(
                transcript: lines, episodeDuration: 600, lexical: [],
                modelProbabilities: probabilities,
                policy: policy(decode: .init(mode: mode, enterThreshold: 0.88),
                               passthrough: true)).blocks
        }

        XCTAssertEqual(blocks(.semiCRF), blocks(.hysteresis))
        XCTAssertEqual(blocks(.semiCRF).count, 1)
        XCTAssertEqual(blocks(.semiCRF).first?.start, 10)
        XCTAssertEqual(blocks(.semiCRF).first?.end, 20)
    }

    /// The user's "Skip model-detected ads" setting is a preference, not an
    /// engine gate, so pass-through must keep honouring it.
    func testPassthroughStillHonoursTheModelOnlySetting() {
        let lines = (0..<4).map { index in
            let start = Double(index * 5)
            return line(start, start + 5, "ordinary content line")
        }
        let result = AdEngine.audit(
            transcript: lines, episodeDuration: 600, lexical: [],
            modelProbabilities: [0.1, 0.99, 0.99, 0.1],
            policy: policy(decode: .init(mode: .hysteresis, enterThreshold: 0.88),
                           passthrough: true),
            emitModelOnly: false)

        XCTAssertTrue(result.blocks.isEmpty)
        XCTAssertEqual(result.rejected.first?.reason, "policy:modelOnlyDisabled")
    }

    /// An uncalibrated release is a release-contract property, not a gate.
    func testPassthroughStillWithholdsAnUncalibratedModel() {
        let lines = (0..<4).map { index in
            let start = Double(index * 5)
            return line(start, start + 5, "ordinary content line")
        }
        let result = AdEngine.audit(
            transcript: lines, episodeDuration: 600, lexical: [],
            modelProbabilities: [0.1, 0.99, 0.99, 0.1],
            policy: policy(decode: .init(mode: .hysteresis, enterThreshold: 0.88),
                           passthrough: true),
            modelIsCalibrated: false)

        XCTAssertTrue(result.blocks.isEmpty)
    }

    /// Absence must mean "gated" so an older or imported policy cannot pick up
    /// pass-through behaviour by omission.
    func testPolicyWithoutThePassthroughKeyStaysGated() throws {
        let encoded = try JSONEncoder().encode(policy(version: "no-key"))
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        object.removeValue(forKey: "passthrough")
        let decoded = try JSONDecoder().decode(
            AdEnginePolicy.self,
            from: JSONSerialization.data(withJSONObject: object))
        XCTAssertFalse(decoded.passthrough)
    }

    private func policy(
        version: String = "test",
        decode: AdEnginePolicy.Decode = .init(mode: .hysteresis),
        passthrough: Bool = false
    ) -> AdEnginePolicy {
        AdEnginePolicy(
            policyVersion: version,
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
            modelOnly: .init(emit: true),
            longRange: .init(),
            brandStopwords: ["the", "a", "an", "is", "to", "our", "this", "show", "podcast"],
            passthrough: passthrough)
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
