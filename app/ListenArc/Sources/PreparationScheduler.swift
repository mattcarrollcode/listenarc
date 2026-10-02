import Foundation
import SwiftData
import UIKit

extension Notification.Name {
    /// Posted by `PlayerService` when playback starts or stops, so the
    /// playback-window experiment can follow it while the app is backgrounded.
    static let listenArcPlaybackStateDidChange = Notification.Name(
        "ListenArc.PlaybackStateDidChange")
}

/// The single owner of *what* to prepare next (docs/plans/archive/SILENT-BACKGROUND-PREPARATION.md).
///
/// It prepares only what someone asked for, directly or through their
/// settings, in priority order, and starts in each window only the stages
/// that window admits. `Pipeline` (download, transcribe, detect) and
/// `ChapterWorker` (chapters) execute; they no longer decide order.
@MainActor
enum PreparationScheduler {
    enum Tier: Int, Comparable, Sendable, CaseIterable {
        case playing = 1
        case prepareNow = 2
        case queue = 3
        case latest = 4
        /// Chapters for episodes prepared earlier, for example after a
        /// generator change. Never downloads or transcribes anything.
        case finishing = 5

        static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }

        var label: String {
            switch self {
            case .playing: "playing"
            case .prepareNow: "prepare_now"
            case .queue: "queue"
            case .latest: "latest"
            case .finishing: "finishing"
            }
        }
    }

    struct Item {
        let episode: Episode
        let tier: Tier
        /// Lower runs first; comparable across tiers.
        let priority: Int
        /// The next stage the episode needs, or nil when nothing is left.
        let stage: PreparationStage?
    }

    struct ReadinessSummary: Codable, Equatable, Sendable {
        var date: Date
        var ready: Int
        var total: Int
    }

    private static let tierSpan = 1_000_000
    private static var contextProvider: (() -> ModelContext?)?
    private static var pipelineProvider: (() -> Pipeline?)?
    private static var playerProvider: (() -> PlayerService?)?
    private static var playbackGrant: String?
    private static var playbackMeter: BackgroundWindowMeter?
    private static var playbackObserver: NSObjectProtocol?

    static func configure(context: @escaping () -> ModelContext?,
                          pipeline: @escaping () -> Pipeline?,
                          player: @escaping () -> PlayerService?) {
        contextProvider = context
        pipelineProvider = pipeline
        playerProvider = player
        BackgroundRuntime.workCompleted = { updatePlaybackWindow() }
        guard playbackObserver == nil else { return }
        playbackObserver = NotificationCenter.default.addObserver(
            forName: .listenArcPlaybackStateDidChange, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { updatePlaybackWindow() }
        }
    }

    /// Test seam; production reads the player.
    static var playingOverride: String?

    static var playingEpisodeID: String? {
        playingOverride ?? playerProvider?()?.current?.episodeID
    }

    static func isPipeline(_ stage: PreparationStage) -> Bool { stage != .chapters }

    // MARK: What was asked for

    /// Every episode someone asked for, highest priority first, including
    /// ones already fully ready (stage nil) so readiness can be measured.
    static func requested(in context: ModelContext, now: Date = .now) -> [Item] {
        var best: [String: (episode: Episode, tier: Tier, priority: Int)] = [:]
        func offer(_ episode: Episode, _ tier: Tier, _ order: Int) {
            if tier != .playing, tier != .prepareNow, LibrarySyncCoordinator.shared.waitsForPreparedDownload(episode, now: now) { return }
            let id = episode.episodeID
            let priority = tier.rawValue * tierSpan + order
            if let existing = best[id], existing.priority <= priority { return }
            best[id] = (episode, tier, priority)
        }

        if let id = playingEpisodeID, let episode = episode(withID: id, in: context) {
            offer(episode, .playing, 0)
        }

        // Prepare now, plus a request from an older build outside the queue.
        let explicit = FetchDescriptor<Episode>(predicate: #Predicate {
            $0.explicitPreparationAt != nil
                || ($0.preparationRequestedAt != nil && $0.addedToQueueAt == nil)
        })
        let asked = ((try? context.fetch(explicit)) ?? []).sorted {
            ($0.explicitPreparationAt ?? $0.preparationRequestedAt ?? .distantPast)
                < ($1.explicitPreparationAt ?? $1.preparationRequestedAt ?? .distantPast)
        }
        for (order, episode) in asked.enumerated() { offer(episode, .prepareNow, order) }

        // The queue, including episodes a show's "Add new episodes to queue"
        // setting put there, when queued episodes are to be prepared.
        if UserDefaults.standard.bool(forKey: AppDefaults.autoPrepareQueuedEpisodesKey) {
            let queued = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.addedToQueueAt != nil },
                sortBy: [SortDescriptor(\Episode.addedToQueueAt)])
            for (order, episode) in ((try? context.fetch(queued)) ?? []).sorted(by: Episode.queuePrecedes).enumerated() {
                offer(episode, .queue, order)
            }
        }

        // Each playlist's first few episodes, as many as it asks for.
        // Positions, not a count of work: a ready episode keeps its place.
        var order = 0
        // Episodes a playlist keeps on Apple Watch must be fully prepared first.
        for playlist in PlaylistStore.shared.playlists where playlist.kind != .queue
            && max(playlist.prepareAhead, playlist.watchCount) > 0 {
            for episode in PlaylistContents.first(max(playlist.prepareAhead, playlist.watchCount),
                                                  of: playlist, in: context, now: now)
            where PreparationEligibility.allows(episode, now: now) || episode.processing == .ready {
                offer(episode, .latest, order)
                order += 1
            }
        }

        // Per-show "Prepare latest episodes": opt-in, off by default. Only
        // episodes still needing work count toward N, as before.
        var latest: [Episode] = []
        for podcast in (try? context.fetch(FetchDescriptor<Podcast>())) ?? []
        where podcast.isFollowed && podcast.preparesLatestCount > 0 {
            let feedURL = podcast.feedURL
            var descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.podcast?.feedURL == feedURL },
                sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
            // Bounded window rather than the whole back catalogue.
            descriptor.fetchLimit = max(20, podcast.preparesLatestCount * 5)
            latest += ((try? context.fetch(descriptor)) ?? [])
                .filter { PreparationEligibility.allows($0, now: now) }
                .prefix(podcast.preparesLatestCount)
        }
        for (index, episode) in latest.sorted(by: { $0.pubDate > $1.pubDate }).enumerated() {
            offer(episode, .latest, order + index)
        }

        return best.values
            .map { Item(episode: $0.episode, tier: $0.tier, priority: $0.priority,
                        stage: nextStage(for: $0.episode, now: now)) }
            .sorted { $0.priority < $1.priority }
    }

    /// The work to do: requested episodes with a stage left, then chapters for
    /// earlier preparations (bounded).
    static func plan(in context: ModelContext, now: Date = .now,
                     finishingLimit: Int = 20) -> [Item] {
        let asked = requested(in: context, now: now)
        var items = asked.filter { $0.stage != nil }
        let covered = Set(asked.map(\.episode.episodeID))
        let ready = ProcessingState.ready.rawValue
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.processingRaw == ready && !$0.isPlayed },
            sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
        descriptor.fetchLimit = 200
        var order = 0
        for episode in (try? context.fetch(descriptor)) ?? [] where order < finishingLimit {
            guard !covered.contains(episode.episodeID),
                  ChapterPlanner.work(for: episode, now: now) != .none else { continue }
            items.append(Item(episode: episode, tier: .finishing,
                              priority: Tier.finishing.rawValue * tierSpan + order,
                              stage: .chapters))
            order += 1
        }
        return items
    }

    /// Episodes with download, transcription, or ads left, in priority order.
    static func pipelineEpisodes(in context: ModelContext, now: Date = .now) -> [Episode] {
        requested(in: context, now: now)
            .filter { $0.stage.map(isPipeline) ?? false }
            .map(\.episode)
    }

    static func nextStage(for episode: Episode, now: Date = .now) -> PreparationStage? {
        if episode.needsPreparation(now: now) {
            if !episode.isDownloaded { return .download }
            if episode.transcriptJSON?.isEmpty != false
                || episode.transcriptCompleteThrough != nil { return .transcribe }
            return .detect
        }
        if episode.processing == .ready, ChapterPlanner.work(for: episode, now: now) != .none {
            return .chapters
        }
        return nil
    }

    /// For work that arrives outside a plan, such as detection finishing.
    static func priority(of episode: Episode) -> Int {
        if episode.episodeID == playingEpisodeID { return Tier.playing.rawValue * tierSpan }
        if episode.explicitPreparationAt != nil { return Tier.prepareNow.rawValue * tierSpan }
        if episode.addedToQueueAt != nil { return Tier.queue.rawValue * tierSpan }
        return Tier.finishing.rawValue * tierSpan
    }

    // MARK: Acting on the plan

    /// Starts every stage the current window admits, in priority order, and
    /// leaves silent processing requests for the rest (G3). Never submits a
    /// continued-processing task (G4).
    static func reconcile(context: ModelContext, pipeline: Pipeline, reason: String,
                          now: Date = .now) {
        guard !pipeline.libraryTransferSuspended else { return }
        let window = BackgroundRuntime.currentWindow(now: now)
        let items = plan(in: context, now: now)
        var started = 0
        var chapters = 0
        for item in items {
            guard let stage = item.stage else { continue }
            if stage == .chapters {
                pipeline.chapterWork.enqueue(item.episode, priority: item.priority)
                chapters += 1
                continue
            }
            let id = item.episode.episodeID
            guard BackgroundRuntime.admitsNew(stage, episode: id, window: window) else { continue }
            if stage == .download {
                BackgroundDownloader.shared.start(
                    guid: id, legacyGUID: item.episode.guid,
                    from: item.episode.enclosureURL)
            }
            pipeline.process(item.episode, priority: item.priority)
            started += 1
        }
        BackgroundWork.submitProcessingRequests(for: items)
        Diagnostics.emit("scheduler.reconcile", fields: [
            "reason": reason, "window": window.rawValue, "planned": "\(items.count)",
            "started": "\(started)", "chapters": "\(chapters)"])
    }

    /// Runs the chapter work a window admits until none remains or the window
    /// ends. Returns whether none remains.
    static func drainChapters(context: ModelContext, pipeline: Pipeline) async -> Bool {
        for item in plan(in: context) where item.stage == .chapters {
            pipeline.chapterWork.enqueue(item.episode, priority: item.priority)
        }
        pipeline.chapterWork.resume()
        await withTaskCancellationHandler {
            await pipeline.chapterWork.waitUntilIdle()
        } onCancel: {
            Task { @MainActor in pipeline.chapterWork.yieldWindow() }
        }
        return !pipeline.chapterWork.hasPendingWork
    }

    // MARK: Readiness

    /// Audio, transcript, current ads, and chapters — unless this device
    /// cannot make chapters, which no amount of waiting fixes.
    static func isFullyReady(_ episode: Episode, now: Date = .now) -> Bool {
        guard episode.processing == .ready, episode.artifactState.analysisIsCurrent else {
            return false
        }
        return Pipeline.forecast(for: episode).isComplete
    }

    /// The plan's headline measure: of what was asked for, how much is fully
    /// ready (audio, transcript, ads, chapters) when the app is opened.
    @discardableResult
    static func recordReadinessAtOpen(in context: ModelContext, now: Date = .now,
                                      defaults: UserDefaults = .standard) -> ReadinessSummary {
        let items = requested(in: context, now: now)
        var fields: [String: String] = [:]
        var ready = 0
        for tier in [Tier.playing, .prepareNow, .queue, .latest] {
            let members = items.filter { $0.tier == tier }
            let readyCount = members.filter { isFullyReady($0.episode, now: now) }.count
            fields["\(tier.label)_ready"] = "\(readyCount)"
            fields["\(tier.label)_total"] = "\(members.count)"
            ready += readyCount
        }
        let summary = ReadinessSummary(date: now, ready: ready, total: items.count)
        fields["ready"] = "\(ready)"
        fields["total"] = "\(items.count)"
        Diagnostics.emit("readiness.at_open", fields: fields)
        if let data = try? JSONEncoder().encode(summary) {
            defaults.set(data, forKey: AppDefaults.readinessAtOpenKey)
        }
        return summary
    }

    static func lastReadiness(defaults: UserDefaults = .standard) -> ReadinessSummary? {
        guard let data = defaults.data(forKey: AppDefaults.readinessAtOpenKey) else { return nil }
        return try? JSONDecoder().decode(ReadinessSummary.self, from: data)
    }

    // MARK: Scene and playback

    static func sceneDidEnterBackground() {
        BackgroundRuntime.enterBackground()
        updatePlaybackWindow()
    }

    static func sceneDidBecomeActive() {
        BackgroundRuntime.enterForeground()
        updatePlaybackWindow()
    }

    /// On by default: while audio plays in the background, prepare the
    /// playing episode first, then the Queue in order, one episode at a time.
    /// Every window is recorded with its CPU time so the cost can be judged
    /// on device.
    static func updatePlaybackWindow() {
        guard let context = contextProvider?(), let pipeline = pipelineProvider?(),
              let player = playerProvider?() else { return }
        let wanted = UserDefaults.standard.bool(forKey: AppDefaults.prepareWhilePlayingKey)
            && UIApplication.shared.applicationState == .background
            && player.isPlaying
        let target = wanted ? playbackTarget(in: context) : nil
        guard let target else {
            if let grant = playbackGrant {
                playbackGrant = nil
                BackgroundRuntime.endSystemTask(grant)
                playbackMeter?.finish(outcome: wanted ? "drained" : "playback_ended")
                playbackMeter = nil
            }
            return
        }
        if playbackGrant == nil {
            playbackGrant = BackgroundRuntime.beginWindow(.playback, target: target)
            playbackMeter = BackgroundWindowMeter(kind: .playback)
        } else if BackgroundRuntime.playbackTarget != target {
            BackgroundRuntime.retargetPlayback(target)
        } else {
            return
        }
        reconcile(context: context, pipeline: pipeline, reason: "playback")
    }

    /// The playing episode while it still needs work, then the first Queue
    /// episode that does.
    static func playbackTarget(in context: ModelContext) -> String? {
        requested(in: context)
            .first { ($0.tier == .playing || $0.tier == .queue) && $0.stage != nil }?
            .episode.episodeID
    }

    private static func episode(withID id: String, in context: ModelContext) -> Episode? {
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.internalID == id })
        descriptor.fetchLimit = 1
        if let found = (try? context.fetch(descriptor))?.first { return found }
        var legacy = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.internalID == nil && $0.guid == id })
        legacy.fetchLimit = 2
        let matches = (try? context.fetch(legacy)) ?? []
        return matches.count == 1 ? matches[0] : nil
    }
}
