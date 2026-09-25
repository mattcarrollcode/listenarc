import XCTest
@testable import AdDetectionCore

final class AdSpanDecoderTests: XCTestCase {
    func rows(_ count: Int, step: Double = 5) -> [TranscriptSegment] {
        (0..<count).map { .init(start: Double($0)*step, end: Double($0+1)*step, text: "Ordinary conversation.") }
    }
    func testExpandsBothEdgesAndStopsAtContent() {
        let result = AdSpanDecoder.detect(transcript: rows(7), probabilities: [0.01,0.6,0.7,0.99,0.65,0.55,0.01],
            lexical: [], enter: 0.9, stay: 0.5)
        XCTAssertEqual(result.blocks.map { [$0.start,$0.end] }, [[5,30]])
    }
    func testRejectsIsolatedSpikeButKeepsRealShortSponsorship() {
        let isolated = AdSpanDecoder.detect(transcript: rows(3), probabilities: [0.01,0.95,0.01],
            lexical: [], enter: 0.9, stay: 0.5, collectTrace: true)
        XCTAssertTrue(isolated.blocks.isEmpty)
        XCTAssertEqual(isolated.rejected.first?.reason, .shortSpan)
        var transcript = rows(3)
        transcript[1].text = "This episode is sponsored by Acme."
        let real = AdSpanDecoder.detect(transcript: transcript, probabilities: [0.01,0.95,0.01],
            lexical: [], enter: 0.9, stay: 0.5)
        XCTAssertEqual(real.blocks.map { [$0.start,$0.end] }, [[5,10]])
    }
    func testModernBERTModeDoesNotUseLegacyLexicalSignals() {
        var transcript = rows(3)
        transcript[1].text = "This episode is sponsored by Acme."
        let lexicalMode = AdSpanDecoder.detect(
            transcript: transcript, probabilities: [0.01, 0.95, 0.01],
            lexical: [], enter: 0.9, stay: 0.5)
        let modelOnly = AdSpanDecoder.detect(
            transcript: transcript, probabilities: [0.01, 0.95, 0.01],
            lexical: [], enter: 0.9, stay: 0.5, useLexicalHeuristics: false)
        XCTAssertFalse(lexicalMode.blocks.isEmpty)
        XCTAssertTrue(modelOnly.blocks.isEmpty)
    }
    func testContextualVerifierReceivesShortProposalsWithoutChangingDefaultPolicy() {
        let transcript = rows(3)
        let scores = [0.01, 0.95, 0.01]
        let ordinary = AdSpanDecoder.detect(transcript: transcript, probabilities: scores,
            lexical: [], enter: 0.9, stay: 0.5)
        XCTAssertTrue(ordinary.blocks.isEmpty)
        let deferred = AdSpanDecoder.detect(transcript: transcript, probabilities: scores,
            lexical: [], enter: 0.9, stay: 0.5, trained: .init(deferVerification: true))
        XCTAssertEqual(deferred.blocks.map { [$0.start, $0.end] }, [[5, 10]])
    }
    func testDoesNotBridgeContentOrUnobservedAudio() {
        var transcript = rows(6)
        transcript[3].start = 40; transcript[3].end = 45
        transcript[4].start = 45; transcript[4].end = 50
        transcript[5].start = 50; transcript[5].end = 55
        let result = AdSpanDecoder.detect(transcript: transcript,
            probabilities: [0.99,0.8,0.8,0.8,0.8,0.99], lexical: [], enter: 0.9, stay: 0.5)
        XCTAssertEqual(result.blocks.map { [$0.start,$0.end] }, [[0,15],[40,55]])
    }
    func testBridgeIsBoundedBySecondsNotRows() {
        var config = AdSpanDecoder.Policy(); config.shortSpanSeconds = 0
        let result = AdSpanDecoder.detect(transcript: rows(5, step: 1),
            probabilities: [0.6,0.3,0.99,0.3,0.6], lexical: [], enter: 0.9, stay: 0.5, policy: config)
        XCTAssertEqual(result.blocks.map { [$0.start,$0.end] }, [[0,5]])
        let long = AdSpanDecoder.detect(transcript: rows(5, step: 4),
            probabilities: [0.6,0.3,0.99,0.3,0.6], lexical: [], enter: 0.9, stay: 0.5, policy: config)
        XCTAssertEqual(long.blocks.map { [$0.start,$0.end] }, [[8,12]])
    }
    func testTrainedBoundariesAndVerifierApplyToLexicalProposals() {
        let transcript = rows(5)
        let lexical = [AdDetector.Block(startLine: 2, endLine: 2, startSec: 10,endSec:15, openerHits: 0, ctaHits: 0, commercialHits: 0, evidence: [])]
        let result = AdSpanDecoder.detect(transcript: transcript, probabilities: [0.6,0.6,0.99,0.6,0.6],
            lexical: lexical, enter:0.9, stay:0.5,
            trained:.init(starts:[0,0,1,0,0], ends:[0,0,1,0,0], verification:[0,0,0.9,0,0]))
        XCTAssertEqual(result.blocks.map { [$0.start,$0.end] }, [[10,15]])
        let rejected = AdSpanDecoder.detect(transcript: transcript, probabilities: [0.6,0.6,0.99,0.6,0.6],
            lexical: lexical, enter:0.9, stay:0.5, trained:.init(verification:[0.1,0.1,0.1,0.1,0.1]), collectTrace:true)
        XCTAssertTrue(rejected.blocks.isEmpty)
        XCTAssertEqual(rejected.rejected.first?.reason,.spanVerification)
    }
    func testInvalidScoresFailClosedAndEmptyModelStillAllowsLexical() {
        let transcript = rows(3)
        XCTAssertTrue(AdSpanDecoder.detect(transcript: transcript, probabilities:[0.9], lexical:[], enter:0.9, stay:0.5).blocks.isEmpty)
        XCTAssertTrue(AdSpanDecoder.detect(transcript: transcript, probabilities:[0.9,.nan,0.9], lexical:[], enter:0.9, stay:0.5).blocks.isEmpty)
    }
}
