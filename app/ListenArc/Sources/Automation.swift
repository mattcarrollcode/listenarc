import Foundation
import SwiftData

/// One durable eligibility rule for manual, queue, latest-N, foreground, and
/// background preparation. Adapters select candidates; they do not reinterpret
/// processing or artifact state.
enum PreparationEligibility {
    static func allows(_ episode: Episode, now: Date = .now) -> Bool {
        episode.needsPreparation(now: now)
    }
}

enum PlayedRetention: String, CaseIterable, Sendable {
    static let defaultsKey = "playedRetention"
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

    private static let store = LockedPreference<PlayedRetention>(
        key: defaultsKey,
        load: { defaults, key in
            PlayedRetention(rawValue: defaults.string(forKey: key) ?? "") ?? .threeDays
        },
        save: { value, defaults, key in defaults.set(value.rawValue, forKey: key) })

    static var current: PlayedRetention {
        get { store.value }
        set { store.value = newValue }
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

    /// Evict local audio after the retention window. All logical analysis and
    /// user state survive, including partial transcription checkpoints.
    static func cleanupPlayed(context: ModelContext, keeping currentEpisodeID: String?,
                              pipeline: Pipeline? = nil) {
        let diagnosticSpan = DiagnosticSpan.begin("Automation.cleanupPlayed")
        defer { diagnosticSpan?.end() }
        // Both passes below only ever act on an episode somebody has listened
        // to. Unstarted episodes are the bulk of a library and reading them
        // here was pure launch cost.
        let started = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.isPlayed || $0.playPosition > 0 })
        let episodes = (try? context.fetch(started)) ?? []
        Diagnostics.emit("retention.scan", fields: ["episodes": "\(episodes.count)"])
        let now = Date.now
        do {
            let incomplete = episodes.filter { !$0.isPlayed && $0.duration > 0 &&
                $0.playPosition >= Episode.completionFraction * $0.duration }
            if !incomplete.isEmpty {
                try Persistence.transaction(context, operation: "Backfill completed playback", pipeline: pipeline) {
                    for episode in incomplete { episode.isPlayed = true; episode.playedAt = now }
                }
            }
            let eligible = episodes.filter { $0.episodeID != currentEpisodeID && retentionLapsed($0, now: now) }
            let released = try EpisodeRepository(context: context, pipeline: pipeline).evictLocalAudio(eligible)
            if !released.isEmpty { pipeline?.chapterWork.cancel(released) }
        } catch {
            Diagnostics.emit("retention.cleanup", outcome: "failed", error: error)
        }
    }

    /// Whether a newly queued episode lands at the head of the queue.
    ///
    /// Read from `UserDefaults` rather than `AppModel` because feed refresh
    /// queues episodes from a background task, where no `AppModel` exists.
    static var addsToQueueTop: Bool {
        UserDefaults.standard.bool(forKey: AppDefaults.addToQueueTopKey)
    }

    /// Place episodes in the queue according to that setting.
    ///
    /// `addedToQueueAt` is the queue's ordering key — drag-to-reorder rewrites
    /// exactly these timestamps — so "top" means a timestamp earlier than
    /// everything already queued rather than a second index column that the
    /// two mechanisms would then have to agree about.
    ///
    /// A batch keeps its episodes adjacent and in date order: newest first
    /// when it goes to the top, so the freshest episode is the one reached
    /// first, and oldest first when it is appended, which is the same thing
    /// seen from the other end.
    static func placeInQueue(_ episodes: [Episode], context: ModelContext) {
        let diagnosticSpan = DiagnosticSpan.begin("Automation.placeInQueue")
        defer { diagnosticSpan?.end() }
        let fresh = episodes.filter { $0.addedToQueueAt == nil }
        guard !fresh.isEmpty else { return }
        let atTop = addsToQueueTop
        let ordered = fresh.sorted {
            atTop ? $0.pubDate > $1.pubDate : $0.pubDate < $1.pubDate
        }

        if atTop {
            // One second per episode counting back from the current head, so
            // the whole batch clears it without colliding with each other.
            let head = queueBoundary(in: context, earliest: true) ?? .now
            for (offset, episode) in ordered.enumerated() {
                episode.addedToQueueAt = head.addingTimeInterval(
                    -Double(ordered.count - offset))
            }
        } else {
            // `.now` alone is not enough: drag-to-reorder writes timestamps
            // relative to the moment it ran, so a queue reordered a second ago
            // has a tail in the future of nothing but itself.
            let tail = queueBoundary(in: context, earliest: false)
            let base = max(Date.now, (tail ?? .distantPast).addingTimeInterval(1))
            for (offset, episode) in ordered.enumerated() {
                episode.addedToQueueAt = base.addingTimeInterval(Double(offset))
            }
        }
    }

    /// The first or last queued timestamp, asked of the store rather than
    /// computed by reading the queue into memory.
    private static func queueBoundary(in context: ModelContext,
                                      earliest: Bool) -> Date? {
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.addedToQueueAt != nil },
            sortBy: [SortDescriptor(\Episode.addedToQueueAt,
                                    order: earliest ? .forward : .reverse)])
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first?.addedToQueueAt
    }

    static func queue(_ episode: Episode, context: ModelContext,
                      app: AppModel, pipeline: Pipeline?) {
        let diagnosticSpan = DiagnosticSpan.begin("Automation.queue")
        defer { diagnosticSpan?.end() }
        Diagnostics.emit("queue.add_request", episode: episode.episodeID)
        guard episode.addedToQueueAt == nil else { return }
        do {
            try Persistence.transaction(context, operation: "Queue episode", pipeline: pipeline) {
                placeInQueue([episode], context: context)
                if app.autoPrepareQueuedEpisodes { episode.preparationRequestedAt = .now }
            }
        } catch { return }
        WatchSync.shared.sync()
        // Silent (G4): the scheduler starts what the window admits and leaves
        // processing requests for the rest. Queueing never shows a Live
        // Activity.
        if let pipeline, app.autoPrepareQueuedEpisodes {
            PreparationScheduler.reconcile(context: context, pipeline: pipeline, reason: "queue")
        }
    }

    static func removeFromQueue(_ episode: Episode, context: ModelContext,
                                pipeline: Pipeline? = nil) {
        let diagnosticSpan = DiagnosticSpan.begin("Automation.removeFromQueue")
        defer { diagnosticSpan?.end() }
        Diagnostics.emit("queue.remove_request", episode: episode.episodeID)
        do {
            try Persistence.transaction(context, operation: "Remove episode from queue", pipeline: pipeline) {
                episode.addedToQueueAt = nil
                episode.preparationRequestedAt = nil
            }
        } catch { return }
        WatchSync.shared.sync()
        // Prepare now outranks the queue and survives leaving it.
        if episode.explicitPreparationAt == nil {
            pipeline?.withdrawQueuedPreparation(episode.episodeID)
        }
    }

    static func toggleQueue(_ episode: Episode, context: ModelContext,
                            app: AppModel, pipeline: Pipeline?) {
        if episode.addedToQueueAt == nil {
            queue(episode, context: context, app: app, pipeline: pipeline)
        } else {
            removeFromQueue(episode, context: context, pipeline: pipeline)
        }
    }

    /// Prepare now, or, for an episode already prepared, retry its chapters.
    static func prepareOrRetry(_ episode: Episode, pipeline: Pipeline) {
        if episode.processing == .ready { pipeline.requestChapters(episode, retry: true) }
        else { BackgroundWork.prepareNow(episode, pipeline: pipeline) }
    }

    /// Played leaves the Queue and every playlist that hides played episodes;
    /// unplayed starts again from the beginning.
    static func setPlayed(_ episode: Episode, played: Bool, context: ModelContext, pipeline: Pipeline?) {
        let previous = (episode.isPlayed, episode.playedAt, episode.playPosition, episode.addedToQueueAt)
        do {
            try Persistence.transaction(context, operation: played ? "Mark played" : "Mark unplayed", pipeline: pipeline) {
                episode.isPlayed = played
                episode.playedAt = played ? .now : nil
                episode.playPosition = played ? max(episode.playPosition, episode.duration) : 0
                if played { episode.addedToQueueAt = nil }
            }
        } catch {
            (episode.isPlayed, episode.playedAt, episode.playPosition, episode.addedToQueueAt) = previous
            return
        }
        WatchSync.shared.sync()
    }

    static func applyPodcastRules(to podcast: Podcast, newEpisodes: [Episode],
                                  context: ModelContext, app: AppModel?,
                                  pipeline: Pipeline?) {
        guard podcast.isFollowed else { return }
        let diagnosticSpan = DiagnosticSpan.begin("Automation.applyPodcastRules")
        defer { diagnosticSpan?.end() }
        do {
            try Persistence.transaction(context, operation: "Apply podcast automation", pipeline: pipeline) {
                if podcast.queuesNewEpisodes { placeInQueue(newEpisodes, context: context) }
            }
        } catch { return }

        // Only a show whose rules can add work pays for a plan: it prepares
        // its latest episodes, or new episodes joined a prepared queue. The
        // scheduler starts what the current window admits — in a background
        // refresh, only downloads — and leaves processing requests for the rest.
        let preparesQueue = app?.autoPrepareQueuedEpisodes
            ?? UserDefaults.standard.bool(forKey: AppDefaults.autoPrepareQueuedEpisodesKey)
        let queuedWork = podcast.queuesNewEpisodes && !newEpisodes.isEmpty && preparesQueue
        if let pipeline, podcast.preparesLatestCount > 0 || queuedWork {
            PreparationScheduler.reconcile(context: context, pipeline: pipeline, reason: "feed_rules")
        }
    }
}
