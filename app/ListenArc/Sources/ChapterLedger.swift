import Foundation

/// Durable chapter state: the resumable title ledger, and the reducer that
/// turns publisher and embedded candidates into chapters.

struct ChapterCandidate: Equatable, Codable, Sendable {
    var start: Double
    var title: String
    var sourceChunk: Int
    /// `ChapterKind` raw value: the model's type, or for publisher and
    /// embedded chapters the type covering most of their time.
    var kind: Int? = nil
}

/// Kept so ledgers written by Foundation Models chapters still decode.
struct ChapterRunStats: Codable, Equatable, Sendable {
    var produced = 0
    var filtered = 0
    var malformed = 0
    var recovered = 0
}

/// The durable input to an episode's chapter list. For publisher and
/// embedded chapters it lets a re-detection re-apply ad exclusions and types
/// without fetching again; for the model's chapters it is the title
/// checkpoint, where `nextChunk` counts finished titles.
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
