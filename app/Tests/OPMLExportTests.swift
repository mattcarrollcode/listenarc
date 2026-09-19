import Foundation
import XCTest
@testable import ListenArc

final class OPMLExportTests: XCTestCase {
    func testExportRoundTripsUnicodeXMLCharactersAndFeedQuery() {
        let entry = OPMLSubscription(title: "Café 🎙 & <news> \"today\" 'yes'\nNext",
                                     feedURL: "https://example.com/feed?one=1&two=2")
        let data = OPMLExport.encode([entry])
        XCTAssertTrue(XMLParser(data: data).parse())
        XCTAssertEqual(OPMLParser.parse(data), [entry])
    }

    func testExportDeduplicatesSortsAndRemovesInvalidXMLControls() {
        let data = OPMLExport.encode([
            .init(title: "Zulu", feedURL: "https://example.com/z"),
            .init(title: "Alpha\u{1}", feedURL: "https://example.com/a"),
            .init(title: "Zulu", feedURL: " https://example.com/z ")])
        XCTAssertTrue(XMLParser(data: data).parse())
        XCTAssertEqual(OPMLParser.parse(data).map(\.title), ["Alpha", "Zulu"])
    }

    @MainActor
    func testOnlyFollowedShowsAreExported() {
        let followed = Podcast(feedURL: "https://example.com/followed", title: "Followed")
        let unfollowed = Podcast(feedURL: "https://example.com/preview", title: "Preview")
        unfollowed.isFollowed = false
        XCTAssertEqual(OPMLParser.parse(OPMLExport.data(for: [unfollowed, followed])),
                       [.init(title: "Followed", feedURL: followed.feedURL)])
    }

    func testEmptyExportIsValidXML() {
        let data = OPMLExport.encode([])
        XCTAssertTrue(XMLParser(data: data).parse())
        XCTAssertTrue(OPMLParser.parse(data).isEmpty)
    }
}
