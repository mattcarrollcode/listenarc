import Darwin
import XCTest
@testable import ListenArc

/// Physical-iPhone latency and memory for the bundled ad model, CPU-only
/// against the Neural Engine, for plans/CHAPTERS-AND-CODEBASE-FIXES.md §2.2.
/// Skipped in the Simulator, whose Mac CPU says nothing about a phone.
///
/// Run on a device with, for example:
///
///     xcodebuild test -project app/ListenArc.xcodeproj -scheme ListenArc \
///       -destination "platform=iOS,id=$LISTENARC_DEVICE_ID" \
///       -only-testing:ListenArcTests/AdModelDeviceBenchmarkTests
///
/// Each measurement is printed as a `BENCH` line. XCTest cannot run inside a
/// BGProcessing grant; compare `model.episode_inference` diagnostics from a
/// real background preparation with the setting on and off for that half.
final class AdModelDeviceBenchmarkTests: XCTestCase {
    @MainActor
    func testBundledModelLatencyAndPeakMemory() async throws {
        #if targetEnvironment(simulator)
        throw XCTSkip("Device-only benchmark; the Simulator measures the Mac.")
        #else
        let sample = try XCTUnwrap(SampleData.load(size: .large)?.segments)
        let previous = AdModelSettings.usesNeuralEngine
        defer { AdModelSettings.usesNeuralEngine = previous }
        for neuralEngine in [false, true] {
            AdModelSettings.usesNeuralEngine = neuralEngine
            let loadStarted = ContinuousClock.now
            let adapter = try await AdModelStore.shared.makeAdapter()
            let load = loadStarted.duration(to: .now)
            for minutes in [30, 60, 120] {
                let lines = Self.transcript(from: sample, minutes: minutes)
                let started = ContinuousClock.now
                let probabilities = try await adapter.lineProbabilities(
                    for: lines, episodeDuration: Double(minutes * 60), progress: nil)
                let elapsed = started.duration(to: .now)
                XCTAssertEqual(probabilities.count, lines.count)
                let units = neuralEngine ? "cpuAndNeuralEngine" : "cpuOnly"
                print("BENCH ad-model units=\(units) minutes=\(minutes) rows=\(lines.count) "
                      + "seconds=\(elapsed) load=\(load) peak_rss_mb=\(Self.peakResidentMB())")
            }
        }
        #endif
    }

    /// The real sample transcript, repeated and shifted to the target length.
    private static func transcript(
        from sample: [TranscriptSegment], minutes: Int
    ) -> [TranscriptSegment] {
        let target = Double(minutes * 60)
        let span = max(1, sample.last?.end ?? 1)
        var result: [TranscriptSegment] = []
        var offset = 0.0
        while offset < target {
            for segment in sample where segment.start + offset < target {
                result.append(TranscriptSegment(
                    start: segment.start + offset,
                    end: min(target, segment.end + offset), text: segment.text))
            }
            offset += span
        }
        return result
    }

    /// Peak resident set size of the test process so far.
    private static func peakResidentMB() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return -1 }
        return Double(usage.ru_maxrss) / 1_048_576
    }
}
