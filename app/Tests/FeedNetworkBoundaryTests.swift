import XCTest
import SwiftData
@testable import ListenArc

@MainActor
final class FeedNetworkBoundaryTests: XCTestCase {
    private nonisolated(unsafe) var containers: [ModelContainer] = []

    nonisolated override func tearDown() {
        containers = []
        super.tearDown()
    }

    func testDiscoveryDistinguishesEmptyMalformedUnavailableAndHTTPFailure() async throws {
        XCTAssertEqual(
            try PodcastSearch.parse(Data(#"{"resultCount":0,"results":[]}"#.utf8)),
            [])
        XCTAssertThrowsError(try PodcastSearch.parse(Data("{".utf8))) {
            XCTAssertEqual(
                $0 as? PodcastDiscoveryError, .malformedResponse)
        }

        let session = makeSession()
        defer { session.invalidateAndCancel() }

        FeedBoundaryURLProtocolStub.set(.failure(URLError(.notConnectedToInternet)))
        do {
            _ = try await PodcastSearch.search("offline", session: session)
            XCTFail("Expected unavailable discovery")
        } catch {
            XCTAssertEqual(error as? PodcastDiscoveryError, .unavailable)
        }

        FeedBoundaryURLProtocolStub.set(.response(status: 503, data: Data()))
        do {
            _ = try await PodcastSearch.search("busy", session: session)
            XCTFail("Expected HTTP discovery failure")
        } catch {
            XCTAssertEqual(error as? PodcastDiscoveryError, .httpStatus(503))
        }
    }

    func testFeedRetrievalDistinguishesMalformedFromValidEmptyAndAllowsHTTP() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }

        FeedBoundaryURLProtocolStub.set(.response(
            status: 200,
            data: Data("<rss><channel><title>Empty Show</title></channel></rss>".utf8)))
        let empty = try await FeedService.fetch(
            "http://publisher.example/feed.xml",
            validators: FeedValidators(),
            session: session)
        guard case .modified(let parsed, _) = empty else {
            return XCTFail("Expected a valid empty feed")
        }
        XCTAssertEqual(parsed.title, "Empty Show")
        XCTAssertTrue(parsed.items.isEmpty)
        XCTAssertEqual(
            FeedBoundaryURLProtocolStub.lastRequest()?.url?.scheme, "http")

        FeedBoundaryURLProtocolStub.set(.response(
            status: 200, data: Data("<html><body>not RSS</body></html>".utf8)))
        do {
            _ = try await FeedService.fetch(
                "https://publisher.example/not-a-feed",
                validators: FeedValidators(),
                session: session)
            XCTFail("Expected malformed feed failure")
        } catch {
            XCTAssertEqual(error as? FeedServiceError, .invalidFeed)
        }
    }

    func testRSSFixtureCoversNestedTextCDATAURLsDatesAndDurations() throws {
        let xml = """
        <rss><channel>
          <title>Example <strong>Nested</strong> Show</title>
          <description><![CDATA[<p>Text &amp; CDATA</p>]]></description>
          <itunes:image href="/images/show.jpg" />
          <item>
            <guid>episode-one</guid>
            <title>Episode <em>One</em></title>
            <description><![CDATA[<p>Nested <b>summary</b></p>]]></description>
            <pubDate>2026-09-01T19:00:00.500Z</pubDate>
            <itunes:duration>1:02:03</itunes:duration>
            <enclosure url="../audio/one.mp3" length="123" type="audio/mpeg" />
          </item>
          <item>
            <guid>episode-one</guid>
            <title>Duplicate publisher row</title>
            <pubDate>Tue, 1 Sep 2026 12:00:00 -0700</pubDate>
            <itunes:duration>02:03</itunes:duration>
            <enclosure url="duplicate.mp3" type="audio/mpeg" />
          </item>
          <item>
            <guid>episode-two</guid>
            <title>Invalid optional fields</title>
            <itunes:duration>1:not-a-number:03</itunes:duration>
            <itunes:image href="javascript:alert(1)" />
            <enclosure url="//cdn.example.test/two.mp3" type="audio/mpeg" />
          </item>
          <item>
            <guid>invalid-url</guid>
            <enclosure url="file:///tmp/not-network.mp3" type="audio/mpeg" />
          </item>
          <item>
            <guid>not-audio</guid>
            <enclosure url="video.mp4" type="video/mp4" />
          </item>
        </channel></rss>
        """
        let baseURL = try XCTUnwrap(
            URL(string: "http://feeds.example.test/shows/feed.xml"))
        let feed = try XCTUnwrap(
            FeedParser.parse(Data(xml.utf8), baseURL: baseURL))

        XCTAssertEqual(feed.title, "Example Nested Show")
        XCTAssertEqual(feed.summary, "Text & CDATA")
        XCTAssertEqual(
            feed.artworkURL, "http://feeds.example.test/images/show.jpg")
        XCTAssertEqual(feed.items.map(\.guid), [
            "episode-one", "episode-one", "episode-two"
        ])
        XCTAssertEqual(feed.items[0].title, "Episode One")
        XCTAssertEqual(feed.items[0].subtitle, "Nested summary")
        XCTAssertEqual(feed.items[0].duration, 3_723)
        XCTAssertEqual(feed.items[0].enclosureLength, 123)
        XCTAssertEqual(
            feed.items[0].enclosureURL,
            "http://feeds.example.test/audio/one.mp3")
        XCTAssertEqual(feed.items[1].duration, 123)
        XCTAssertEqual(
            feed.items[1].enclosureURL,
            "http://feeds.example.test/shows/duplicate.mp3")
        XCTAssertEqual(feed.items[2].duration, 0)
        XCTAssertNil(feed.items[2].artworkURL)
        XCTAssertEqual(
            feed.items[2].enclosureURL, "http://cdn.example.test/two.mp3")

        let expectedDate = try XCTUnwrap(
            ISO8601DateFormatter().date(from: "2026-09-01T19:00:00Z"))
        XCTAssertEqual(
            feed.items[0].pubDate.timeIntervalSince1970,
            expectedDate.timeIntervalSince1970 + 0.5,
            accuracy: 0.001)
        XCTAssertEqual(
            feed.items[1].pubDate.timeIntervalSince1970,
            expectedDate.timeIntervalSince1970,
            accuracy: 0.001)
    }

    func testFeedMergeOwnsDuplicateSuppression() throws {
        let context = try makeContext()
        let duplicate = ParsedItem(
            guid: "same-guid", title: "First", pubDate: .now,
            duration: 30, enclosureURL: "https://example.test/first.mp3")
        let parsed = ParsedFeed(
            title: "Duplicates", items: [duplicate, duplicate])

        let podcast = try addPodcast(
            feed: "https://example.test/feed", parsed: parsed, context: context)

        XCTAssertEqual(podcast.episodes.count, 1)
        XCTAssertEqual(try context.fetchCount(Episode.self), 1)
    }

    func testRefreshTaskGroupHonorsConcurrencyBound() async throws {
        let context = try makeContext()
        let podcasts = (0..<8).map {
            Podcast(
                feedURL: "https://example.test/\($0)", title: "Show \($0)")
        }
        let probe = RefreshProbe()

        await FeedRefresh.refreshAll(
            podcasts,
            context: context,
            concurrencyLimit: 3,
            fetch: { _, _ in
                try await probe.failAfterDelay(.milliseconds(10))
            })

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.started, podcasts.count)
        XCTAssertEqual(snapshot.maximumInFlight, 3)
        XCTAssertEqual(snapshot.inFlight, 0)
    }

    func testRefreshCancellationStopsAdmissionAndCancelsChildren() async throws {
        let context = try makeContext()
        let podcasts = (0..<20).map {
            Podcast(
                feedURL: "https://example.test/\($0)", title: "Show \($0)")
        }
        let probe = RefreshProbe()
        let refresh = Task { @MainActor in
            await FeedRefresh.refreshAll(
                podcasts,
                context: context,
                concurrencyLimit: 2,
                fetch: { _, _ in
                    try await probe.failAfterDelay(.seconds(30))
                })
        }

        for _ in 0..<1_000 {
            if await probe.snapshot().started == 2 { break }
            await Task.yield()
        }
        let admitted = await probe.snapshot()
        XCTAssertEqual(admitted.started, 2)
        refresh.cancel()
        await refresh.value

        let snapshot = await probe.snapshot()
        XCTAssertEqual(snapshot.started, 2)
        XCTAssertEqual(snapshot.cancelled, 2)
        XCTAssertEqual(snapshot.inFlight, 0)
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FeedBoundaryURLProtocolStub.self]
        return URLSession(configuration: configuration)
    }

    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(
            for: Schema([
                Podcast.self, Episode.self, AdSegment.self,
                Chapter.self, Annotation.self
            ]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        containers.append(container)
        return container.mainContext
    }
}

private enum RefreshProbeError: Error {
    case expected
}

private actor RefreshProbe {
    private var started = 0
    private var inFlight = 0
    private var maximumInFlight = 0
    private var cancelled = 0

    func failAfterDelay(_ delay: Duration) async throws -> FeedFetchResult {
        started += 1
        inFlight += 1
        maximumInFlight = max(maximumInFlight, inFlight)
        do {
            try await Task.sleep(for: delay)
            inFlight -= 1
            throw RefreshProbeError.expected
        } catch is CancellationError {
            inFlight -= 1
            cancelled += 1
            throw CancellationError()
        }
    }

    func snapshot() -> (
        started: Int, inFlight: Int, maximumInFlight: Int, cancelled: Int
    ) {
        (started, inFlight, maximumInFlight, cancelled)
    }
}

private final class FeedBoundaryURLProtocolStub: URLProtocol, @unchecked Sendable {
    enum Reply: @unchecked Sendable {
        case response(status: Int, data: Data)
        case failure(Error)
    }

    nonisolated(unsafe) private static var reply: Reply = .response(
        status: 200, data: Data())
    nonisolated(unsafe) private static var capturedRequest: URLRequest?
    private static let lock = NSLock()

    static func set(_ value: Reply) {
        lock.lock()
        reply = value
        capturedRequest = nil
        lock.unlock()
    }

    static func lastRequest() -> URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return capturedRequest
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let reply: Reply
        Self.lock.lock()
        Self.capturedRequest = request
        reply = Self.reply
        Self.lock.unlock()

        switch reply {
        case .response(let status, let data):
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: nil)!
            client?.urlProtocol(
                self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() { }
}

private extension ModelContext {
    func fetchCount<T: PersistentModel>(_ type: T.Type) throws -> Int {
        try fetchCount(FetchDescriptor<T>())
    }
}
