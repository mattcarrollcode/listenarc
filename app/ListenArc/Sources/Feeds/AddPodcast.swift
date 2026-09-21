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
    pipeline: Pipeline? = nil,
    follow: Bool = true,
    validators: FeedValidators? = nil
) throws -> Podcast {
    Diagnostics.emit("feed.merge", outcome: "started", fields: ["feed_ref": DiagnosticRecorder.shared.reference(feed), "items": "\(parsed.items.count)"])
    // A feed with no playable items is almost always an error page that
    // happened to parse as XML. Never let one become a subscription.
    guard !parsed.items.isEmpty else { throw FeedMergeError.noPlayableEpisodes }
    let existing = try context.fetch(
        FetchDescriptor<Podcast>(predicate: #Predicate { $0.feedURL == feed }))
    let podcast: Podcast
    let insertedPodcast: Bool
    if let found = existing.first {
        podcast = found
        insertedPodcast = false
    } else {
        podcast = Podcast(
            feedURL: feed,
            title: parsed.title,
            author: parsed.author,
            artworkURL: parsed.artworkURL ?? artworkFallback,
            summary: parsed.summary)
        context.insert(podcast)
        insertedPodcast = true
    }
    let podcastSnapshot = PodcastMergeSnapshot(podcast)
    if insertedPodcast { podcast.isFollowed = follow }
    else if follow { podcast.isFollowed = true }
    _ = podcast.ensureStableID()
    if !parsed.title.isEmpty { podcast.title = parsed.title }
    if !parsed.author.isEmpty { podcast.author = parsed.author }
    if !parsed.summary.isEmpty { podcast.summary = parsed.summary }
    if let artwork = parsed.artworkURL ?? artworkFallback, !artwork.isEmpty {
        podcast.artworkURL = artwork
    }
    podcast.lastRefreshedAt = .now
    if let validators { podcast.feedETag = validators.eTag; podcast.feedLastModified = validators.lastModified }

    // One relationship fault/fetch, indexed in memory. The old code issued a
    // global GUID query for every feed item and also collided across feeds.
    let currentEpisodes = podcast.episodes
    var existingByGUID = Dictionary(
        currentEpisodes.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
    var episodeSnapshots: [(Episode, EpisodeMergeSnapshot)] = []
    var newEpisodes: [Episode] = []
    var seen = Set<String>()
    for item in parsed.items {
        guard seen.insert(item.guid).inserted else { continue }
        if let episode = existingByGUID[item.guid] {
            episodeSnapshots.append((episode, EpisodeMergeSnapshot(episode)))
            merge(item, into: episode)
            _ = episode.ensureIdentity(podcast: podcast)
            continue
        }
        let episode = Episode(
            guid: item.guid,
            title: item.title,
            subtitle: item.subtitle,
            pubDate: item.pubDate,
            duration: item.duration,
            enclosureURL: item.enclosureURL,
            enclosureLength: item.enclosureLength)
        applyPublisherChapters(item, to: episode)
        episode.podcast = podcast
        _ = episode.ensureIdentity(podcast: podcast)
        context.insert(episode)
        newEpisodes.append(episode)
        existingByGUID[item.guid] = episode
    }
    do {
        try Persistence.saveRequired(
            context, operation: "Save podcast feed", pipeline: pipeline)
    } catch {
        Diagnostics.emit("feed.merge", outcome: "failed", error: error)
        // Do not roll back the shared context: it may contain unrelated user
        // edits. Restore only the operation's mutations.
        podcastSnapshot.restore(podcast)
        for (episode, snapshot) in episodeSnapshots { snapshot.restore(episode) }
        for episode in newEpisodes { context.delete(episode) }
        if insertedPodcast { context.delete(podcast) }
        throw error
    }
    EpisodeAutomation.applyPodcastRules(
        to: podcast,
        newEpisodes: newEpisodes,
        context: context,
        app: app,
        pipeline: pipeline)
    Diagnostics.emit("feed.merge", outcome: "succeeded", fields: ["feed_ref": DiagnosticRecorder.shared.reference(feed), "inserted": "\(newEpisodes.count)", "merged": "\(episodeSnapshots.count)", "duplicates": "\(parsed.items.count - seen.count)"])
    return podcast
}

enum FeedMergeError: LocalizedError {
    case noPlayableEpisodes
    var errorDescription: String? { "The podcast feed has no playable episodes." }
}

/// Records the publisher's chapter inputs. They are only inputs: the chapter
/// worker applies them when the episode is opened or prepared, so refreshing
/// a large feed never fetches hundreds of chapter files.
private func applyPublisherChapters(_ item: ParsedItem, to episode: Episode) {
    if episode.publisherChaptersURL != item.chaptersURL { episode.publisherChaptersURL = item.chaptersURL }
    let chapters = item.inlineChapters.count >= 2 ? PublisherChapters.encode(item.inlineChapters) : nil
    if episode.publisherChaptersJSON != chapters { episode.publisherChaptersJSON = chapters }
}

private func merge(_ item: ParsedItem, into episode: Episode) {
    if !item.title.isEmpty, episode.title != item.title { episode.title = item.title }
    if episode.subtitle != item.subtitle { episode.subtitle = item.subtitle }
    if episode.pubDate != item.pubDate { episode.pubDate = item.pubDate }
    if episode.enclosureLength != item.enclosureLength { episode.enclosureLength = item.enclosureLength }
    applyPublisherChapters(item, to: episode)
    if episode.assetDurationMeasured != true, item.duration > 0, episode.duration != item.duration {
        episode.duration = item.duration
    }
    guard episode.enclosureURL != item.enclosureURL else {
        if episode.replacementEnclosureURL == item.enclosureURL {
            episode.replacementEnclosureURL = nil
        }
        return
    }
    let hasAssetDerivedState = episode.localFileName != nil
        || episode.transcriptJSON?.isEmpty == false
        || !episode.adSegments.isEmpty
    if hasAssetDerivedState {
        // Keep the current enclosure as the identity of the downloaded or
        // transcribed asset. A deliberate download reprocess adopts the new
        // publisher URL and invalidates all derived work together.
        episode.replacementEnclosureURL = item.enclosureURL
    } else {
        episode.enclosureURL = item.enclosureURL
        episode.replacementEnclosureURL = nil
    }
}

private struct PodcastMergeSnapshot {
    let title: String
    let author: String
    let artworkURL: String?
    let summary: String
    let lastRefreshedAt: Date?
    let stableID: String?
    let isFollowed: Bool
    let feedETag: String?
    let feedLastModified: String?

    init(_ podcast: Podcast) {
        title = podcast.title
        author = podcast.author
        artworkURL = podcast.artworkURL
        summary = podcast.summary
        lastRefreshedAt = podcast.lastRefreshedAt
        stableID = podcast.stableID
        isFollowed = podcast.isFollowed
        feedETag = podcast.feedETag; feedLastModified = podcast.feedLastModified
    }

    func restore(_ podcast: Podcast) {
        podcast.title = title
        podcast.author = author
        podcast.artworkURL = artworkURL
        podcast.summary = summary
        podcast.lastRefreshedAt = lastRefreshedAt
        podcast.stableID = stableID
        podcast.isFollowed = isFollowed
        podcast.feedETag = feedETag; podcast.feedLastModified = feedLastModified
    }
}

private struct EpisodeMergeSnapshot {
    let title: String
    let subtitle: String
    let pubDate: Date
    let duration: Double
    let enclosureURL: String
    let enclosureLength: Int64?
    let replacementEnclosureURL: String?
    let internalID: String?
    let publisherIdentity: String?
    let publisherChaptersURL: String?
    let publisherChaptersJSON: Data?

    init(_ episode: Episode) {
        title = episode.title
        subtitle = episode.subtitle
        pubDate = episode.pubDate
        duration = episode.duration
        enclosureURL = episode.enclosureURL
        enclosureLength = episode.enclosureLength
        replacementEnclosureURL = episode.replacementEnclosureURL
        internalID = episode.internalID
        publisherIdentity = episode.publisherIdentity
        publisherChaptersURL = episode.publisherChaptersURL
        publisherChaptersJSON = episode.publisherChaptersJSON
    }

    func restore(_ episode: Episode) {
        episode.title = title
        episode.subtitle = subtitle
        episode.pubDate = pubDate
        episode.duration = duration
        episode.enclosureURL = enclosureURL
        episode.enclosureLength = enclosureLength
        episode.replacementEnclosureURL = replacementEnclosureURL
        episode.internalID = internalID
        episode.publisherIdentity = publisherIdentity
        episode.publisherChaptersURL = publisherChaptersURL
        episode.publisherChaptersJSON = publisherChaptersJSON
    }
}
