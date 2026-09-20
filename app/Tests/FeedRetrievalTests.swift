import XCTest
#if canImport(ListenArc)
@testable import ListenArc
#else
@testable import ListenArcSharedHarness
#endif

@MainActor
final class FeedRetrievalTests: XCTestCase {
    func testRedirectedFeedResolvesRelativeLinksAtFinalDocumentURL() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let finalURL = try XCTUnwrap(URL(string: "https://cdn.example.test/shows/feed.xml"))
        FeedRetrievalURLProtocol.set(.response(status: 200, data: Data("""
            <rss><channel><title>Moved show</title>
            <itunes:image href="art/cover.jpg" />
            <item><guid>one</guid><title>Episode</title>
            <enclosure url="../audio/one.mp3" type="audio/mpeg" />
            <podcast:chapters url="chapters/one.json" type="application/json+chapters" />
            </item></channel></rss>
            """.utf8), url: finalURL))
        let result = try await FeedService.fetch("https://old.example.test/feed", validators: .init(), session: session)
        guard case .modified(let feed, _) = result else { return XCTFail("Expected feed") }
        XCTAssertEqual(feed.artworkURL, "https://cdn.example.test/shows/art/cover.jpg")
        XCTAssertEqual(feed.items.first?.enclosureURL, "https://cdn.example.test/audio/one.mp3")
        XCTAssertEqual(feed.items.first?.chaptersURL, "https://cdn.example.test/shows/chapters/one.json")
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FeedRetrievalURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class FeedRetrievalURLProtocol: URLProtocol, @unchecked Sendable {
    enum Reply { case response(status: Int, data: Data, url: URL) }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var reply: Reply?

    static func set(_ value: Reply) {
        lock.lock(); defer { lock.unlock() }
        reply = value
    }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let reply = Self.reply; Self.lock.unlock()
        guard case let .response(status, data, url) = reply,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
