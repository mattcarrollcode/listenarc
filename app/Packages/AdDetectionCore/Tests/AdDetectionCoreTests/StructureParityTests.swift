import AdDetectionCore
import Foundation
import XCTest

/// The Swift structure-model path against `structure_model.fixtures`, which
/// ran the Python code the grade used: Gemma's tokenizer, the 4K windows and
/// word owners, the chapter decoder and the ad decoder.
final class StructureParityTests: XCTestCase {
    struct Fixture: Decodable {
        struct TokenizerCase: Decodable { let text: String; let ids: [Int32]; let offsets: [[Int]] }
        struct Word: Decodable { let text: String; let start: Double; let end: Double; let id: String }
        struct Chapter: Decodable { let first: Int; let type: String }
        struct Span: Decodable { let start: Double; let end: Double }
        struct Episode: Decodable {
            let episodeID: String
            let text: String
            let words: [Word]
            let charSpans: [[Int]]
            let tokenIDs: [Int32]
            let windowStarts: [Int]
            let owner: [[Int]]
            let typeProbabilities: [[Double]]
            let startProbabilities: [Double]
            let chapters: [Chapter]
            let ads: [Span]
            enum CodingKeys: String, CodingKey {
                case episodeID = "episode_id", text, words, charSpans = "char_spans", tokenIDs = "token_ids"
                case windowStarts = "window_starts", owner, typeProbabilities = "type_probabilities"
                case startProbabilities = "start_probabilities", chapters, ads
            }
        }
        let tokenizer: [TokenizerCase]
        let episodes: [Episode]
    }

    static let resources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "ListenArc/Resources/StructureModel")

    static let tokenizer = Result {
        try GemmaTokenizer(vocabularyURL: resources.appending(path: "vocabulary.json"),
                           mergesURL: resources.appending(path: "merges.bin"))
    }

    func load() throws -> (Fixture, StructureConfig, GemmaTokenizer) {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "Fixtures/structure-parity.json")
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let config = try JSONDecoder().decode(StructureConfig.self,
            from: Data(contentsOf: Self.resources.appending(path: "structure-config.json")))
        try config.validate()
        return (fixture, config, try Self.tokenizer.get())
    }

    func testTokenizerMatchesPython() throws {
        let (fixture, _, tokenizer) = try load()
        for testCase in fixture.tokenizer {
            let tokens = tokenizer.tokenize(testCase.text)
            XCTAssertEqual(tokens.map(\.id), testCase.ids, testCase.text.prefix(40).description)
            XCTAssertEqual(tokens.map { [$0.start, $0.end] }, testCase.offsets, testCase.text.prefix(40).description)
        }
    }

    func testWindowsChaptersAndAdsMatchPython() throws {
        let (fixture, config, tokenizer) = try load()
        XCTAssertEqual(fixture.episodes.count, 2)
        for episode in fixture.episodes {
            let words = zip(episode.words, episode.charSpans).enumerated().map { index, pair in
                ModernBERTWord(text: pair.0.text, start: pair.0.start, end: pair.0.end, charStart: pair.1[0],
                               charEnd: pair.1[1], wordID: pair.0.id, segmentIndex: index)
            }
            let plan = try StructurePlan(text: episode.text, words: words, tokenizer: tokenizer,
                                         length: config.window.length, overlap: config.window.overlap)
            XCTAssertEqual(plan.tokens.map(\.id), episode.tokenIDs, episode.episodeID)
            XCTAssertEqual(plan.windows.map(\.start), episode.windowStarts, episode.episodeID)
            XCTAssertEqual(plan.owner.map { [$0.window, $0.local] }, episode.owner, episode.episodeID)

            let chapters = StructureInference.chapters(
                times: words.map(\.start), types: episode.typeProbabilities, starts: episode.startProbabilities,
                threshold: config.chapters.startThreshold, tolerance: config.chapters.toleranceSeconds)
            XCTAssertEqual(chapters.map(\.first), episode.chapters.map(\.first), episode.episodeID)
            XCTAssertEqual(chapters.map(\.kind.name), episode.chapters.map(\.type), episode.episodeID)

            let evidence = StructureInference.adEvidence(types: episode.typeProbabilities,
                                                         starts: episode.startProbabilities, clip: config.ads.logitClip)
            let ads = try SemiMarkovAdDecoder.decode(words: words, evidence: evidence, config: config.ads.decoder,
                                                     prior: config.ads.durationPrior)
            XCTAssertEqual(ads.map { [$0.start, $0.end] }, episode.ads.map { [$0.start, $0.end] }, episode.episodeID)
        }
    }
}
