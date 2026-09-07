import Foundation

/// Everything the transcript screens need, computed once per screen instead of
/// once per row per frame. Built off the main actor; consumed as a plain value.
struct TranscriptDocument: Sendable, Equatable {
    struct Line: Sendable, Equatable, Identifiable {
        let id: Int
        let start: Double
        let end: Double
        let text: String
        let timestamp: String
        let isAd: Bool
    }

    struct AdSpan: Sendable, Equatable {
        let start: Double
        let end: Double
    }

    var lines: [Line] = []
    var starts: [Double] = []

    var isEmpty: Bool { lines.isEmpty }

    /// SwiftData models stay on the main actor. Snapshot their small inputs
    /// there, then do the JSON decode and merge away from the render path.
    @MainActor
    static func make(episode: Episode) async -> TranscriptDocument {
        let diagnosticSpan = DiagnosticSpan.begin("TranscriptDocument.make")
        defer { diagnosticSpan?.end() }
        let transcriptJSON = episode.transcriptJSON
        let adSpans = episode.activeAdSegments.map {
            AdSpan(start: $0.start, end: $0.end)
        }
        return await Task.detached(priority: .userInitiated) {
            TranscriptDocument.make(transcriptJSON: transcriptJSON, adSpans: adSpans)
        }.value
    }

    /// Pure construction hook used by the detached builder and by logic tests.
    nonisolated static func make(transcriptJSON: Data?,
                                 adSpans: [AdSpan]) -> TranscriptDocument {
        let diagnosticSpan = DiagnosticSpan.begin("TranscriptDocument.make")
        defer { diagnosticSpan?.end() }
        guard let transcriptJSON,
              let segments = try? JSONDecoder().decode(
                [TranscriptSegment].self, from: transcriptJSON) else {
            return TranscriptDocument()
        }
        return make(segments: segments, adSpans: adSpans)
    }

    /// The transcript and ad spans are both ordered by time. Keeping the
    /// furthest ad end seen so far makes the old boundary-tolerant containment
    /// predicate a single O(n + m) pass instead of a scan for every line.
    nonisolated static func make(segments: [TranscriptSegment],
                                 adSpans: [AdSpan]) -> TranscriptDocument {
        let diagnosticSpan = DiagnosticSpan.begin("TranscriptDocument.make")
        defer { diagnosticSpan?.end() }
        let sortedSpans = adSpans
            .filter { $0.start.isFinite && $0.end.isFinite && $0.end >= $0.start }
            .sorted { $0.start < $1.start }

        let epsilon = 0.01
        var nextSpan = 0
        var furthestEnd = -Double.infinity
        var lines: [Line] = []
        lines.reserveCapacity(segments.count)

        for (index, segment) in segments.enumerated() {
            while nextSpan < sortedSpans.count,
                  sortedSpans[nextSpan].start <= segment.start + epsilon {
                furthestEnd = max(furthestEnd, sortedSpans[nextSpan].end)
                nextSpan += 1
            }

            lines.append(Line(
                id: index,
                start: segment.start,
                end: segment.end,
                text: segment.text,
                timestamp: formatTime(segment.start),
                isAd: furthestEnd >= segment.end - epsilon))
        }

        return TranscriptDocument(lines: lines, starts: lines.map(\.start))
    }

    /// Return the line containing `time`. A timestamp in a silence gap has no
    /// current line, so the preceding candidate is rejected after the search.
    func lineIndex(at time: Double) -> Int? {
        guard let candidate = searchIndex(at: time) else { return nil }
        guard time < lines[candidate].end else { return nil }
        return lines[candidate].id
    }

    /// The line to *show* for `time`. Unlike `lineIndex(at:)` this never
    /// returns nil for a non-empty document: a playhead resting in a silence
    /// gap, or before the first line, still has somewhere sensible to scroll.
    func nearestLineIndex(at time: Double) -> Int? {
        guard !lines.isEmpty else { return nil }
        guard time.isFinite else { return lines[0].id }
        return lines[searchIndex(at: time) ?? 0].id
    }

    /// Index of the last line starting at or before `time`, or nil when `time`
    /// precedes the first line.
    private func searchIndex(at time: Double) -> Int? {
        guard !lines.isEmpty, time.isFinite else { return nil }

        var lower = 0
        var upper = starts.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if starts[middle] <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }

        return lower > 0 ? lower - 1 : nil
    }
}
