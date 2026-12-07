import Foundation
import XCTest
@testable import ListenArc

/// The model was trained on corpus transcripts whose words keep their
/// leading space; the app's transcriber trims it. Both must give the model
/// the same text, or its types flatten (no ads found, chapters everywhere).
final class ModelTranscriptTests: XCTestCase {
    private func segment(_ words: [String]) -> TranscriptSegment {
        TranscriptSegment(start: 0, end: Double(words.count), text: words.joined(),
                          words: words.enumerated().map {
                              TranscriptWord(start: Double($0.offset), end: Double($0.offset) + 0.5,
                                             text: $0.element, confidence: nil)
                          })
    }

    func testTrimmedWordsReadLikeTheTrainingCorpus() throws {
        let app = try ModelTranscript.build([segment(["Sponsored", "by"]), segment(["Legal", "Zoom."])])
        let corpus = try ModelTranscript.build([segment(["Sponsored", " by"]), segment([" Legal", " Zoom."])])
        XCTAssertEqual(app.text, "Sponsored  by  Legal  Zoom.")
        XCTAssertEqual(app.text, corpus.text)
        XCTAssertEqual(app.words.map(\.charStart), corpus.words.map(\.charStart))
    }
}
