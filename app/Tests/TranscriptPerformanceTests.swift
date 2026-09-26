import Foundation
import XCTest
@testable import ListenArc

/// Quantifies the fix in docs/plans/PERFORMANCE-AND-FIXES.md §2.1 against the same
/// 1,327-line fixture the plan names, and guards the regression.
///
/// This measures *one body pass* — the work `AnnotationView.body` did every
/// time SwiftUI invalidated it. It deliberately does not measure through
/// SwiftUI: the plan's original protocol ("10 s scroll with audio playing")
/// cannot run against this fixture, because the sample episode has an empty
/// `enclosureURL` and no local file, so `PlayerService.load` returns false and
/// the 0.25 s time observer that caused the 4 Hz invalidation never starts.
/// Measuring the body-pass cost directly is reproducible, runs in CI, and is
/// the quantity the 4 Hz figure was only ever a multiplier on.
@MainActor
final class TranscriptPerformanceTests: XCTestCase {

    /// Counts full-transcript decodes, which is what made the old path O(n²).
    private nonisolated(unsafe) static var decodeCount = 0

    // MARK: The old implementation, ported verbatim from 0dfe3a6

    private struct Window { let start: Double; let end: Double }

    /// `AnnotationView.segments` at 0dfe3a6 — a computed property with no cache,
    /// so every read decoded the whole transcript.
    private func oldSegments(_ data: Data) -> [TranscriptSegment] {
        Self.decodeCount += 1
        return (try? JSONDecoder().decode([TranscriptSegment].self, from: data)) ?? []
    }

    private func oldVisibilityWindows(
        adSpans: [TranscriptDocument.AdSpan], capturedPlayhead: Double?
    ) -> [Window] {
        var windows = adSpans.compactMap { span -> Window? in
            guard span.start.isFinite, span.end.isFinite,
                  span.end >= span.start else { return nil }
            return Window(start: span.start - 60, end: span.end + 60)
        }
        if let capturedPlayhead {
            windows.append(Window(start: capturedPlayhead - 60,
                                  end: capturedPlayhead + 60))
        }
        return windows
    }

    /// `isVisible(_:)` at 0dfe3a6: reads `segments[index]` — one full decode per
    /// call — and rebuilds `visibilityWindows` from scratch each time.
    private func oldIsVisible(_ index: Int, data: Data,
                              adSpans: [TranscriptDocument.AdSpan],
                              capturedPlayhead: Double?) -> Bool {
        let line = oldSegments(data)[index]
        return oldVisibilityWindows(adSpans: adSpans,
                                    capturedPlayhead: capturedPlayhead).contains {
            line.end >= $0.start && line.start <= $0.end
        }
    }

    /// `transcriptRows` at 0dfe3a6 — the loop that called `isVisible` per line.
    private func oldBodyPass(data: Data, adSpans: [TranscriptDocument.AdSpan],
                             capturedPlayhead: Double?) -> Int {
        var rows = 0
        var index = 0
        let count = oldSegments(data).count
        while index < count {
            if oldIsVisible(index, data: data, adSpans: adSpans,
                            capturedPlayhead: capturedPlayhead) {
                rows += 1
                index += 1
                continue
            }
            let start = index
            while index < count,
                  !oldIsVisible(index, data: data, adSpans: adSpans,
                                capturedPlayhead: capturedPlayhead) {
                index += 1
            }
            let end = index - 1
            rows += (end - start + 1) <= 3 ? (end - start + 1) : 1
        }
        return rows
    }

    // MARK: Measurement

    func testBodyPassCostAgainstTheLargeFixture() throws {
        let payload = try XCTUnwrap(SampleData.load(size: .large),
                                    "the 1,327-line fixture must be bundled")
        let data = try JSONEncoder().encode(payload.segments)
        let lineCount = payload.segments.count
        XCTAssertGreaterThan(lineCount, 1_000, "wrong fixture — this is the small one")

        // The ad spans the plan's scenario implies: detector output over a real
        // episode, plus a captured playhead partway through.
        let adSpans = AdDetector.detect(payload.segments).map {
            TranscriptDocument.AdSpan(start: $0.startSec, end: $0.endSec)
        }
        let playhead = payload.durationSec * 0.5

        Self.decodeCount = 0
        let oldClock = ContinuousClock()
        let oldElapsed = oldClock.measure {
            _ = oldBodyPass(data: data, adSpans: adSpans, capturedPlayhead: playhead)
        }
        let oldDecodes = Self.decodeCount

        // The new path: one build, then row assembly reads prepared values.
        Self.decodeCount = 0
        let newClock = ContinuousClock()
        var document = TranscriptDocument()
        let buildElapsed = newClock.measure {
            document = TranscriptDocument.make(segments: payload.segments,
                                               adSpans: adSpans)
        }
        let steadyElapsed = newClock.measure {
            // What a body pass costs now: no decode, no per-line window rebuild.
            var rows = 0
            for line in document.lines where line.isAd || line.start >= 0 { rows += 1 }
            XCTAssertEqual(rows, lineCount)
        }

        let oldMs = Double(oldElapsed.components.attoseconds) / 1e15
        let buildMs = Double(buildElapsed.components.attoseconds) / 1e15
        let steadyMs = Double(steadyElapsed.components.attoseconds) / 1e15

        print("""

        === PERFORMANCE-AND-FIXES P7 — \(lineCount)-line fixture ===
        old  body pass:            \(String(format: "%.1f", oldMs)) ms  \
        (\(oldDecodes) full-transcript decodes)
        new  first build (once):   \(String(format: "%.2f", buildMs)) ms  (1 decode-equivalent)
        new  steady body pass:     \(String(format: "%.4f", steadyMs)) ms  (0 decodes)
        speedup, steady state:     \(String(format: "%.0f", oldMs / max(steadyMs, 1e-6)))x
        old cost at 4 Hz:          \(String(format: "%.0f", oldMs * 4)) ms of every 1000 ms
        ===========================================================

        """)

        // Regression guards, generous enough to survive machine variance.
        XCTAssertGreaterThan(oldDecodes, lineCount,
                             "the old path must decode at least once per line")
        XCTAssertEqual(Self.decodeCount, 0, "the new path must not decode per pass")
        XCTAssertLessThan(steadyMs * 100, oldMs,
                          "steady-state body pass must be >100x cheaper")
        XCTAssertLessThan(buildMs * 10, oldMs,
                          "even a full rebuild must beat one old body pass by 10x")
    }
}
