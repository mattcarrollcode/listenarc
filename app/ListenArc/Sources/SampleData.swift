#if DEBUG
import Foundation
import SwiftData

/// Loads a sample transcript for the structure model to analyze
/// (`Pipeline.redetect`).
///
/// This exists because the iOS Simulator ships no on-device speech models, so
/// the transcribe step cannot run there. The text is written for this repo (a
/// fictional show with fictional sponsors), because transcripts of real shows
/// are not ours to publish; the timings are those of real SpeechAnalyzer
/// output. Its chapters and ads come from the model the app ships.
enum SampleData {
    static let showTitle = "Sample — Field Notes"
    static let episodeTitle = "Sample episode — synthetic transcript"

    enum Size: Sendable {
        case standard
        case large

        fileprivate var resourceName: String {
            switch self {
            case .standard: return "SampleTranscript"
            case .large: return "SampleTranscriptLarge"
            }
        }
    }

    struct Payload: Decodable {
        let slug: String
        let durationSec: Double
        let segments: [TranscriptSegment]
    }

    static func load(size: Size = .standard) -> Payload? {
        guard let url = Bundle.main.url(forResource: size.resourceName,
                                        withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Payload.self, from: data)
    }

    /// The bundled transcripts have phrase timings only. On-device
    /// transcription always has words, and the structure model was trained
    /// on them, so spread each phrase's time over its words by length.
    static func withWordTimings(_ segment: TranscriptSegment) -> TranscriptSegment {
        guard segment.words == nil, segment.end > segment.start else { return segment }
        let texts = segment.text.split(whereSeparator: \.isWhitespace).map(String.init)
        let total = Double(texts.reduce(0) { $0 + $1.count + 1 })
        guard total > 0 else { return segment }
        var copy = segment
        var cursor = segment.start
        copy.words = texts.map { text in
            let end = min(segment.end, cursor + (segment.end - segment.start) * Double(text.count + 1) / total)
            defer { cursor = end }
            return TranscriptWord(start: cursor, end: max(end, cursor + 0.01), text: text, confidence: nil)
        }
        return copy
    }

    @MainActor
    @discardableResult
    static func install(into context: ModelContext,
                        size: Size = .standard) -> Episode? {
        guard let payload = load(size: size) else { return nil }

        let feed = "listenarc://sample/field-notes"
        let existing = try? context.fetch(
            FetchDescriptor<Podcast>(predicate: #Predicate { $0.feedURL == feed }))
        let podcast: Podcast
        if let found = existing?.first {
            podcast = found
        } else {
            podcast = Podcast(feedURL: feed, title: showTitle, author: "ListenArc",
                              summary: "Sample show — synthetic transcript, no audio.")
            context.insert(podcast)
        }

        let guid = "listenarc-sample-\(payload.slug)"
        let title = payload.slug == "field-notes"
            ? episodeTitle
            : "Sample episode — \(payload.slug) synthetic transcript"
        let episode: Episode
        if let found = podcast.episodes.first(where: { $0.guid == guid }) {
            episode = found
            for segment in Array(episode.adSegments) { context.delete(segment) }
            for chapter in Array(episode.chapters) { context.delete(chapter) }
        } else {
            episode = Episode(
                guid: guid, title: title,
                subtitle: "Chapters and ads below come from the shipping model running on a synthetic transcript.",
                pubDate: .now, duration: payload.durationSec, enclosureURL: "")
            episode.podcast = podcast
            context.insert(episode)
        }

        episode.title = title
        episode.duration = payload.durationSec
        episode.transcriptJSON = try? JSONEncoder().encode(payload.segments.map(withWordTimings))
        episode.transcriptRevision = UUID().uuidString
        episode.transcriptTimebaseVersion = 2
        episode.analysisRevision = nil
        episode.chapterLedgerJSON = nil
        episode.structureJSON = nil
        Persistence.save(context, operation: "Install sample episode")
        return episode
    }
}
#endif
