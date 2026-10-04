import Foundation

/// Durable chapter state: the resumable generation ledger, and the reducers
/// that turn its candidates into chapters (excluding ad spans).

struct ChapterCandidate: Equatable, Codable, Sendable {
    var start: Double
    var title: String
    var sourceChunk: Int
}

struct ChapterRunStats: Codable, Equatable, Sendable {
    /// Chunks with usable output from either pass, including "no topic".
    var produced = 0
    var filtered = 0
    var malformed = 0
    /// The subset of `produced` answered by the plain-text retry.
    var recovered = 0
}

/// The durable, model-free input to an episode's chapter list. It lets a
/// re-detection re-apply ad exclusions without another model run, and lets an
/// interrupted generation resume at its next chunk instead of chunk 0.
struct ChapterLedger: Codable, Equatable, Sendable {
    enum Origin: String, Codable, Sendable {
        case generated, publisher, embedded

        var source: ChapterSource {
            switch self {
            case .generated: .generated
            case .publisher: .publisher
            case .embedded: .embedded
            }
        }
    }

    var origin: Origin
    var generatorVersion: Int
    /// Generated: the transcript revision. Publisher: the feed input. Embedded:
    /// the audio asset identity.
    var inputKey: String
    var chunkCount: Int
    var nextChunk: Int
    var candidates: [ChapterCandidate]
    var stats: ChapterRunStats

    var isFinished: Bool { nextChunk >= chunkCount }

    static func external(_ origin: Origin, inputKey: String,
                         chapters: [ExternalChapter]) -> ChapterLedger {
        ChapterLedger(
            origin: origin, generatorVersion: 0, inputKey: inputKey,
            chunkCount: 0, nextChunk: 0,
            candidates: chapters.map {
                ChapterCandidate(start: $0.start, title: $0.title, sourceChunk: -1)
            },
            stats: ChapterRunStats())
    }

    mutating func record(_ result: ChapterChunkResult) {
        switch result {
        case .produced(let found):
            candidates += found
            stats.produced += 1
        case .recovered(let found):
            candidates += found
            stats.produced += 1
            stats.recovered += 1
        case .filtered:
            stats.filtered += 1
        case .malformed:
            stats.malformed += 1
        }
    }

    static func decode(_ data: Data?) -> ChapterLedger? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(ChapterLedger.self, from: data)
    }

    func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(self)
    }
}

/// Planning and progress only need the cursor and provenance. Never construct
/// candidate strings during a scheduler scan. Cache by episode and exact input
/// bytes, so checkpoints/restore/rollback invalidate even at the same length.
struct ChapterLedgerSummary: Decodable {
    let origin: ChapterLedger.Origin
    let generatorVersion: Int
    let inputKey: String
    let chunkCount: Int
    let nextChunk: Int
    var isFinished: Bool { nextChunk >= chunkCount }

    private final class Entry {
        let data: Data
        let summary: ChapterLedgerSummary?
        init(_ data: Data) {
            self.data = data
            summary = try? JSONDecoder().decode(ChapterLedgerSummary.self, from: data)
        }
    }
    @MainActor private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.countLimit = 200
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    @MainActor static func read(_ data: Data?, episodeID: String) -> ChapterLedgerSummary? {
        let key = episodeID as NSString
        guard let data else { cache.removeObject(forKey: key); return nil }
        if let entry = cache.object(forKey: key), entry.data == data { return entry.summary }
        let entry = Entry(data)
        cache.setObject(entry, forKey: key, cost: data.count)
        return entry.summary
    }
}

/// Durable result of the most recent attempt, stored as its raw value in
/// `Episode.chapterOutcome`. Values written by the version-1 generator
/// (`guardrail_refused`, `canceled`) decode as nil; the generator version in
/// the attempt key re-admits those episodes anyway.
enum ChapterOutcome: String, Sendable {
    case complete
    /// The run finished and found nothing usable.
    case empty
    /// Every chunk was filtered or malformed. Deterministic; manual retry only.
    case failed
    case unavailable
    case retryLater = "transient_failure"
}

extension Episode {
    var chapterOutcomeValue: ChapterOutcome? {
        chapterOutcome.flatMap(ChapterOutcome.init(rawValue:))
    }

    var chapterLedger: ChapterLedger? { ChapterLedger.decode(chapterLedgerJSON) }

    @MainActor var chapterLedgerSummary: ChapterLedgerSummary? {
        ChapterLedgerSummary.read(chapterLedgerJSON, episodeID: episodeID)
    }

    /// Inline chapters win over a URL: they need no network.
    var publisherChapterInputKey: String? {
        if let data = publisherChaptersJSON, !data.isEmpty {
            return "psc:" + DiagnosticRedaction.digest(data).prefix(16)
        }
        if let url = publisherChaptersURL, !url.isEmpty { return "json:" + url }
        return nil
    }
}

enum ChapterStitcher {
    static func merge(_ input: [ChapterCandidate],
                      minGapSec: Double) -> [ChapterCandidate] {
        var output: [ChapterCandidate] = []
        for candidate in input.sorted(by: { $0.start < $1.start }) {
            if let last = output.last,
               candidate.start - last.start < minGapSec {
                continue
            }
            output.append(candidate)
        }
        return output
    }
}

/// Turns generated candidates into navigation: no chapter inside a skipped
/// ad, none shorter than two minutes except the last, and one at t=0.
enum ChapterReducer {
    /// At most this many generated chapters per hour of episode.
    static let maximumPerHour: Double = 12

    static func reduce(_ input: [ChapterCandidate],
                       excluding adSpans: [(start: Double, end: Double)],
                       duration: Double? = nil)
        -> [ChapterCandidate] {
        var chapters = input
            .sorted { $0.start < $1.start }
            .filter { $0.start.isFinite && $0.start >= 0 }

        // Remove chapters in known ad spans, and move a chapter immediately
        // after a span to the exact end so the navigation boundary is stable.
        chapters = chapters.compactMap { chapter in
            var chapter = chapter
            for ad in adSpans where ad.start.isFinite && ad.end.isFinite && ad.end > ad.start {
                if chapter.start >= ad.start && chapter.start < ad.end {
                    return nil
                }
                if chapter.start >= ad.end && chapter.start <= ad.end + 5 {
                    chapter.start = ad.end
                }
            }
            return chapter
        }

        chapters = ChapterStitcher.merge(chapters, minGapSec: 45)

        // A short chapter is a local topic change, not a useful navigation
        // destination. Keep the predecessor's title and absorb it into that
        // predecessor; the final chapter is allowed to be short.
        var reduced: [ChapterCandidate] = []
        for (index, chapter) in chapters.enumerated() {
            if let previous = reduced.last,
               chapter.start - previous.start < 120,
               index < chapters.count - 1 {
                continue
            }
            reduced.append(chapter)
        }

        // No real candidate means no chapters: a synthetic Introduction alone
        // is not a result.
        guard let first = reduced.first else { return [] }
        if first.start <= 120 {
            // A first topic within two minutes of the start is the opening.
            // Give it t=0 and keep its real title.
            reduced[0].start = 0
        } else {
            reduced.insert(ChapterCandidate(start: 0, title: "Introduction",
                                            sourceChunk: -1), at: 0)
        }

        if let duration { reduced = capDensity(reduced, duration: duration) }

        return reduced.map { chapter in
            var chapter = chapter
            let trimmed = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            chapter.title = String((trimmed.isEmpty ? "Untitled" : trimmed).prefix(80))
            return chapter
        }
    }

    /// The 8–12 per hour target's upper bound: merge the shortest section into
    /// its predecessor (keeping the predecessor's title) until few enough
    /// remain. Nothing is split to reach the lower bound.
    static func capDensity(_ chapters: [ChapterCandidate], duration: Double) -> [ChapterCandidate] {
        guard duration.isFinite, duration > 0 else { return chapters }
        // A publisher-supplied duration may exceed Int even when finite.
        // A cap above the candidate count cannot remove any chapters.
        let desiredLimit = (duration / 3_600 * maximumPerHour).rounded(.up)
        guard desiredLimit < Double(chapters.count) else { return chapters }
        let limit = max(1, Int(desiredLimit))
        var chapters = chapters
        while chapters.count > limit {
            let lengths = chapters.indices.map { index in
                (index + 1 < chapters.count ? chapters[index + 1].start : duration) - chapters[index].start
            }
            // The opening chapter at 0 absorbs its successor rather than vanishing.
            let shortest = lengths.indices.min { lengths[$0] < lengths[$1] } ?? 0
            chapters.remove(at: max(1, shortest))
        }
        return chapters
    }
}

/// Publisher and embedded chapters are exact, so they are never merged or
/// retitled. A start inside a skipped ad is dropped only while at least two
/// chapters remain.
enum ExternalChapterReducer {
    static func reduce(_ input: [ChapterCandidate],
                       excluding adSpans: [(start: Double, end: Double)])
        -> [ChapterCandidate] {
        let sorted = input.sorted { $0.start < $1.start }
        let kept = sorted.filter { chapter in
            !adSpans.contains {
                $0.start.isFinite && $0.end > $0.start
                    && chapter.start >= $0.start && chapter.start < $0.end
            }
        }
        return kept.count >= 2 ? kept : sorted
    }
}

/// Chapter stepping shared by the player screen and Now Playing.
enum ChapterNavigation {
    /// The chapter containing `time`. The first chapter also owns any time
    /// before its start.
    static func index(at time: Double, starts: [Double]) -> Int? {
        guard !starts.isEmpty, time.isFinite else { return nil }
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
        return max(0, lower - 1)
    }

    static func nextStart(after time: Double, in starts: [Double]) -> Double? {
        starts.first { $0 > time + 0.5 }
    }

    /// Restarts the current chapter, or steps back one when already within
    /// `restartWindow` of its start: the convention of every media player.
    static func previousStart(before time: Double, in starts: [Double],
                              restartWindow: Double = 3) -> Double? {
        guard let index = index(at: time, starts: starts) else { return nil }
        if time - starts[index] > restartWindow { return starts[index] }
        return index > 0 ? starts[index - 1] : starts[index]
    }
}
