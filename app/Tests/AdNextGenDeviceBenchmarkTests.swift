import AdDetectionCore
import CryptoKit
import Darwin
import UIKit
import XCTest
@testable import ListenArc

/// Raw observations only. Run through the existing signed xcodebuild workflow
/// after staging a candidate in the TEST bundle. Never selects/installs a model.
/// Energy, background behavior and qualification are deliberately not inferred.
final class AdNextGenDeviceBenchmarkTests: XCTestCase {
    @MainActor
    func testStagedFullEpisodeRuntimeObservation() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Physical iPhone only; simulator observations are not device evidence.")
        #else
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("This observation protocol requires an iPhone.")
        }
        try await collectPhysicalObservation()
        #endif
    }

    // Compiled on the simulator too, but invoked ONLY by the physical guard.
    // That lets simulator builds type-check the actual collector without models.
    @MainActor
    private func collectPhysicalObservation() async throws {
        let input = try AdNextGenEpisodeParityTests.loadFixture()
        let runID = UUID().uuidString
        let passes = PassStore()
        let thermalBefore = ProcessInfo.processInfo.thermalState.rawValue
        let before = try Usage.capture()
        let adapter = try CoreMLAdNextGenModelAdapter(directory: input.directory)
        let loaded = try Usage.capture()
        let result = try await AdNextGenPipeline.detect(
            transcript: input.fixture.transcript, episodeDuration: input.fixture.duration,
            audioURL: input.audioURL, adapter: adapter, allowExperimental: true,
            trace: { passes.append($0) })
        let finished = try Usage.capture()
        let measured = passes.values
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let trace = try encoder.encode(Trace(schema: 1, runId: runID, passes: measured, result: result))
        let observation: [String: Any] = [
            "schema": 1, "kind": "nextgen_physical_runtime_observation", "scope": "physical_iphone",
            "completion": "completed", "run_id": runID,
            "model_version": adapter.version, "episode_id": input.fixture.episodeId,
            "duration_seconds": input.fixture.duration,
            "export_report_sha256": try AdModelReleaseLayout.contentSHA256(input.directory.appending(path: "export-report.json")),
            "fixture_sha256": try AdModelReleaseLayout.contentSHA256(input.directory.appending(path: "full-episode-fixture.json")),
            "checkpoint_sha256": input.fixture.provenance.checkpointSha256,
            "calibration_sha256": input.fixture.provenance.calibrationSha256,
            "audio_sha256": input.fixture.audioSha256, "package_sha256": input.fixture.packageSha256,
            "target_contract": input.fixture.targetContract, "supported_heads": input.fixture.supportedHeads,
            "delivery_style_supervision": input.fixture.deliveryStyleSupervision,
            "trace_sha256": SHA256.hash(data: trace).map { String(format: "%02x", $0) }.joined(),
            "pipeline_scope": "local_audio_and_transcript_to_detection_result",
            "compute_units": "cpuOnly", // Current adapter explicitly configures CPU-only, not ANE.
            "model_cache_state": "uncontrolled_existing_cache",
            "model_load": try Usage.phase(before, loaded), "inference": try Usage.phase(loaded, finished),
            "rss_scope": "process_lifetime_high_water_bytes_not_per_run_peak",
            "cpu_scope": "process_user_and_system_seconds_including_other_process_threads",
            "memory_includes_trace_retention": true,
            "actual_scored_passes": measured.count, "verification_iterations": result.iterations,
            "post_cut_enabled": adapter.config.postCutEnabled,
            "pass_timings_scope": "pipeline_pass_including_audio_prediction_decode_refine_not_coreml_kernel_time",
            "device_system_version": UIDevice.current.systemVersion,
            "app_build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            "app_source_hash": AppVersion.sourceHash,
            "thermal_state_before": thermalBefore, "thermal_state_after": ProcessInfo.processInfo.thermalState.rawValue,
            "low_power_mode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "not_measured": ["energy_joules", "background_execution", "full_episode_parity", "default_selection",
                             "asr_download_persistence_resumption", "per_model_kernel_timing", "qualification"]
        ]
        addJSON(trace, name: "nextgen-device-trace.json")
        addJSON(try JSONSerialization.data(withJSONObject: observation, options: [.sortedKeys]),
                name: "nextgen-device-observation.json")
        // No parity assertion or budget/pass flag is inferred from successful execution.
    }

    private func addJSON(_ data: Data, name: String) {
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    struct Usage {
        let uptime: Double
        let userCPU: Double
        let systemCPU: Double
        let processLifetimePeakRSSBytes: Int64

        static func capture() throws -> Usage {
            var value = rusage()
            guard getrusage(RUSAGE_SELF, &value) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
            return Usage(uptime: ProcessInfo.processInfo.systemUptime, userCPU: seconds(value.ru_utime),
                         systemCPU: seconds(value.ru_stime), processLifetimePeakRSSBytes: Int64(value.ru_maxrss))
        }

        static func phase(_ a: Usage, _ b: Usage) throws -> [String: Any] {
            let wall = b.uptime - a.uptime, user = b.userCPU - a.userCPU, system = b.systemCPU - a.systemCPU
            guard [wall, user, system].allSatisfy({ $0.isFinite && $0 >= 0 }),
                  a.processLifetimePeakRSSBytes > 0, b.processLifetimePeakRSSBytes >= a.processLifetimePeakRSSBytes else {
                throw AdNextGenModelAdapterError.invalidConfiguration
            }
            return ["wall_seconds": wall, "cpu_user_seconds": user, "cpu_system_seconds": system,
                    "cpu_total_seconds": user + system,
                    "process_lifetime_peak_rss_bytes_before": a.processLifetimePeakRSSBytes,
                    "process_lifetime_peak_rss_bytes_after": b.processLifetimePeakRSSBytes]
        }
    }

    func testResourceUnitsAndScopeDoNotInventPerRunMemoryOrEnergy() throws {
        let before = Usage(uptime: 10, userCPU: 2, systemCPU: 1, processLifetimePeakRSSBytes: 1_000_000)
        let after = Usage(uptime: 12.5, userCPU: 3.25, systemCPU: 1.125, processLifetimePeakRSSBytes: 1_000_000)
        let value = try Usage.phase(before, after)
        XCTAssertEqual(value["wall_seconds"] as? Double, 2.5)
        XCTAssertEqual(value["cpu_total_seconds"] as? Double, 1.375)
        XCTAssertEqual(value["process_lifetime_peak_rss_bytes_after"] as? Int64, 1_000_000)
        XCTAssertNil(value["peak_memory_bytes"])
        XCTAssertNil(value["energy_joules"])
        XCTAssertNil(value["passed"])
        XCTAssertThrowsError(try Usage.phase(after, before))
        let actual = try Usage.capture()
        XCTAssertGreaterThan(actual.processLifetimePeakRSSBytes, 0)
        addJSON(try JSONSerialization.data(withJSONObject: ["kind": "synthetic_usage_schema_test", "sample": value],
                                          options: [.sortedKeys]), name: "nextgen-device-schema-only.json")
    }

    private struct Trace: Encodable {
        let schema: Int
        let runId: String
        let passes: [AdNextGenPipelinePass]
        let result: NextGenDetectionResult
    }
    private final class PassStore: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = [AdNextGenPipelinePass]()
        func append(_ value: AdNextGenPipelinePass) { lock.withLock { storage.append(value) } }
        var values: [AdNextGenPipelinePass] { lock.withLock { storage } }
    }
}
