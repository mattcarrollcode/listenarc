import Foundation
import SwiftData

/// Applies the queue and preparation rules from every place episodes enter or
/// change state: feed refresh, OPML import, manual queueing, and app launch.
@MainActor
enum EpisodeAutomation {
    static func queue(_ episode: Episode, context: ModelContext,
                      app: AppModel, pipeline: Pipeline?) {
        guard episode.addedToQueueAt == nil else { return }
        episode.addedToQueueAt = .now
        try? context.save()
        prepareIfNeeded(episode, app: app, pipeline: pipeline)
    }

    static func removeFromQueue(_ episode: Episode, context: ModelContext) {
        episode.addedToQueueAt = nil
        try? context.save()
    }

    static func applyPodcastRules(to podcast: Podcast, newEpisodes: [Episode],
                                  context: ModelContext, app: AppModel?,
                                  pipeline: Pipeline?) {
        if podcast.queuesNewEpisodes {
            for episode in newEpisodes where episode.addedToQueueAt == nil {
                episode.addedToQueueAt = .now
            }
        }

        try? context.save()

        if let pipeline, podcast.preparesLatestCount > 0 {
            let latest = podcast.episodes
                .sorted { $0.pubDate > $1.pubDate }
                .prefix(podcast.preparesLatestCount)
            for episode in latest
            where episode.processing != .ready && !episode.enclosureURL.isEmpty {
                pipeline.process(episode)
            }
        }

        if let app, let pipeline {
            prepareQueuedEpisodes(podcast.episodes, app: app, pipeline: pipeline)
        }
    }

    static func prepareQueuedEpisodes(_ episodes: [Episode], app: AppModel,
                                      pipeline: Pipeline) {
        guard app.autoPrepareQueuedEpisodes else { return }
        for episode in episodes where episode.addedToQueueAt != nil {
            prepareIfNeeded(episode, app: app, pipeline: pipeline)
        }
    }

    private static func prepareIfNeeded(_ episode: Episode, app: AppModel,
                                        pipeline: Pipeline?) {
        guard app.autoPrepareQueuedEpisodes,
              let pipeline,
              episode.processing != .ready,
              !episode.enclosureURL.isEmpty else { return }
        pipeline.process(episode)
    }
}
