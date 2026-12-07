import Foundation

/// Chapter types a listener can skip, as a bit set of the structure model's
/// `ChapterKind` raw values. Ads are skipped by default; the rest only where
/// a show or an episode turns them on.
struct SkipTypes: OptionSet, Codable, Hashable, Sendable {
    let rawValue: Int

    static func kind(_ raw: Int) -> SkipTypes { SkipTypes(rawValue: 1 << raw) }

    static let teaser = kind(0)
    static let intro = kind(1)
    static let promo = kind(3)
    static let housekeeping = kind(4)
    static let outro = kind(5)
    static let ad = kind(6)

    /// The default for every show.
    static let adsOnly: SkipTypes = [.ad]
    /// The choices offered, in display order.
    static let choices: [(type: SkipTypes, raw: Int)] = [
        (.ad, 6), (.promo, 3), (.intro, 1), (.outro, 5), (.teaser, 0), (.housekeeping, 4)]

    func contains(kind raw: Int?) -> Bool {
        guard let raw, (0..<Int.bitWidth - 1).contains(raw) else { return false }
        return contains(.kind(raw))
    }

    /// "Skipped intro": a type's name in a sentence. Nil is an ad.
    static func noun(_ raw: Int?) -> String {
        switch raw {
        case 0: "teaser"
        case 1: "intro"
        case 3: "promo"
        case 4: "housekeeping"
        case 5: "outro"
        default: "ad"
        }
    }
}

/// When to skip. The iPhone and Apple Watch players share it, so a span is
/// skipped the same way on both.
enum PlaybackSkipPolicy {
    struct Segment: Equatable, Sendable {
        let start: Double
        let end: Double
        /// The chapter type skipped; nil for an ad.
        var kind: Int? = nil

        var duration: Double { end - start }
    }

    struct Event: Identifiable, Equatable, Sendable {
        let id: UUID
        let from: Double
        let to: Double
        var kind: Int? = nil

        init(id: UUID = UUID(), from: Double, to: Double, kind: Int? = nil) {
            self.id = id
            self.from = from
            self.to = to
            self.kind = kind
        }

        var duration: Double { to - from }
    }

    /// Chapters of the types in `types` (ads aside: those are the detected
    /// ad segments), each running to the next chapter or the end.
    static func chapterSegments(_ chapters: [(start: Double, kind: Int?)], duration: Double?,
                                types: SkipTypes) -> [Segment] {
        let sorted = chapters.filter { $0.start.isFinite && $0.start >= 0 }.sorted { $0.start < $1.start }
        return sorted.indices.compactMap { index in
            let chapter = sorted[index]
            guard chapter.kind != 6, types.contains(kind: chapter.kind) else { return nil }
            let end = index + 1 < sorted.count ? sorted[index + 1].start : duration
            guard let end, end.isFinite, end > chapter.start else { return nil }
            return Segment(start: chapter.start, end: end, kind: chapter.kind)
        }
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
                    end: max(previous.end, segment.end), kind: previous.kind)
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
        segment(at: time, segments: segments, suppressedUntil: suppressedUntil,
                minimumDuration: minimumDuration)?.end
    }

    static func segment(
        at time: Double,
        segments: [Segment],
        suppressedUntil: Double,
        minimumDuration: Double = 5
    ) -> Segment? {
        guard time.isFinite, time > suppressedUntil else { return nil }
        return segments.first { segment in
            segment.duration >= minimumDuration &&
                time >= segment.start && time < segment.end - 0.3
        }
    }
}
