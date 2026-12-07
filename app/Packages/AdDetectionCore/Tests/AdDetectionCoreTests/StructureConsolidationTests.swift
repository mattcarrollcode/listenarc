@testable import AdDetectionCore
import XCTest

/// The chapters the app keeps: the model's own follow its labels and come
/// out several minutes apart at most.
final class StructureConsolidationTests: XCTestCase {
    /// One word every 10 s; a chapter starts at word `first`.
    private func chapter(_ first: Int, _ last: Int, _ kind: ChapterKind) -> StructureChapter {
        StructureChapter(first: first, last: last, start: Double(first * 10), kind: kind)
    }

    func testRunsOfOneTypeMergeButAdsStayPerSponsor() {
        let chapters = [chapter(0, 2, .ad), chapter(3, 5, .ad), chapter(6, 29, .content),
                        chapter(30, 32, .outro), chapter(33, 35, .outro)]
        let times = (0..<36).map { Double($0 * 10) }
        let result = StructureInference.consolidate(chapters, times: times, starts: times.map { _ in 0.9 },
                                                    duration: 360, minimumContent: 60)
        XCTAssertEqual(result.map(\.kind), [.ad, .ad, .content, .outro])
        XCTAssertEqual(result.last, chapter(30, 35, .outro))
    }

    func testContentKeepsTheStrongestBoundariesAtTheMinimumLength() {
        // Content starts every 60 s from 0 to 540; the run ends at 600.
        let chapters = (0..<10).map { chapter($0 * 6, $0 * 6 + 5, .content) }
        let times = (0..<60).map { Double($0 * 10) }
        var starts = [Double](repeating: 0, count: 60)
        for (word, value) in [6: 0.85, 18: 0.99, 24: 0.95, 36: 0.9, 42: 0.98] { starts[word] = value }
        let result = StructureInference.consolidate(chapters, times: times, starts: starts,
                                                    duration: 600, minimumContent: 150)
        // 180 (0.99) and 420 (0.98) fit; 240, 360 and 60 would leave a chapter under 150 s.
        XCTAssertEqual(result.map(\.start), [0, 180, 420])
        XCTAssertEqual(result.map(\.last), [17, 41, 59])
    }
}
