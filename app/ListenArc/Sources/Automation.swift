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

    /// Remove local artifacts for played episodes whose retention window has
    /// elapsed. Annotations intentionally remain as durable ground truth.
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
        var changed = false

        // Backfill listening that happened before the played lifecycle existed.
        for episode in episodes where !episode.isPlayed &&
            episode.duration > 0 &&
                episode.playPosition >= Episode.completionFraction * episode.duration {
            episode.isPlayed = true
            episode.playedAt = now
            changed = true
        }

        for episode in episodes where episode.episodeID != currentEpisodeID &&
            retentionLapsed(episode, now: now) {
            Diagnostics.emit("retention.cleanup", episode: episode.episodeID,
                             fields: ["audio_present": "\(episode.localFileName != nil)", "transcript_present": "\(episode.transcriptJSON != nil)"])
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
            episode.transcriptCompleteThrough = nil
            episode.preparationRequestedAt = nil
            changed = true
        }

        if changed {
            Persistence.save(context, operation: "Clean up played episodes", pipeline: pipeline)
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
        placeInQueue([episode], context: context)
        // Only when the queue actually promises preparation. The durable
        // intent marker is read by `pendingEpisodes` *outside* the
        // `autoPrepareQueuedEpisodes` gate — that is the point of it, so an
        // explicit tap cannot be forgotten — which means setting it here
        // unconditionally would prepare every queued episode for someone who
        // had deliberately turned that setting off.
        if app.autoPrepareQueuedEpisodes {
            episode.preparationRequestedAt = .now
        }
        Persistence.save(context, operation: "Queue episode", pipeline: pipeline)
        if prepareIfNeeded(episode, app: app, pipeline: pipeline) {
            BackgroundWork.continueForegroundPreparations(userInitiated: true)
        }
    }

    static func removeFromQueue(_ episode: Episode, context: ModelContext,
                                pipeline: Pipeline? = nil) {
        let diagnosticSpan = DiagnosticSpan.begin("Automation.removeFromQueue")
        defer { diagnosticSpan?.end() }
        Diagnostics.emit("queue.remove_request", episode: episode.episodeID)
        episode.addedToQueueAt = nil
        episode.preparationRequestedAt = nil
        Persistence.save(context, operation: "Remove episode from queue", pipeline: pipeline)
    }

    static func toggleQueue(_ episode: Episode, context: ModelContext,
                            app: AppModel, pipeline: Pipeline?) {
        if episode.addedToQueueAt == nil {
            queue(episode, context: context, app: app, pipeline: pipeline)
        } else {
            removeFromQueue(episode, context: context, pipeline: pipeline)
        }
    }

    static func applyPodcastRules(to podcast: Podcast, newEpisodes: [Episode],
                                  context: ModelContext, app: AppModel?,
                                  pipeline: Pipeline?) {
        let diagnosticSpan = DiagnosticSpan.begin("Automation.applyPodcastRules")
        defer { diagnosticSpan?.end() }
        if podcast.queuesNewEpisodes {
            placeInQueue(newEpisodes, context: context)
        }

        Persistence.save(context, operation: "Apply podcast automation", pipeline: pipeline)

        if let pipeline, podcast.preparesLatestCount > 0 {
            let feedURL = podcast.feedURL
            var descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.podcast?.feedURL == feedURL },
                sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
            descriptor.fetchLimit = podcast.preparesLatestCount
            let latest = (try? context.fetch(descriptor)) ?? []
            var startedAny = false
            for episode in latest where PreparationEligibility.allows(episode) {
                BackgroundWork.startPreparation(
                    episode, pipeline: pipeline, scheduleContinuation: false)
                startedAny = true
            }
            // A feed refresh that turns up new work is exactly when a
            // BGProcessing successor should be queued to finish it.
            if startedAny { BackgroundWork.continueForegroundPreparations() }
        }

        if let app, let pipeline {
            let feedURL = podcast.feedURL
            let descriptor = FetchDescriptor<Episode>(predicate: #Predicate {
                $0.podcast?.feedURL == feedURL && $0.addedToQueueAt != nil
            })
            prepareQueuedEpisodes(
                (try? context.fetch(descriptor)) ?? [], app: app, pipeline: pipeline)
        }
    }

    static func prepareQueuedEpisodes(_ episodes: [Episode], app: AppModel,
                                      pipeline: Pipeline) {
        let diagnosticSpan = DiagnosticSpan.begin("Automation.prepareQueuedEpisodes")
        defer { diagnosticSpan?.end() }
        guard app.autoPrepareQueuedEpisodes else { return }
        let ordered = episodes
            .filter { $0.addedToQueueAt != nil }
            .sorted {
                ($0.addedToQueueAt ?? .distantPast) <
                    ($1.addedToQueueAt ?? .distantPast)
            }
        var startedAny = false
        for episode in ordered {
            startedAny = prepareIfNeeded(episode, app: app,
                                         pipeline: pipeline) || startedAny
        }
        // One submission for the whole pass. `submit` is an XPC round trip on
        // the main actor and a repeat only replaces the pending request, so
        // submitting per episode costs a launch stutter and buys nothing.
        if startedAny { BackgroundWork.continueForegroundPreparations() }
    }

    /// Foreground catch-up receives `BackgroundWork.pendingEpisodes`, which
    /// includes explicit requests and latest-N work as well as queue rows. Do
    /// not narrow that list back to the queue here: G2 promises that any
    /// runtime grant works on everything pending.
    static func preparePendingEpisodes(_ episodes: [Episode], pipeline: Pipeline) {
        let diagnosticSpan = DiagnosticSpan.begin("Automation.preparePendingEpisodes")
        defer { diagnosticSpan?.end() }
        var startedAny = false
        for episode in episodes where PreparationEligibility.allows(episode) {
            BackgroundWork.startPreparation(
                episode, pipeline: pipeline, scheduleContinuation: false)
            startedAny = true
        }
        if startedAny { BackgroundWork.continueForegroundPreparations() }
    }

    @discardableResult
    private static func prepareIfNeeded(_ episode: Episode, app: AppModel,
                                        pipeline: Pipeline?) -> Bool {
        let diagnosticSpan = DiagnosticSpan.begin("Automation.prepareIfNeeded")
        defer { diagnosticSpan?.end() }
        Diagnostics.emit("automation.eligibility", episode: episode.episodeID,
                         fields: ["enabled": "\(app.autoPrepareQueuedEpisodes)", "pipeline_available": "\(pipeline != nil)", "allowed": "\(PreparationEligibility.allows(episode))", "failure_count": "\(episode.preparationFailureCount ?? 0)", "state": "\(episode.processing)"])
        guard app.autoPrepareQueuedEpisodes,
              let pipeline,
              PreparationEligibility.allows(episode) else { return false }
        // G2 — whenever the app has runtime, it works on everything pending.
        // The common entry point gives this foreground-started preparation the
        // slot-0 drainer; explicit Prepare taps add slot 1 in `prepareNow`.
        BackgroundWork.startPreparation(
            episode, pipeline: pipeline, scheduleContinuation: false)
        return true
    }
}
