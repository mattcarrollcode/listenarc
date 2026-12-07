import AdDetectionCore
import Foundation

/// One row of the chapter list: a chapter, or back-to-back ads as one break.
struct OutlineRow: Identifiable {
    let chapters: [Chapter]
    let start: Double
    let end: Double
    var id: Double { start }
    var kind: ChapterKind { chapters[0].kind }

    /// An ad break is named by its sponsors: "Ad · U.S. Bank, AT&T".
    var title: String {
        guard kind == .ad else { return chapters[0].displayTitle }
        var seen = Set<String>()
        // An ad whose title is not written yet reads as its type.
        let names = chapters.map(\.title).filter {
            !$0.isEmpty && $0 != ChapterKind.ad.displayName && seen.insert($0).inserted
        }
        return names.isEmpty ? "Ad break" : "Ad · " + names.joined(separator: ", ")
    }

    /// `sorted` by start; each row runs to the next one or `duration`.
    static func rows(_ sorted: [Chapter], duration: Double) -> [OutlineRow] {
        var groups: [[Chapter]] = []
        for chapter in sorted where chapter.start.isFinite {
            if chapter.kind == .ad, let last = groups.last?.last, last.kind == .ad {
                groups[groups.count - 1].append(chapter)
            } else {
                groups.append([chapter])
            }
        }
        return groups.indices.map { index in
            let start = groups[index][0].start
            let end = index + 1 < groups.count ? groups[index + 1][0].start : duration
            return OutlineRow(chapters: groups[index], start: start, end: max(start, end))
        }
    }
}

/// An episode's structure as its screens draw it and the player skips it:
/// the ads and typed chapters, and whether each is skipped. The player
/// (`PlayerService.skipSegments`), the Watch, the timeline and the chapter
/// list all read `plan`, so what is skipped is what the list shows.
struct EpisodeOutline: Equatable {
    struct Span: Equatable, Sendable {
        let start: Double
        let end: Double
        /// `ChapterKind` raw value; ads are 6.
        let kind: Int
        let skipped: Bool

        var group: ChapterKind.Group { (ChapterKind(rawValue: kind) ?? .content).group }
    }

    /// Ads and non-content chapters, sorted by start.
    let spans: [Span]
    /// Time playback will skip, overlaps counted once.
    let skippedSeconds: Double

    static let empty = EpisodeOutline(spans: [], skippedSeconds: 0)

    /// `heard` is what the listener chose to hear in the current playback
    /// ("Don't skip this one").
    @MainActor
    static func of(_ episode: Episode, duration: Double, heard: [ClosedRange<Double>] = []) -> EpisodeOutline {
        let spans = plan(episode, duration: duration).map {
            Span(start: $0.start, end: $0.end, kind: $0.kind,
                 skipped: $0.skipped && !isHeard($0.start, $0.end, heard))
        }
        let skipped = PlaybackSkipPolicy.merged(spans.filter(\.skipped).map {
            PlaybackSkipPolicy.Segment(start: $0.start, end: $0.end)
        })
        return EpisodeOutline(spans: spans, skippedSeconds: skipped.reduce(0) { $0 + $1.duration })
    }

    /// Every ad and typed chapter, skipped where the episode's skip types say.
    ///
    /// The structure model's own chapters carry whole ad breaks, edge to edge,
    /// so with them an ad is skipped as its row shows it: from the break's
    /// first word to the next chapter's, with no gaps between back-to-back
    /// ads. The detector's segments then add only the listener's own marks.
    /// Without those chapters (publisher chapters, other languages, older
    /// analyses) the detected segments are the ads.
    @MainActor
    static func plan(_ episode: Episode, duration: Double) -> [Span] {
        let types = episode.skipTypes
        let matches = episode.chapterTypesMatchAudio
        let sorted = episode.chapters.filter { $0.start.isFinite }.sorted { $0.start < $1.start }
        let modelRows = matches && !sorted.isEmpty
            && sorted.allSatisfy { $0.source == .generated } && sorted.contains { $0.typeRaw != nil }
        let notAds = episode.adSegments.filter { $0.override == .notAnAd }.map { $0.start..<$0.end }
        let skipsAds = types.contains(.ad)

        var spans: [Span] = []
        for row in OutlineRow.rows(sorted, duration: duration)
        where row.kind != .content && row.end > row.start {
            let kind = row.kind.rawValue
            if row.kind == .ad {
                guard modelRows else { continue }
                // A part marked "Not an ad" plays.
                for piece in subtract(row.start..<row.end, notAds) {
                    spans.append(Span(start: piece.lowerBound, end: piece.upperBound, kind: kind,
                                      skipped: skipsAds))
                }
            } else {
                spans.append(Span(start: row.start, end: row.end, kind: kind,
                                  skipped: matches && types.contains(kind: kind)))
            }
        }
        let active = Set(episode.activeAdSegments.map(\.persistentModelID))
        let ads = episode.adSegments.filter {
            $0.override != .notAnAd && $0.start.isFinite && $0.end > $0.start
                && (!modelRows || ($0.source == .user || $0.override == .adjusted) && active.contains($0.persistentModelID))
        }
        spans += ads.map {
            Span(start: $0.start, end: $0.end, kind: ChapterKind.ad.rawValue,
                 skipped: skipsAds && active.contains($0.persistentModelID))
        }
        return spans.sorted { $0.start < $1.start }
    }

    /// `range` without the parts `holes` cover.
    static func subtract(_ range: Range<Double>, _ holes: [Range<Double>]) -> [Range<Double>] {
        var pieces = [range]
        for hole in holes {
            pieces = pieces.flatMap { piece -> [Range<Double>] in
                guard hole.overlaps(piece) else { return [piece] }
                var left: [Range<Double>] = []
                if hole.lowerBound > piece.lowerBound { left.append(piece.lowerBound..<hole.lowerBound) }
                if hole.upperBound < piece.upperBound { left.append(hole.upperBound..<piece.upperBound) }
                return left
            }
        }
        return pieces
    }

    /// Whether most of `start..<end` will be skipped.
    func skips(_ start: Double, _ end: Double) -> Bool {
        guard end > start else { return false }
        let covered = spans.filter(\.skipped).reduce(0.0) {
            $0 + max(0, min(end, $1.end) - max(start, $1.start))
        }
        return covered >= (end - start) / 2
    }

    /// A span the listener chose to hear covers most of this one.
    static func isHeard(_ start: Double, _ end: Double, _ heard: [ClosedRange<Double>]) -> Bool {
        heard.contains { range in
            max(0, min(end, range.upperBound) - max(start, range.lowerBound)) >= (end - start) / 2
        }
    }
}
