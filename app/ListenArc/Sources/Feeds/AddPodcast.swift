import Foundation
import SwiftData

@MainActor
@discardableResult
func addPodcast(
    feed: String,
    parsed: ParsedFeed,
    context: ModelContext,
    artworkFallback: String? = nil,
    app: AppModel? = nil,
    pipeline: Pipeline? = nil
) -> Podcast? {
    // A feed with no playable items is almost always an error page that
    // happened to parse as XML. Never let one become a subscription.
    guard !parsed.items.isEmpty else { return nil }
    let existing = try? context.fetch(
        FetchDescriptor<Podcast>(predicate: #Predicate { $0.feedURL == feed }))
    let podcast: Podcast
    if let found = existing?.first {
        podcast = found
    } else {
        podcast = Podcast(
            feedURL: feed,
            title: parsed.title,
            author: parsed.author,
            artworkURL: parsed.artworkURL ?? artworkFallback,
            summary: parsed.summary)
        context.insert(podcast)
    }
    if podcast.artworkURL == nil {
        podcast.artworkURL = parsed.artworkURL ?? artworkFallback
    }
    podcast.lastRefreshedAt = .now

    var newEpisodes: [Episode] = []
    for item in parsed.items {
        let guid = item.guid
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.guid == guid })
        descriptor.fetchLimit = 1
        guard (try? context.fetch(descriptor))?.isEmpty != false else { continue }
        let episode = Episode(
            guid: item.guid,
            title: item.title,
            subtitle: item.subtitle,
            pubDate: item.pubDate,
            duration: item.duration,
            enclosureURL: item.enclosureURL,
            enclosureLength: item.enclosureLength)
        episode.podcast = podcast
        context.insert(episode)
        newEpisodes.append(episode)
    }
    Persistence.save(context, operation: "Save podcast feed", pipeline: pipeline)
    EpisodeAutomation.applyPodcastRules(
        to: podcast,
        newEpisodes: newEpisodes,
        context: context,
        app: app,
        pipeline: pipeline)
    return podcast
}
