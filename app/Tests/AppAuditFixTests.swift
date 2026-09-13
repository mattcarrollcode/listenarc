import Foundation
import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class AppAuditFixTests: XCTestCase {
    /// Sharing one regex pass between the detector and the engine is only safe
    /// because `Signal.withoutFollowingText` reconstructs the look-ahead-free
    /// view the engine used to compute for itself. `AdDetector` covers its own
    /// half; this covers the reconstruction, which is where a silent drift in
    /// fused output would actually come from.
    func testEngineFeaturesIgnoreTheDetectorLookAhead() throws {
        let payload = try XCTUnwrap(SampleData.load(size: .large))
        for (index, segment) in payload.segments.enumerated() {
            let following = index + 1 < payload.segments.count
                ? payload.segments[index + 1].text
                : ""
            let shared = AdDetector.evidence(segment.text, followingText: following)
            XCTAssertEqual(shared.withoutFollowingText,
                           AdDetector.evidence(segment.text),
                           "shared signal diverges from the engine's own view at line \(index)")
        }
    }

    /// The end-to-end form of the same invariant: passing precomputed signals
    /// into the engine must not move a single fused block.
    func testPrecomputedSignalsProduceIdenticalEngineBlocks() throws {
        let payload = try XCTUnwrap(SampleData.load(size: .large))
        let policy = try AdEnginePolicy.loadBundled()
        let lexical = AdDetector.detect(payload.segments)
        func blocks(signals: [AdDetector.Signal]?) -> [AdEngineResult.Block] {
            AdEngine.audit(
                transcript: payload.segments,
                episodeDuration: payload.durationSec,
                lexical: lexical,
                modelProbabilities: nil,
                policy: policy,
                modelIsCalibrated: false,
                emitModelOnly: false,
                showTitle: nil,
                signals: signals).blocks
        }
        XCTAssertEqual(blocks(signals: nil),
                       blocks(signals: AdDetector.signals(for: payload.segments)))
    }

    func testOperatingPointComesFromEnginePolicy() async throws {
        let policy = try AdEnginePolicy.loadBundled()
        let snapshot = try await AdModelStore.shared.detectionReleaseSnapshot()
        XCTAssertEqual(snapshot.policy.policyVersion, policy.policyVersion)
        XCTAssertEqual(snapshot.policy.decode.enterThreshold,
                       policy.decode.enterThreshold, accuracy: 0.000_001)
        XCTAssertGreaterThan(policy.decode.enterThreshold, 0)
        XCTAssertLessThan(policy.decode.enterThreshold, 1)
    }

    func testBundledResourcesContainNoDeveloperHomePaths() throws {
        let root = try XCTUnwrap(Bundle.main.resourceURL)
        let keys: Set<URLResourceKey> = [.isRegularFileKey]
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(at: root,
                                           includingPropertiesForKeys: Array(keys)))
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: keys).isRegularFile == true else { continue }
            guard ["json", "jsonl", "txt", "plist"].contains(url.pathExtension) else {
                continue
            }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            XCTAssertNil(data.range(of: Data("/Users/".utf8)),
                         "developer path leaked in \(url.lastPathComponent)")
        }
    }

    func testProvenanceNeverClaimsAnUnconsumedModel() {
        XCTAssertEqual(
            Pipeline.modelProvenanceVersion(
                rawVersion: "v3", probabilitiesConsumed: false),
            "model-none")
        XCTAssertEqual(
            Pipeline.modelProvenanceVersion(
                rawVersion: "v3", probabilitiesConsumed: true),
            "model-v3")
    }

    func testDetectionExecutorLeavesTheMainThread() async throws {
        let payload = try XCTUnwrap(SampleData.load(size: .large))
        let policy = try AdEnginePolicy.loadBundled()
        let started = ContinuousClock.now
        let output = await Pipeline.runDetection(
            transcript: payload.segments,
            episodeDuration: payload.durationSec,
            modelProbabilities: nil,
            policy: policy,
            modelIsCalibrated: false,
            emitModelOnly: false,
            showTitle: nil)
        let elapsed = started.duration(to: .now)
        XCTAssertFalse(output.ranOnMainThread)
        XCTAssertLessThan(elapsed, .seconds(3),
                          "pure detection regressed beyond the generous Debug-simulator budget")
        print("AUDIT DETECTION \(payload.segments.count) lines: \(elapsed)")
    }

    func testDownloadNamesHashTheCompleteGuidAndKeepExtension() throws {
        let first = try XCTUnwrap(URL(string: "https://example.com/a/episode.mp3"))
        let second = try XCTUnwrap(URL(string: "https://example.com/a-episode.mp3"))
        let firstName = BackgroundDownloader.fileName(
            for: "https://example.com/a/1", url: first)
        let secondName = BackgroundDownloader.fileName(
            for: "https://example.com/a-1", url: second)
        XCTAssertNotEqual(firstName, secondName)
        XCTAssertEqual(firstName.count, 68)
        XCTAssertTrue(firstName.hasSuffix(".mp3"))
    }

    func testBackgroundDefaultsMatchQueueAndBatteryContract() throws {
        let suiteName = "ListenArcTests.background-defaults.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        AppDefaults.register(defaults)
        XCTAssertTrue(defaults.bool(
            forKey: AppDefaults.autoPrepareQueuedEpisodesKey))
        // Off by default: requiring external power on top of the system's own
        // idle scheduling meant background preparation never ran for anyone
        // who does not charge overnight.
        XCTAssertFalse(defaults.bool(
            forKey: AppDefaults.prepareOnlyWhileChargingKey))
    }

    func testDefaultQueueConfigurationProducesPendingWork() throws {
        let defaults = UserDefaults.standard
        let key = AppDefaults.autoPrepareQueuedEpisodesKey
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) }
            else { defaults.removeObject(forKey: key) }
        }
        AppDefaults.register()

        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let episode = Episode(
            guid: "default-queue-pending", title: "Queued",
            pubDate: .now, duration: 60,
            enclosureURL: "https://example.com/queued.mp3")
        episode.addedToQueueAt = .now
        context.insert(episode)
        try context.save()

        XCTAssertEqual(BackgroundWork.pendingEpisodes(in: context).map(\.guid),
                       [episode.guid])
    }

    func testRefreshBudgetStopsAtCap() {
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(BackgroundRefreshPass.hasTimeRemaining(
            startedAt: start, now: start.addingTimeInterval(19.99)))
        XCTAssertFalse(BackgroundRefreshPass.hasTimeRemaining(
            startedAt: start, now: start.addingTimeInterval(20)))
    }

    func testRefreshCursorContinuesAfterLastAttempt() throws {
        let suiteName = "ListenArcTests.refresh-cursor.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let first = Podcast(feedURL: "https://example.com/1", title: "One")
        let second = Podcast(feedURL: "https://example.com/2", title: "Two")
        let third = Podcast(feedURL: "https://example.com/3", title: "Three")
        first.lastRefreshedAt = Date(timeIntervalSince1970: 1)
        second.lastRefreshedAt = Date(timeIntervalSince1970: 2)
        third.lastRefreshedAt = Date(timeIntervalSince1970: 3)

        BackgroundRefreshPass.markAttempt(first, defaults: defaults)
        XCTAssertEqual(
            BackgroundRefreshPass.ordered(
                [third, first, second], defaults: defaults).map(\.feedURL),
            [second.feedURL, third.feedURL, first.feedURL])
    }

    func testConditionalFeedFetchHandles304WithoutParsing() async throws {
        FeedURLProtocolStub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FeedURLProtocolStub.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let validators = FeedValidators(
            eTag: "\"feed-v1\"",
            lastModified: "Wed, 26 Aug 2026 18:00:00 GMT")
        let result = try await FeedService.fetch(
            "https://example.com/feed.xml", validators: validators,
            session: session)

        guard case .notModified(let returned) = result else {
            return XCTFail("Expected a 304 result")
        }
        XCTAssertEqual(returned, validators)
        let request = try XCTUnwrap(FeedURLProtocolStub.capturedRequest())
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"),
                       validators.eTag)
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Modified-Since"),
                       validators.lastModified)
    }

    /// The plist wildcard permits the concrete identifiers; it is not itself
    /// registrable, so what has to hold is that every slot the app can submit
    /// is covered by an entry.
    func testEveryContinuedSlotIsPermittedByTheInfoPlist() throws {
        let identifiers = try XCTUnwrap(
            Bundle.main.object(forInfoDictionaryKey:
                "BGTaskSchedulerPermittedIdentifiers") as? [String])
        for slot in BackgroundIdentifiers.continuedSlots {
            let permitted = identifiers.contains { entry in
                entry == slot || (entry.hasSuffix("*")
                                  && slot.hasPrefix(String(entry.dropLast())))
            }
            XCTAssertTrue(permitted, "\(slot) is not advertised in Info.plist")
        }
    }

    func testAppDelegateRegistersBackgroundHandlersDuringLaunch() {
        let delegate = AppDelegate()
        XCTAssertTrue(delegate.responds(to: #selector(
            AppDelegate.application(_:didFinishLaunchingWithOptions:))))
        XCTAssertTrue(BackgroundWork.launchHandlersRegistered)
    }
}

private final class FeedURLProtocolStub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) private static var request: URLRequest?
    private static let lock = NSLock()

    static func reset() {
        lock.lock()
        request = nil
        lock.unlock()
    }

    static func capturedRequest() -> URLRequest? {
        lock.lock()
        defer { lock.unlock() }
        return request
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.lock()
        Self.request = request
        Self.lock.unlock()
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 304, httpVersion: "HTTP/1.1",
            headerFields: nil)!
        client?.urlProtocol(self, didReceive: response,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { }
}
