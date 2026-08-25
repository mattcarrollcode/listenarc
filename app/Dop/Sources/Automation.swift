import Foundation
import SwiftData

enum PlayedRetention: String, CaseIterable, Sendable {
    case immediately
    case oneDay
    case threeDays
    case oneWeek
    case oneMonth
    case oneYear
    case never

    var label: String {
        switch self {
        case .immediately: return "Immediately"
        case .oneDay: return "1 day"
        case .threeDays: return "3 days"
        case .oneWeek: return "1 week"
        case .oneMonth: return "1 month"
        case .oneYear: return "1 year"
        case .never: return "Never"
        }
    }

    var seconds: TimeInterval? {
        switch self {
        case .immediately: return 0
        case .oneDay: return 86_400
        case .threeDays: return 3 * 86_400
        case .oneWeek: return 7 * 86_400
        case .oneMonth: return 30 * 86_400
        case .oneYear: return 365 * 86_400
        case .never: return nil
        }
    }

    static var current: PlayedRetention {
        get {
            guard let raw = UserDefaults.standard.string(forKey: "playedRetention"),
                  let value = PlayedRetention(rawValue: raw) else {
                return .threeDays
            }
            return value
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "playedRetention") }
    }
}

/// Applies the queue and preparation rules from every place episodes enter or
/// change state: feed refresh, OPML import, manual queueing, and app launch.
@MainActor
enum EpisodeAutomation {
    static func retentionLapsed(_ episode: Episode,
                                now: Date = .now) -> Bool {
        guard episode.isPlayed,
              let playedAt = episode.playedAt,
              let retention = PlayedRetention.current.seconds else { return false }
        return now.timeIntervalSince(playedAt) > retention
    }

    /// Remove local artifacts for played episodes whose retention window has
    /// elapsed. Annotations intentionally remain as durable ground truth.
    static func cleanupPlayed(context: ModelContext, keeping currentGUID: String?) {
        let episodes = (try? context.fetch(FetchDescriptor<Episode>())) ?? []
        let now = Date.now
        var changed = false

        // Backfill listening that happened before the played lifecycle existed.
        for episode in episodes where !episode.isPlayed &&
            episode.duration > 0 && episode.playPosition >= 0.9 * episode.duration {
            episode.isPlayed = true
            episode.playedAt = now
            changed = true
        }

        for episode in episodes where episode.guid != currentGUID &&
            retentionLapsed(episode, now: now) {
            if let fileName = episode.localFileName {
                let url = URL.documentsDirectory.appending(path: "audio/\(fileName)")
                try? FileManager.default.removeItem(at: url)
            }
            episode.localFileName = nil
            episode.transcriptJSON = nil

            for segment in Array(episode.adSegments) { context.delete(segment) }
            for chapter in Array(episode.chapters) { context.delete(chapter) }
            episode.processing = .none
            episode.addedToQueueAt = nil
            changed = true
        }

        if changed { try? context.save() }
    }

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
            where episode.processing != .ready && episode.processing != .failed &&
                !episode.isCompleted && !episode.enclosureURL.isEmpty {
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
              episode.processing != .failed,
              !episode.isCompleted,
              !episode.enclosureURL.isEmpty else { return }
        pipeline.process(episode)
    }
}
