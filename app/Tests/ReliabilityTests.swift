import Foundation
import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class ReliabilityTests: XCTestCase {
    private nonisolated(unsafe) var containers: [ModelContainer] = []

    nonisolated override func tearDown() {
        containers = []
        super.tearDown()
    }

    private func makeContext() throws -> ModelContext {
        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self])
        let container = try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        containers.append(container)
        return container.mainContext
    }

    private func response(status: Int, type: String? = nil,
                          range: String? = nil,
                          length: Int64? = nil) -> HTTPURLResponse {
        var headers: [String: String] = [:]
        if let type { headers["Content-Type"] = type }
        if let range { headers["Content-Range"] = range }
        if let length { headers["Content-Length"] = String(length) }
        return HTTPURLResponse(
            url: URL(string: "https://example.com/audio")!, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    func testDownloadValidationSeparatesHTTPEmptyMediaAndPartialFailures() throws {
        let mp3 = Data("ID3valid".utf8)
        XCTAssertNoThrow(try DownloadStore.validate(
            response: response(status: 200, type: "application/octet-stream"),
            payloadSize: Int64(mp3.count), prefix: mp3))
        for status in [404, 500] {
            XCTAssertThrowsError(try DownloadStore.validate(
                response: response(status: status, type: "text/html"),
                payloadSize: 20, prefix: Data("<html>error".utf8)))
        }
        XCTAssertThrowsError(try DownloadStore.validate(
            response: response(status: 200, type: "audio/mpeg"),
            payloadSize: 0, prefix: Data()))
        XCTAssertThrowsError(try DownloadStore.validate(
            response: response(status: 200, type: "application/json"),
            payloadSize: 12, prefix: Data("{\"error\":1}".utf8)))
        XCTAssertThrowsError(try DownloadStore.validate(
            response: response(status: 206, type: "audio/mpeg",
                               range: "bytes 100-199/1000"),
            payloadSize: 100, prefix: mp3))
        XCTAssertThrowsError(try DownloadStore.validate(
            response: response(status: 200, type: "audio/mpeg", length: 80),
            payloadSize: 8, prefix: mp3),
            "a truncated 200 response must not be committed as complete audio")
        XCTAssertNoThrow(try DownloadStore.validate(
            response: response(status: 206, type: "audio/mpeg",
                               range: "bytes 0-7/8"),
            payloadSize: 8, prefix: mp3))
    }

    func testInvalidCachedPayloadCanBeReplacedByValidAudio() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "download-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: true)
        let destination = directory.appending(path: "episode.mp3")
        try Data("<html>not found</html>".utf8).write(to: destination)
        XCTAssertFalse(DownloadStore.isValidCachedFile(destination))
        let temporary = directory.appending(path: "incoming.tmp")
        let audio = Data("ID3valid-audio".utf8)
        try audio.write(to: temporary)

        try DownloadStore.commit(
            temporaryURL: temporary,
            response: response(status: 200, type: "application/octet-stream"),
            destinationURL: destination)

        XCTAssertTrue(DownloadStore.isValidCachedFile(destination))
        XCTAssertEqual(try Data(contentsOf: destination), audio)
    }

    func testDownloadDiskFailureIsTyped() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "download-disk-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not-a-directory".utf8).write(to: directory)
        let temporary = FileManager.default.temporaryDirectory
            .appending(path: "incoming-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Data("ID3valid".utf8).write(to: temporary)
        XCTAssertThrowsError(try DownloadStore.commit(
            temporaryURL: temporary,
            response: response(status: 200, type: "audio/mpeg"),
            destinationURL: directory.appending(path: "episode.mp3"))) {
            guard case DownloadFailure.disk = $0 else {
                return XCTFail("expected disk failure, got \($0)")
            }
        }
    }

    func testFeedScopedGUIDsRemainDistinctAndRefreshIsIdempotent() throws {
        let context = try makeContext()
        func parsed(title: String, enclosure: String) -> ParsedFeed {
            ParsedFeed(
                title: title, author: "Author", summary: "Summary",
                items: [ParsedItem(
                    guid: "episode-1", title: "Episode", pubDate: .now,
                    duration: 60, enclosureURL: enclosure, enclosureLength: 10)])
        }
        let first = try addPodcast(
            feed: "https://one.example/feed", parsed: parsed(
                title: "One", enclosure: "https://one.example/a.mp3"),
            context: context)
        let second = try addPodcast(
            feed: "https://two.example/feed", parsed: parsed(
                title: "Two", enclosure: "https://two.example/a.mp3"),
            context: context)
        _ = try addPodcast(
            feed: first.feedURL, parsed: parsed(
                title: "One corrected", enclosure: "https://one.example/a.mp3"),
            context: context)

        let episodes = try context.fetch(FetchDescriptor<Episode>())
        XCTAssertEqual(episodes.count, 2)
        XCTAssertNotEqual(first.episodes.first?.episodeID,
                          second.episodes.first?.episodeID)
        XCTAssertNotEqual(first.episodes.first?.publisherIdentity,
                          second.episodes.first?.publisherIdentity)
        XCTAssertEqual(first.title, "One corrected")
    }

    func testFeedUpsertPreservesMeasuredDurationAndStagesEnclosureChange() throws {
        let context = try makeContext()
        let original = ParsedFeed(
            title: "Show", items: [ParsedItem(
                guid: "g", title: "Old", subtitle: "old", pubDate: .distantPast,
                duration: 60, enclosureURL: "https://example.com/old.mp3")])
        let podcast = try addPodcast(
            feed: "https://example.com/feed", parsed: original, context: context)
        let episode = try XCTUnwrap(podcast.episodes.first)
        episode.duration = 75
        episode.assetDurationMeasured = true
        episode.transcriptJSON = try TranscriptSegment.encode([
            .init(start: 0, end: 1, text: "audio")])
        let corrected = ParsedFeed(
            title: "Corrected", author: "New author", summary: "New summary",
            items: [ParsedItem(
                guid: "g", title: "Corrected episode", subtitle: "new",
                pubDate: .now, duration: 90,
                enclosureURL: "https://example.com/new.mp3")])
        _ = try addPodcast(
            feed: podcast.feedURL, parsed: corrected, context: context)

        XCTAssertEqual(episode.duration, 75)
        XCTAssertEqual(episode.enclosureURL, "https://example.com/old.mp3")
        XCTAssertEqual(episode.replacementEnclosureURL,
                       "https://example.com/new.mp3")
        XCTAssertNotNil(episode.transcriptJSON)
    }

    func testRequiredSubscriptionSaveFailureRestoresOperationOnly() throws {
        struct Injected: Error { }
        let context = try makeContext()
        let unrelated = Episode(
            guid: "unrelated", title: "User edit", pubDate: .now,
            duration: 1, enclosureURL: "https://example.com/u.mp3")
        context.insert(unrelated)
        try context.save()
        unrelated.title = "Unsaved user edit"
        Persistence.requiredSaveOverride = { _ in throw Injected() }
        defer { Persistence.requiredSaveOverride = nil }
        let feed = ParsedFeed(title: "Show", items: [ParsedItem(
            guid: "g", title: "Episode", pubDate: .now, duration: 1,
            enclosureURL: "https://example.com/a.mp3")])

        XCTAssertThrowsError(try addPodcast(
            feed: "https://example.com/feed", parsed: feed, context: context))
        XCTAssertEqual(unrelated.title, "Unsaved user edit")
        XCTAssertTrue(try context.fetch(FetchDescriptor<Podcast>()).isEmpty)
    }

    func testRequiredFeedRefreshSaveFailureRestoresValidatorsAndReportsFailure() async throws {
        struct Injected: Error { }
        let context = try makeContext()
        let podcast = Podcast(
            feedURL: "https://example.com/feed", title: "Show")
        podcast.feedETag = "old-etag"
        podcast.feedLastModified = "old-date"
        podcast.lastRefreshedAt = .distantPast
        context.insert(podcast)
        try context.save()
        let priorRefreshedAt = podcast.lastRefreshedAt
        Persistence.requiredSaveOverride = { _ in throw Injected() }
        defer { Persistence.requiredSaveOverride = nil }

        let succeeded = FeedRefresh.apply(
            .notModified(FeedValidators(
                eTag: "new-etag", lastModified: "new-date")),
            to: podcast, context: context, app: nil, pipeline: nil)

        XCTAssertFalse(succeeded)
        XCTAssertEqual(podcast.feedETag, "old-etag")
        XCTAssertEqual(podcast.feedLastModified, "old-date")
        XCTAssertEqual(podcast.lastRefreshedAt, priorRefreshedAt)
    }

    func testRequiredCheckpointAndDetectionFailuresNeverLookComplete() throws {
        struct Injected: Error { }
        let context = try makeContext()
        let episode = Episode(
            guid: "save-failure", title: "Episode", pubDate: .now,
            duration: 10, enclosureURL: "https://example.com/a.mp3")
        episode.transcriptJSON = try TranscriptSegment.encode([
            .init(start: 0, end: 1, text: "old")])
        episode.transcriptCompleteThrough = 1
        episode.preparationRequestedAt = .now
        episode.processing = .analyzing
        context.insert(episode)
        try context.save()
        let oldData = episode.transcriptJSON
        Persistence.requiredSaveOverride = { _ in throw Injected() }
        defer { Persistence.requiredSaveOverride = nil }
        let repository = EpisodeRepository(context: context)

        XCTAssertThrowsError(try repository.commitTranscriptCheckpoint(
            episode,
            data: TranscriptSegment.encode([.init(start: 0, end: 2, text: "new")]),
            completeThrough: 2))
        XCTAssertEqual(episode.transcriptJSON, oldData)
        XCTAssertEqual(episode.transcriptCompleteThrough, 1)

        episode.transcriptRevision = "transcript-1"
        XCTAssertThrowsError(try repository.commitDetectionCompletion(
            episode, policyVersion: "policy", modelVersion: "model-none",
            buildIdentity: "test"))
        XCTAssertNotEqual(episode.processing, .ready)
        XCTAssertNotNil(episode.preparationRequestedAt)
        XCTAssertNil(episode.analysisRevision)
    }

    func testFailedDetectionReplacementRestoresPredictionsAndProvenance() throws {
        struct Injected: Error { }
        let context = try makeContext()
        let episode = Episode(
            guid: "atomic-detection", title: "Episode", pubDate: .now,
            duration: 10, enclosureURL: "https://example.com/a.mp3")
        episode.transcriptJSON = try TranscriptSegment.encode([
            .init(start: 0, end: 2, text: "old")])
        episode.transcriptRevision = "transcript-old"
        episode.analysisRevision = "analysis-old"
        episode.analysisTranscriptRevision = "transcript-old"
        episode.analysisPolicyVersion = "policy-old"
        episode.analysisModelVersion = "model-old"
        episode.analysisAssetIdentity = episode.currentAssetIdentity
        episode.analysisBuildIdentity = "build-old"
        episode.processing = .ready
        let old = AdSegment(start: 1, end: 2, evidence: ["old"], source: .detector)
        old.episode = episode
        let confirmed = AdSegment(start: 3, end: 4, source: .model)
        confirmed.override = .adjusted
        confirmed.episode = episode
        context.insert(episode)
        context.insert(old)
        context.insert(confirmed)
        try context.save()
        Persistence.requiredSaveOverride = { _ in throw Injected() }
        defer { Persistence.requiredSaveOverride = nil }

        XCTAssertThrowsError(try EpisodeRepository(context: context)
            .replaceDetectionResults(
                episode,
                segments: [.init(start: 5, end: 6, evidence: ["new"],
                                 source: .detector)],
                policyVersion: "policy-new", modelVersion: "model-new",
                buildIdentity: "build-new"))

        XCTAssertEqual(episode.analysisRevision, "analysis-old")
        XCTAssertEqual(episode.analysisPolicyVersion, "policy-old")
        XCTAssertEqual(episode.analysisModelVersion, "model-old")
        let rows = try context.fetch(FetchDescriptor<AdSegment>())
        XCTAssertTrue(rows.contains { $0.start == 1 && $0.evidence == ["old"] })
        XCTAssertTrue(rows.contains { $0.start == 3 && $0.override == .adjusted })
        XCTAssertFalse(rows.contains { $0.start == 5 })
    }

    func testFailedReprocessResetRestoresArtifactsAndUserGroundTruth() throws {
        struct Injected: Error { }
        let context = try makeContext()
        let episode = Episode(
            guid: "reset-failure", title: "Episode", pubDate: .now,
            duration: 10, enclosureURL: "https://example.com/old.mp3")
        episode.localFileName = "existing.mp3"
        episode.downloadedEnclosureURL = episode.enclosureURL
        episode.replacementEnclosureURL = "https://example.com/new.mp3"
        episode.transcriptJSON = try TranscriptSegment.encode([
            .init(start: 0, end: 2, text: "old")])
        episode.transcriptRevision = "transcript-old"
        episode.analysisRevision = "analysis-old"
        episode.analysisTranscriptRevision = "transcript-old"
        episode.analysisPolicyVersion = "policy-old"
        episode.analysisModelVersion = "model-old"
        episode.analysisAssetIdentity = episode.currentAssetIdentity
        episode.analysisReleaseIdentity = "release-old"
        episode.chapterInputRevision = "analysis-old"
        episode.processing = .ready
        let derived = AdSegment(start: 1, end: 2, source: .detector)
        derived.episode = episode
        let confirmed = AdSegment(start: 3, end: 4, source: .model)
        confirmed.override = .adjusted
        confirmed.episode = episode
        let chapter = Chapter(start: 0, title: "Opening")
        chapter.episode = episode
        let annotation = Annotation(start: 3, end: 4, kind: "boundary_adjust")
        annotation.episode = episode
        context.insert(episode)
        context.insert(derived)
        context.insert(confirmed)
        context.insert(chapter)
        context.insert(annotation)
        try context.save()
        Persistence.requiredSaveOverride = { _ in throw Injected() }
        defer { Persistence.requiredSaveOverride = nil }

        XCTAssertThrowsError(try EpisodeRepository(context: context)
            .resetForReprocess(episode, from: .download))

        XCTAssertEqual(episode.processing, .ready)
        XCTAssertEqual(episode.localFileName, "existing.mp3")
        XCTAssertEqual(episode.enclosureURL, "https://example.com/old.mp3")
        XCTAssertEqual(episode.replacementEnclosureURL,
                       "https://example.com/new.mp3")
        XCTAssertEqual(episode.transcriptRevision, "transcript-old")
        XCTAssertEqual(episode.analysisRevision, "analysis-old")
        XCTAssertEqual(episode.analysisReleaseIdentity, "release-old")
        XCTAssertEqual(try context.fetch(FetchDescriptor<AdSegment>()).count, 2)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Chapter>()).count, 1)
        XCTAssertEqual(try context.fetch(FetchDescriptor<Annotation>()).count, 1)
    }

    func testOPMLContainmentUsesPathComponentsAndRejectsSymlinks() throws {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "opml-owned-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = root.appending(path: "Inbox")
        try FileManager.default.createDirectory(at: inbox,
                                                withIntermediateDirectories: true)
        let inside = inbox.appending(path: "subscriptions.opml")
        try Data().write(to: inside)
        XCTAssertTrue(OPMLImport.isOwnedInboxCopy(
            inside, documentsDirectory: root))
        XCTAssertFalse(OPMLImport.isOwnedInboxCopy(
            root.appending(path: "notes.opml"), documentsDirectory: root))
        XCTAssertFalse(OPMLImport.isOwnedInboxCopy(
            root.deletingLastPathComponent().appending(path: "\(root.lastPathComponent)-other/x"),
            documentsDirectory: root))
        let outside = root.appending(path: "outside.opml")
        try Data().write(to: outside)
        let link = inbox.appending(path: "link.opml")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        XCTAssertFalse(OPMLImport.isOwnedInboxCopy(link, documentsDirectory: root))
    }

    func testAnnotationExportIncludesContainingSegmentAndTruthfulReview() throws {
        let episode = Episode(
            guid: "export", title: "Export", pubDate: .now, duration: 100,
            enclosureURL: "https://example.com/a.mp3")
        episode.transcriptJSON = try TranscriptSegment.encode([
            .init(start: 0, end: 100, text: "containing segment")])
        let prediction = AdSegment(start: 40, end: 45)
        prediction.episode = episode
        episode.adSegments.append(prediction)
        let note = Annotation(start: 42, end: 43, kind: "missed_ad")
        note.episode = episode
        episode.annotations.append(note)
        let line = try AnnotationExport.buildChecked(episodes: [episode])
        let payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        XCTAssertEqual(payload["schema"] as? Int, 2)
        XCTAssertEqual((payload["transcript"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((payload["predictions"] as? [[String: Any]])?.first?["review"]
                       as? String, "untouched")
    }

    func testAnnotationExportRejectsNonfiniteValuesAndWritesUniqueFiles() throws {
        let episode = Episode(
            guid: "bad", title: "Bad", pubDate: .now, duration: 100,
            enclosureURL: "https://example.com/a.mp3")
        let note = Annotation(start: .nan, end: 2, kind: "missed_ad")
        note.episode = episode
        episode.annotations.append(note)
        XCTAssertThrowsError(try AnnotationExport.buildChecked(episodes: [episode]))

        let directory = FileManager.default.temporaryDirectory
            .appending(path: "exports-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try AnnotationExport.write("one", directory: directory)
        let second = try AnnotationExport.write("two", directory: directory)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "one")
    }

    func testChapterAvailabilityRetriesExpiredFailureAndCoalesces() async {
        let cache = ChapterAvailabilityCache(retryInterval: 10)
        let base = Date(timeIntervalSince1970: 1_000)
        let first = await cache.resolve(now: base) { false }
        let cached = await cache.resolve(now: base.addingTimeInterval(5)) { true }
        let retried = await cache.resolve(now: base.addingTimeInterval(11)) { true }
        XCTAssertFalse(first)
        XCTAssertFalse(cached)
        XCTAssertTrue(retried)

        let coalescing = ChapterAvailabilityCache(retryInterval: 10)
        let counter = ProbeCounter()
        async let left = coalescing.resolve(now: base) {
            await counter.increment()
            await Task.yield()
            return true
        }
        async let right = coalescing.resolve(now: base) {
            await counter.increment()
            return true
        }
        let (leftValue, rightValue) = await (left, right)
        XCTAssertTrue(leftValue)
        XCTAssertTrue(rightValue)
        let count = await counter.value
        XCTAssertEqual(count, 1)
    }
}

private actor ProbeCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}
