import Foundation
import SwiftData

/// Loads a real `SpeechAnalyzer` transcript captured during benchmarking and
/// runs the real ported detector over it.
///
/// This exists because the iOS Simulator ships no on-device speech models, so
/// the transcribe step cannot run there. Nothing here is synthetic: the
/// transcript is genuine SpeechAnalyzer output and the ad segments are
/// produced by the same `AdDetector` the app uses in production. Only the
/// audio is absent.
enum SampleData {
    static let showTitle = "Sample — Indicator (benchmark)"
    static let episodeTitle = "Sample episode — benchmark transcript"

    struct Payload: Decodable {
        let slug: String
        let durationSec: Double
        let segments: [TranscriptSegment]
    }

    static func load() -> Payload? {
        guard let url = Bundle.main.url(forResource: "SampleTranscript",
                                        withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Payload.self, from: data)
    }

    @MainActor
    @discardableResult
    static func install(into context: ModelContext) -> Episode? {
        guard let payload = load() else { return nil }

        let feed = "listenarc://sample/indicator"
        let existing = try? context.fetch(
            FetchDescriptor<Podcast>(predicate: #Predicate { $0.feedURL == feed }))
        let podcast: Podcast
        if let found = existing?.first {
            podcast = found
        } else {
            podcast = Podcast(feedURL: feed, title: showTitle, author: "NPR",
                              summary: "Benchmark sample — real transcript, no audio.")
            context.insert(podcast)
        }

        let guid = "listenarc-sample-indicator"
        let episode: Episode
        if let found = podcast.episodes.first(where: { $0.guid == guid }) {
            episode = found
            for segment in episode.adSegments { context.delete(segment) }
        } else {
            episode = Episode(
                guid: guid, title: episodeTitle,
                subtitle: "Ad segments below come from the shipping detector running on a real on-device transcript.",
                pubDate: .now, duration: payload.durationSec, enclosureURL: "")
            episode.podcast = podcast
            context.insert(episode)
        }

        episode.transcriptJSON = try? JSONEncoder().encode(payload.segments)
        for block in AdDetector.detect(payload.segments) {
            let segment = AdSegment(start: block.startSec, end: block.endSec,
                                    evidence: block.evidence)
            segment.episode = episode
            context.insert(segment)
        }
        episode.processing = .ready
        try? context.save()
        return episode
    }
}
