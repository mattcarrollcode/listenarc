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

    private static let store = CachedPlayedRetention()

    static var current: PlayedRetention {
        get { store.value }
        set { store.value = newValue }
    }
}

private final class CachedPlayedRetention: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedValue: PlayedRetention

    init() {
        let raw = UserDefaults.standard.string(forKey: "playedRetention")
        cachedValue = PlayedRetention(rawValue: raw ?? "") ?? .threeDays
    }

    var value: PlayedRetention {
        get {
            lock.lock()
            defer { lock.unlock() }
            return cachedValue
        }
        set {
            lock.lock()
            cachedValue = newValue
            lock.unlock()
            UserDefaults.standard.set(newValue.rawValue, forKey: "playedRetention")
        }
    }
}

/// Applies the queue and preparation rules from every place episodes enter or
/// change state: feed refresh, OPML import, manual queueing, and app launch.
@MainActor
enum EpisodeAutomation {
    static func retentionLapsed(_ episode: Episode,
                                now: Date = .now,
                                retention: PlayedRetention? = nil) -> Bool {
        guard episode.isPlayed,
              let playedAt = episode.playedAt,
              let seconds = (retention ?? PlayedRetention.current).seconds else {
            return false
        }
        return now.timeIntervalSince(playedAt) > seconds
    }

    /// Remove local artifacts for played episodes whose retention window has
    /// elapsed. Annotations intentionally remain as durable ground truth.
    static func cleanupPlayed(context: ModelContext, keeping currentGUID: String?,
                              pipeline: Pipeline? = nil) {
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

        if changed {
            Persistence.save(context, operation: "Clean up played episodes", pipeline: pipeline)
        }
    }

    static func queue(_ episode: Episode, context: ModelContext,
                      app: AppModel, pipeline: Pipeline?) {
        guard episode.addedToQueueAt == nil else { return }
        episode.addedToQueueAt = .now
        Persistence.save(context, operation: "Queue episode", pipeline: pipeline)
        prepareIfNeeded(episode, app: app, pipeline: pipeline,
                        userInitiated: true)
    }

    static func removeFromQueue(_ episode: Episode, context: ModelContext,
                                pipeline: Pipeline? = nil) {
        episode.addedToQueueAt = nil
        Persistence.save(context, operation: "Remove episode from queue", pipeline: pipeline)
    }

    static func applyPodcastRules(to podcast: Podcast, newEpisodes: [Episode],
                                  context: ModelContext, app: AppModel?,
                                  pipeline: Pipeline?) {
        if podcast.queuesNewEpisodes {
            for episode in newEpisodes where episode.addedToQueueAt == nil {
                episode.addedToQueueAt = .now
            }
        }

        Persistence.save(context, operation: "Apply podcast automation", pipeline: pipeline)

        if let pipeline, podcast.preparesLatestCount > 0 {
            let latest = podcast.episodes
                .sorted { $0.pubDate > $1.pubDate }
                .prefix(podcast.preparesLatestCount)
            for episode in latest
            where episode.processing != .ready && episode.processing != .failed &&
                !episode.isCompleted && !episode.enclosureURL.isEmpty {
                BackgroundDownloader.shared.start(
                    guid: episode.guid, from: episode.enclosureURL)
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
        let ordered = episodes
            .filter { $0.addedToQueueAt != nil }
            .sorted {
                ($0.addedToQueueAt ?? .distantPast) <
                    ($1.addedToQueueAt ?? .distantPast)
            }
        for episode in ordered {
            prepareIfNeeded(episode, app: app, pipeline: pipeline)
        }
    }

    private static func prepareIfNeeded(_ episode: Episode, app: AppModel,
                                        pipeline: Pipeline?,
                                        userInitiated: Bool = false) {
        guard app.autoPrepareQueuedEpisodes,
              let pipeline,
              episode.processing != .ready,
              episode.processing != .failed,
              !episode.isCompleted,
              !episode.enclosureURL.isEmpty else { return }
        if userInitiated {
            BackgroundWork.prepareNow(episode, pipeline: pipeline)
        } else {
            BackgroundDownloader.shared.start(
                guid: episode.guid, from: episode.enclosureURL)
            pipeline.process(episode)
            BackgroundWork.submitProcessingSoon()
        }
    }
}
