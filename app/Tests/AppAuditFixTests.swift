import Foundation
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
            AdEngine.detect(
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

    func testOperatingPointMatchesEnginePolicy() async throws {
        let config = try await AdModelStore.shared.configuration()
        let policy = try AdEnginePolicy.loadBundled()
        XCTAssertEqual(config.threshold, 0.88, accuracy: 0.000_001)
        XCTAssertEqual(config.threshold, policy.decode.enterThreshold, accuracy: 0.000_001)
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
}
