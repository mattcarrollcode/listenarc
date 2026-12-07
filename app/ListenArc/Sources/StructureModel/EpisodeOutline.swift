import AdDetectionCore
import Foundation

/// An episode's structure as its screens draw it: the ads and the chapters
/// around the show, and whether playback will skip each one. The player
/// decides skips itself (`PlayerService.skipSegments`); this mirrors that
/// rule so the timeline, chapter list and header agree with what is heard.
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
    static func of(_ episode: Episode, skipAdsEnabled: Bool, heard: [ClosedRange<Double>] = []) -> EpisodeOutline {
        let types = episode.skipTypes
        let active = Set(episode.activeAdSegments.map(\.persistentModelID))
        let skipsAds = skipAdsEnabled && types.contains(.ad)
        var spans = episode.adSegments
            .filter { $0.override != .notAnAd && $0.start.isFinite && $0.end > $0.start }
            .map { ad in
                Span(start: ad.start, end: ad.end, kind: ChapterKind.ad.rawValue,
                     skipped: skipsAds && active.contains(ad.persistentModelID)
                        && !isHeard(ad.start, ad.end, heard))
            }
        let skipsChapters = episode.chapterTypesMatchAudio
        let chapters = episode.chapters
            .map { (start: $0.start, kind: $0.typeRaw) }
            .filter { $0.start.isFinite }
            .sorted { $0.start < $1.start }
        for (index, chapter) in chapters.enumerated() {
            guard let kind = chapter.kind, kind != ChapterKind.content.rawValue,
                  kind != ChapterKind.ad.rawValue else { continue }
            let end = index + 1 < chapters.count ? chapters[index + 1].start : episode.duration
            guard end > chapter.start else { continue }
            spans.append(Span(start: chapter.start, end: end, kind: kind,
                              skipped: skipsChapters && types.contains(kind: kind)
                                && !isHeard(chapter.start, end, heard)))
        }
        spans.sort { $0.start < $1.start }
        let skipped = PlaybackSkipPolicy.merged(spans.filter(\.skipped).map {
            PlaybackSkipPolicy.Segment(start: $0.start, end: $0.end)
        })
        return EpisodeOutline(spans: spans, skippedSeconds: skipped.reduce(0) { $0 + $1.duration })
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
