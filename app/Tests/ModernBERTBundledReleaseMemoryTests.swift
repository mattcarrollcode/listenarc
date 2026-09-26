#if DEBUG
import Darwin
import Foundation
import XCTest
@testable import ListenArc

/// Opt-in (LISTENARC_BUNDLED_MODEL_MEMORY=1): install the app's bundled
/// ModernBERT release into a scratch models directory and run dense detection
/// on a long synthetic episode, recording peak process footprint per step.
final class ModernBERTBundledReleaseMemoryTests: XCTestCase {
    private func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }

    func testSingleAdapterLoadFootprint() async throws {
        guard ProcessInfo.processInfo.environment["LISTENARC_BUNDLED_MODEL_MEMORY"] == "1" else {
            throw XCTSkip("Set LISTENARC_BUNDLED_MODEL_MEMORY=1")
        }
        let bundled = try XCTUnwrap(Bundle.main.url(forResource: "ModernBERT", withExtension: nil))
        print("STEP start \(footprintMB()) MB")
        let artifact = try ModernBERTArtifactLoader.load(at: bundled)
        print("STEP after hash-validate \(footprintMB()) MB")
        var first: CoreMLModernBERTModelAdapter? = try CoreMLModernBERTModelAdapter(artifact: artifact)
        print("STEP after 1st adapter \(footprintMB()) MB")
        let second = try CoreMLModernBERTModelAdapter(artifact: artifact)
        print("STEP after 2nd adapter (1st alive) \(footprintMB()) MB")
        first = nil
        print("STEP after releasing 1st \(footprintMB()) MB \(first == nil) \(second.version)")
    }

    func testRepeatedReleaseSelectionCost() async throws {
        guard ProcessInfo.processInfo.environment["LISTENARC_BUNDLED_MODEL_MEMORY"] == "1" else {
            throw XCTSkip("Set LISTENARC_BUNDLED_MODEL_MEMORY=1")
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "bundled-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AdModelStore(modelsDirectory: root.appending(path: "models"))
        for call in 1...3 {
            let started = Date()
            let snapshot = try await store.detectionReleaseSnapshot()
            XCTAssertNotNil(snapshot.adapter)
            print("TIMING snapshot call \(call): \(Date().timeIntervalSince(started)) s")
        }
        // A new store (as after relaunch) reuses the installed release and compiled model.
        let relaunched = AdModelStore(modelsDirectory: root.appending(path: "models"))
        let started = Date()
        let relaunchedSnapshot = try await relaunched.detectionReleaseSnapshot()
        XCTAssertNotNil(relaunchedSnapshot.adapter)
        print("TIMING relaunch first snapshot: \(Date().timeIntervalSince(started)) s")
    }

    func testBundledReleaseInstallsAndDetectsWithinMemory() async throws {
        guard ProcessInfo.processInfo.environment["LISTENARC_BUNDLED_MODEL_MEMORY"] == "1" else {
            throw XCTSkip("Set LISTENARC_BUNDLED_MODEL_MEMORY=1")
        }
        let root = FileManager.default.temporaryDirectory.appending(path: "bundled-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AdModelStore(modelsDirectory: root.appending(path: "models"))
        print("MEMORY start \(footprintMB()) MB")
        let started = Date()
        let snapshot = try await store.detectionReleaseSnapshot()
        print("MEMORY after install+load \(footprintMB()) MB, \(Date().timeIntervalSince(started)) s, failure: \(snapshot.modelLoadFailure ?? "none")")
        let adapter = try XCTUnwrap(snapshot.adapter, snapshot.modelLoadFailure ?? "no adapter")
        XCTAssertTrue(snapshot.experimental)
        // ~1 hour of speech: about 9,000 words, several 2,048-token windows.
        let vocabulary = "this episode is brought to you by acme use code listen for twenty percent off welcome back to the show today we talk about history science music and the news".split(separator: " ").map(String.init)
        var segments: [TranscriptSegment] = []
        var t = 0.0
        for s in 0..<600 {
            var words: [TranscriptWord] = []
            for w in 0..<15 {
                words.append(TranscriptWord(start: t, end: t + 0.35, text: vocabulary[(s * 15 + w) % vocabulary.count], confidence: nil))
                t += 0.4
            }
            segments.append(TranscriptSegment(start: words.first!.start, end: words.last!.end,
                                              text: words.map(\.text).joined(separator: " "), words: words))
        }
        let detectStarted = Date()
        let dense = try await adapter.densePredictionIfAvailable(for: segments, episodeDuration: t + 5, progress: nil)
        print("MEMORY after detection \(footprintMB()) MB, \(Date().timeIntervalSince(detectStarted)) s, windows \(dense?.windows.count ?? -1), intervals \(dense?.intervals.count ?? -1)")
        XCTAssertNotNil(dense)
    }
}
#endif
