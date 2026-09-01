import Foundation
import XCTest
@testable import ListenArc

final class AdDetectorTests: XCTestCase {
    func testPrecomputedEvidenceProducesIdenticalBlocks() throws {
        let payload = try XCTUnwrap(SampleData.load(size: .large))
        let signals = AdDetector.signals(for: payload.segments)
        XCTAssertEqual(
            AdDetector.detect(payload.segments),
            AdDetector.detect(payload.segments, signals: signals))
    }

    func testDuplicateMetadataTermsAreCompiledOnceWithoutTrapping() {
        let segments = [line(0, 8, "Acme keeps your data safe.")]
        let signals = AdDetector.signals(
            for: segments, metadataTerms: ["Acme", " acme ", "ACME"])

        XCTAssertEqual(signals.count, 1)
        XCTAssertEqual(signals[0].metadata, ["acme", "acme", "acme"])
    }

    func testGoToJailHasNoAdSignalOrBlock() {
        let text = "You could go to jail for that."
        let signal = AdDetector.evidence(text)

        XCTAssertFalse(signal.hard)
        XCTAssertTrue(signal.ctas.isEmpty)
        XCTAssertTrue(signal.actionCtas.isEmpty)
        XCTAssertTrue(signal.urls.isEmpty)
        XCTAssertTrue(AdDetector.detect([line(100, 112, text)]).isEmpty)
    }

    func testRepeatedBareURLsDoNotSeedBlock() {
        let segments = [
            line(100, 104, "example.com"),
            line(104, 108, "Read the article at example.com."),
            line(108, 112, "example.com")
        ]

        XCTAssertTrue(AdDetector.detect(segments).isEmpty)
        XCTAssertTrue(AdDetector.evidence(segments[0].text).urls.count > 0)
        XCTAssertFalse(AdDetector.evidence(segments[0].text).anchor)
    }

    func testPatreonAndSelfPromotionDoNotSeedBlock() {
        let segments = [
            line(100, 104, "Support our show on Patreon."),
            line(104, 109, "Subscribe to our podcast at example.com.")
        ]

        XCTAssertTrue(AdDetector.detect(segments).isEmpty)
        let signal = AdDetector.evidence(segments[0].text)
        XCTAssertTrue(signal.ctas.isEmpty)
        XCTAssertTrue(signal.actionCtas.isEmpty)
        XCTAssertTrue(signal.urls.isEmpty)
    }

    func testExplicitSponsorAndActionCTAProduceBlock() {
        let blocks = AdDetector.detect([
            line(10, 14, "This message comes from Acme."),
            line(14, 20, "Acme keeps your data safe."),
            line(20, 25, "Visit acme.com for details.")
        ])

        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].startLine, 0)
        XCTAssertEqual(blocks[0].endLine, 2)
        XCTAssertEqual(blocks[0].startSec, 10)
        XCTAssertEqual(blocks[0].endSec, 25)
        XCTAssertEqual(blocks[0].openerHits, 1)
        XCTAssertEqual(blocks[0].ctaHits, 1)
        XCTAssertTrue(blocks[0].evidence.contains("acme.com"))
    }

    func testCounterfactualSponsorIsVetoed() {
        let text = "That would be sponsored by Acme."
        let signal = AdDetector.evidence(text)

        XCTAssertFalse(signal.hard)
        XCTAssertTrue(AdDetector.detect([line(20, 35, text)]).isEmpty)
    }

    func testExplicitOpenerSplitAcrossAdjacentLines() {
        let blocks = AdDetector.detect([
            line(100, 104, "This episode is"),
            line(104, 112, "sponsored by Acme. Visit acme.com.")
        ])

        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].startLine, 0)
        XCTAssertEqual(blocks[0].endLine, 1)
        XCTAssertEqual(blocks[0].startSec, 100)
        XCTAssertEqual(blocks[0].endSec, 112)
        XCTAssertGreaterThan(blocks[0].openerHits, 0)
    }

    func testASRDcomActionAtEdgeFormsCandidate() {
        let blocks = AdDetector.detect([
            line(0, 4, "The offer is ready."),
            line(4, 9, "Visit example dcom slash offer."),
            line(9, 15, "Terms and conditions apply."),
            line(15, 40, "Back to the show.")
        ])

        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].startLine, 0)
        XCTAssertEqual(blocks[0].endLine, 2)
        XCTAssertEqual(blocks[0].startSec, 0)
        XCTAssertEqual(blocks[0].endSec, 15)
        XCTAssertEqual(blocks[0].ctaHits, 2)
        XCTAssertTrue(blocks[0].evidence.contains("terms and conditions apply"))
    }

    func testGenericOffersAndCommercialCopyDoNotSeedContent() {
        XCTAssertTrue(AdDetector.detect([
            line(0, 6, "The article quotes use code and free shipping."),
            line(6, 12, "Those phrases are examples from the filing.")
        ]).isEmpty)

        XCTAssertTrue(AdDetector.detect([
            line(0, 6, "The dessert was so good, so good, so good."),
            line(6, 12, "She called the plan an incredible policy solution.")
        ]).isEmpty)
    }

    func testSparseEditorialURLDoesNotExtendExplicitSpot() {
        let blocks = AdDetector.detect([
            line(0, 10, "This episode is sponsored by Acme."),
            line(10, 20, "Now we return to the investigation."),
            line(100, 110, "The court filing appears on example.com.")
        ])

        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].startSec, 0)
        XCTAssertEqual(blocks[0].endSec, 10)
    }

    private func line(_ start: Double, _ end: Double, _ text: String) -> TranscriptSegment {
        TranscriptSegment(start: start, end: end, text: text)
    }
}
