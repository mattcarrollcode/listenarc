import Foundation
import XCTest
@testable import ListenArc

final class DiagnosticTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private var suite: String!
    private var recorder: DiagnosticRecorder!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: "diagnostic-test-\(UUID().uuidString)")
        suite = "diagnostic-test-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        recorder = DiagnosticRecorder(root: directory, defaults: defaults)
    }
    override func tearDownWithError() throws {
        try recorder.deleteAll(); defaults.removePersistentDomain(forName: suite)
    }
    private func record(_ name: String = "fixture", fields: [String: String] = [:]) {
        recorder.record(name, outcome: "observed") { ("episode-private", "op", nil, fields, nil) }
    }
    private func events() throws -> [DiagnosticEvent] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "jsonl" }.flatMap { url in
                try Data(contentsOf: url).split(separator: 10).map {
                    try DiagnosticRecorder.decoder.decode(DiagnosticEvent.self, from: Data($0))
                }
            }
    }
    func testDefaultOffNeverEvaluatesPayloadOrCreatesFiles() {
        var evaluated = 0
        for _ in 0..<10_000 {
            recorder.record("off", outcome: "observed") { evaluated += 1; return (nil, nil, nil, [:], nil) }
        }
        XCTAssertFalse(recorder.isEnabled); XCTAssertEqual(evaluated, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(recorder.shouldSample("off"))
    }
    func testOffStopsWritingAndRelaunchRetainsPreference() throws {
        recorder.setEnabled(true); record(); recorder.flush()
        let before = try events().count
        recorder.setEnabled(false); record("must_not_exist"); recorder.flush()
        XCTAssertEqual(try events().count, before)
        let reopened = DiagnosticRecorder(root: directory, defaults: defaults)
        XCTAssertFalse(reopened.isEnabled); XCTAssertGreaterThan(reopened.status().bytes, 0)
    }
    func testReferencesStableAcrossEnabledRelaunch() {
        recorder.setEnabled(true)
        let ref = recorder.reference("https://private.example/token")
        let reopened = DiagnosticRecorder(root: directory, defaults: defaults)
        XCTAssertEqual(ref, reopened.reference("https://private.example/token"))
        XCTAssertFalse(ref.contains("private")); reopened.setEnabled(false)
    }
    func testSanitizesBeforeDiskAndRetainsErrorCodes() throws {
        recorder.setEnabled(true)
        let error = NSError(domain: "SFSpeechErrorDomain", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Failed https://private.example/a?token=secret /private/secret/file Bearer ABCDEF token=FOO",
            NSUnderlyingErrorKey: NSError(domain: "underlying", code: 9), "Authorization": "SECRET_AUTH"])
        recorder.record("speech.failure", outcome: "failed") {
            ("private-guid", nil, nil, ["feedURL": "https://private.example", "note": "token=BAR"], error)
        }
        recorder.flush()
        let captured = try XCTUnwrap(events().first { $0.event == "speech.failure" })
        XCTAssertEqual(captured.error?.code, 1); XCTAssertEqual(captured.error?.underlying.first?.code, 9)
        let serialized = String(decoding: try DiagnosticRecorder.encoder.encode(captured), as: UTF8.self)
        for secret in ["private-guid", "private.example", "ABCDEF", "FOO", "BAR", "SECRET_AUTH", "/private/secret"] {
            XCTAssertFalse(serialized.contains(secret), secret)
        }
    }
    func testSamplingAndPayloadBounds() throws {
        recorder.setEnabled(true)
        XCTAssertTrue(recorder.shouldSample("progress")); XCTAssertFalse(recorder.shouldSample("progress"))
        for _ in 0..<100 { record(fields: ["count": String(repeating: "x", count: 50_000)]) }
        recorder.flush()
        XCTAssertLessThan(recorder.status().bytes, DiagnosticRecorder.budget)
        XCTAssertTrue(try events().allSatisfy { ($0.fields["count"]?.count ?? 0) <= 1_024 })
    }
    func testExportOffDoesNotEnableAndIsZIP() throws {
        recorder.setEnabled(true); record(); recorder.flush(); recorder.setEnabled(false)
        let url = try recorder.export(since: nil, training: false, cancellation: DiagnosticCancellation())
        XCTAssertFalse(recorder.isEnabled)
        let bytes = try Data(contentsOf: url)
        XCTAssertEqual(Array(bytes.prefix(4)), [0x50, 0x4b, 0x03, 0x04])
        let string = String(decoding: bytes, as: UTF8.self)
        XCTAssertTrue(string.contains("manifest.json")); XCTAssertFalse(string.contains("identity.json"))
        XCTAssertFalse(string.contains("episode-private"))
    }
    func testCanceledAndEmptyExportFail() throws {
        XCTAssertThrowsError(try recorder.export(since: nil, training: false, cancellation: DiagnosticCancellation()))
        recorder.setEnabled(true); record(); recorder.flush()
        let token = DiagnosticCancellation(); token.cancel()
        XCTAssertThrowsError(try recorder.export(since: nil, training: false, cancellation: token))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.appending(path: "exports").path).isEmpty)
    }
    func testDeletionOnlyRemovesOwnedData() throws {
        let sibling = directory.deletingLastPathComponent().appending(path: "user-data-\(UUID().uuidString)")
        try Data("annotations".utf8).write(to: sibling)
        defer { try? FileManager.default.removeItem(at: sibling) }
        recorder.setEnabled(true); record(); recorder.flush(); try recorder.deleteAll()
        XCTAssertFalse(recorder.isEnabled); XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
    }
    func testCRCReferenceVector() { XCTAssertEqual(DiagnosticZIP.crc(Data("123456789".utf8)), 0xcbf43926) }
    func testConcurrentProducersHaveUniqueIDs() throws {
        recorder.setEnabled(true)
        let recorder = recorder!
        DispatchQueue.concurrentPerform(iterations: 300) { index in
            recorder.record("concurrent", outcome: "observed") { (nil, nil, nil, ["index": "\(index)"], nil) }
        }
        recorder.flush(); recorder.setEnabled(false)
        let captured = try events()
        XCTAssertEqual(Set(captured.map(\.id)).count, captured.count)
        XCTAssertEqual(Set(captured.map(\.sequence)).count, captured.count)
    }

    func testLateProducerCannotCrossDisableAndReenable() throws {
        recorder.setEnabled(true)
        let recorder = recorder!
        let began = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            recorder.record("late_old_capture", outcome: "observed") {
                began.signal(); _ = finish.wait(timeout: .now() + 5)
                return (nil, nil, nil, [:], nil)
            }
            done.signal()
        }
        XCTAssertEqual(began.wait(timeout: .now() + 5), .success)
        recorder.setEnabled(false); recorder.setEnabled(true)
        finish.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
        recorder.flush()
        XCTAssertFalse(try events().contains { $0.event == "late_old_capture" })
    }

    func testEnabledDetectionFixtureCostIsReportedAndOutputsStayIdentical() throws {
        let input = try XCTUnwrap(SampleData.load(size: .large)).segments
        var times: [Bool: [Double]] = [false: [], true: []]
        var counts = Set<Int>()
        for pass in 0..<6 {
            let enabled = pass % 2 == 1
            recorder.setEnabled(enabled); recorder.flush()
            let began = ProcessInfo.processInfo.systemUptime
            for _ in 0..<8 {
                record("detection.fixture_start")
                let blocks = AdDetector.detect(input)
                counts.insert(blocks.count)
                record("detection.fixture_end", fields: ["blocks": "\(blocks.count)"])
            }
            recorder.flush()
            times[enabled, default: []].append(ProcessInfo.processInfo.systemUptime - began)
        }
        let off = try XCTUnwrap(times[false]?.sorted()[1])
        let on = try XCTUnwrap(times[true]?.sorted()[1])
        print("DIAGNOSTIC_FIXTURE_COST off_seconds=\(off) on_seconds=\(on) percent=\((on / off - 1) * 100)")
        XCTAssertEqual(counts.count, 1, "Logging must not change detector output")
    }
    func testDisabledGatePerformance() {
        measure {
            for _ in 0..<10_000 {
                recorder.record("disabled", outcome: "observed") { XCTFail("Payload evaluated"); return (nil, nil, nil, [:], nil) }
            }
        }
    }

    func testDiskFullIsCaptureFailureNotAppFailure() throws {
        let failing = DiagnosticRecorder(root: directory, defaults: defaults,
            writeCheck: { throw CocoaError(.fileWriteOutOfSpace) })
        failing.setEnabled(true)
        failing.record("failure_fixture", outcome: "observed") { (nil, nil, nil, [:], nil) }
        failing.flush()
        XCTAssertGreaterThan(failing.status().dropped, 0)
        XCTAssertNotNil(failing.status().warning)
        failing.setEnabled(false)
    }

    func testRetentionAndCorruptTailRecovery() throws {
        recorder.setEnabled(true); record(); recorder.flush()
        let old = directory.appending(path: "events-old.jsonl")
        try Data("old".utf8).write(to: old)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-8 * 86_400)], ofItemAtPath: old.path)
        let tail = directory.appending(path: "events-tail.jsonl")
        try Data("{interrupted".utf8).write(to: tail)
        let url = try recorder.export(since: nil, training: false, cancellation: DiagnosticCancellation())
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(String(decoding: try Data(contentsOf: url), as: UTF8.self).contains("recovery/events-tail.jsonl.raw"))
    }

    func testBackupExclusion() throws {
        recorder.setEnabled(true)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
    }

    func testZIPInteroperabilityFixture() throws {
        recorder.setEnabled(true)
        record("stage.transcribe", fields: ["reason": "synthetic_fixture"]); recorder.flush()
        let url = try recorder.export(since: nil, training: false, cancellation: DiagnosticCancellation())
        let destination = URL.documentsDirectory.appending(path: "diagnostic-test-fixture.zip")
        if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.copyItem(at: url, to: destination)
        print("DIAGNOSTIC_INTEROP_FIXTURE=\(destination.path)")
    }

    private func trainingRecord(action: String) -> DiagnosticTrainingRecord {
        .init(schema: 1, id: UUID().uuidString, timestamp: Date(),
            episode: recorder.reference("training-episode"), subject: "annotation-1", action: action,
            review: action == "revert" ? "untouched" : "missed_ad", start: 1, end: 2, duration: 60,
            transcriptRevision: "t1", analysisRevision: "a1", release: "release", policy: "policy",
            build: "fixture", asset: "asset", language: "en", contextMissing: false, truncated: false,
            transcript: [.init(start: 0, end: 3, text: "PRIVATE_TRAINING_FIXTURE")], predictions: [])
    }

    func testTrainingIsDeduplicatedRevisionedAndOptionalInExport() throws {
        recorder.setEnabled(true)
        let first = trainingRecord(action: "create"), second = trainingRecord(action: "revert")
        recorder.storeTraining(first); recorder.storeTraining(second); recorder.flush()
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertEqual(files.filter { $0.hasPrefix("context-") }.count, 1)
        let secondBytes = try Data(contentsOf: directory.appending(path: "training-\(second.id).json"))
        let metadata = try DiagnosticRecorder.decoder.decode(DiagnosticTrainingRecord.self, from: secondBytes)
        XCTAssertEqual(metadata.previous, first.id); XCTAssertTrue(metadata.transcript.isEmpty)
        record(); recorder.flush()
        let excluded = try recorder.export(since: nil, training: false, cancellation: DiagnosticCancellation())
        XCTAssertFalse(String(decoding: try Data(contentsOf: excluded), as: UTF8.self).contains("PRIVATE_TRAINING_FIXTURE"))
        recorder.releaseExport()
        let included = try recorder.export(since: nil, training: true, cancellation: DiagnosticCancellation())
        XCTAssertTrue(String(decoding: try Data(contentsOf: included), as: UTF8.self).contains("PRIVATE_TRAINING_FIXTURE"))
        recorder.releaseExport()
        recorder.eraseTraining(episode: "training-episode")
        _ = recorder.status() // writer barrier
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix("context-") || $0.hasPrefix("training-") })
    }

    func testExplicitExportPinsArchiveUntilSharingEnds() throws {
        recorder.setEnabled(true); record(); recorder.flush()
        let first = try recorder.export(since: nil, training: false, cancellation: DiagnosticCancellation())
        XCTAssertThrowsError(try recorder.export(since: nil, training: false, cancellation: DiagnosticCancellation()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        recorder.releaseExport()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
    }

    @MainActor
    func testCausalStageFailurePreservesEpisodeAndUnderlyingSpeechError() async throws {
        recorder.setEnabled(true)
        await Diagnostics.$recorderOverride.withValue(recorder) {
            await Diagnostics.$episode.withValue("causal-episode") {
                do {
                    try await Diagnostics.withOperation("stage.transcribe") {
                        try await Diagnostics.withAsyncOperation("speech.session") {
                            Diagnostics.emit("speech.install_assets", outcome: "started")
                            throw NSError(domain: "SFSpeechErrorDomain", code: 1)
                        } as Void
                    }
                    XCTFail("Expected fixture error")
                } catch {}
            }
        }
        recorder.flush()
        let captured = try events()
        let outer = try XCTUnwrap(captured.first { $0.event == "stage.transcribe" && $0.outcome == "started" })
        let inner = try XCTUnwrap(captured.first { $0.event == "speech.session" && $0.outcome == "started" })
        XCTAssertEqual(inner.parent, outer.operation)
        XCTAssertEqual(inner.episode, outer.episode)
        XCTAssertEqual(captured.last?.error?.code, 1)
    }

    @MainActor
    func testRuntimeTraceExplainsContinueVersusCancelWithoutChangingPolicy() throws {
        recorder.setEnabled(true)
        BackgroundRuntime.resetForTesting()
        defer { BackgroundRuntime.resetForTesting() }
        Diagnostics.$recorderOverride.withValue(recorder) {
            BackgroundRuntime.beginSystemTask()
            var canceled = false
            BackgroundRuntime.handleStageExpiration(named: "transcribe", foreground: false) { canceled = true }
            XCTAssertFalse(canceled)
            BackgroundRuntime.endSystemTask()
            BackgroundRuntime.handleStageExpiration(named: "transcribe", foreground: false) { canceled = true }
            XCTAssertTrue(canceled)
        }
        recorder.flush()
        XCTAssertEqual(try events().filter { $0.event == "runtime.assertion.expired" }.map { $0.fields["decision"] }, ["continue", "cancel"])
    }
}
