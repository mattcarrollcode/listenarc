import Foundation

/// When to skip an ad. The iPhone and Apple Watch players share it, so an ad
/// is skipped the same way on both.
enum PlaybackSkipPolicy {
    struct Segment: Equatable, Sendable {
        let start: Double
        let end: Double

        var duration: Double { end - start }
    }

    struct Event: Identifiable, Equatable, Sendable {
        let id: UUID
        let from: Double
        let to: Double

        init(id: UUID = UUID(), from: Double, to: Double) {
            self.id = id
            self.from = from
            self.to = to
        }

        var duration: Double { to - from }
    }

    /// Valid segments, sorted, with tiny seams merged.
    static func merged(_ segments: [Segment]) -> [Segment] {
        let sorted = segments
            .filter { $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }
            .sorted { $0.start < $1.start }

        var merged: [Segment] = []
        for segment in sorted {
            guard var previous = merged.last else {
                merged.append(segment)
                continue
            }
            // Manual annotations are transcript-line aligned. Merge a tiny
            // seam so a short annotated tail is not stranded below minSkip.
            if segment.start - previous.end <= 1 {
                previous = Segment(
                    start: min(previous.start, segment.start),
                    end: max(previous.end, segment.end))
                merged[merged.count - 1] = previous
            } else {
                merged.append(segment)
            }
        }
        return merged
    }

    static func target(
        at time: Double,
        segments: [Segment],
        suppressedUntil: Double,
        minimumDuration: Double = 5
    ) -> Double? {
        guard time.isFinite, time > suppressedUntil else { return nil }
        return segments.first { segment in
            segment.duration >= minimumDuration &&
                time >= segment.start && time < segment.end - 0.3
        }?.end
    }
}
