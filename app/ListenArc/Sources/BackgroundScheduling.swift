import Foundation
import BackgroundTasks
import SwiftData
import UIKit

// MARK: - Background processing

/// Owns the app's `BGTaskScheduler` requests and launch handlers. What to
/// prepare, and in which order, is `PreparationScheduler`'s; this type only
/// asks iOS for windows and spends them (docs/plans/archive/SILENT-BACKGROUND-PREPARATION.md).
///
/// Nothing here shows system UI. There are no continued-processing tasks: a
/// preparation someone leaves mid-way continues in the leaving grace window,
/// then while charging, or when the app is next opened (G4).
@MainActor
enum BackgroundWork {
    private static var pipelineProvider: (() -> Pipeline?)?
    private static var contextProvider: (() -> ModelContext?)?
    private static var registered = false
    private static var registeredProcessing: Set<String> = []
    private static var registeredRefresh = false
    private static var registeredRetired: [String] = []
    /// Where earlier builds kept their continued-processing slot assignments.
    private static let retiredSlotsKey = "continuedProcessingSlots"

    /// How soon a feed refresh may run again. iOS still decides when.
    static let refreshInterval: TimeInterval = 60 * 60

    /// Test seam: sees every request the app would submit, before the
    /// registration check.
    static var submissionObserver: ((BGTaskRequest) -> Void)?

    static var launchHandlersRegistered: Bool { registered }
    static var registeredProcessingIdentifiers: Set<String> { registeredProcessing }
    /// Retired continued-processing identifiers with a no-op handler.
    static var registeredRetiredSlots: [String] { registeredRetired }

    /// SwiftUI constructs the app and store before UIApplication finishes
    /// launching. Capture providers here; the delegate registers the handlers.
    static func configure(pipeline: @escaping () -> Pipeline?,
                          context: @escaping () -> ModelContext?) {
        pipelineProvider = pipeline
        contextProvider = context
    }

    /// Called only from AppDelegate.didFinishLaunching. All launch handlers
    /// must exist before that method returns, including on a background relaunch.
    static func registerLaunchHandlers() {
        guard !registered else { return }
        registered = true

        // `register` reports whether the handler was actually installed, and
        // submitting a permitted identifier that has none raises
        // NSInternalInconsistencyException from inside BGTaskScheduler —
        // uncatchable, and fatal — so every result is checked, and `submit`
        // refuses identifiers that did not register.
        //
        // Every handler runs *synchronously* on the main queue. A launch
        // handler that returns before assigning `expirationHandler` gets its
        // task marked complete and unsuccessful at once, and `using: .main`
        // is what makes the synchronous main-actor call legal.
        for identifier in BackgroundIdentifiers.processingIdentifiers {
            let installed = BGTaskScheduler.shared.register(
                forTaskWithIdentifier: identifier, using: .main
            ) { task in
                guard let task = task as? BGProcessingTask else { return }
                MainActor.assumeIsolated { handleProcessing(task) }
            }
            if installed { registeredProcessing.insert(identifier) }
        }
        registeredRefresh = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundIdentifiers.refresh, using: .main
        ) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            MainActor.assumeIsolated { handleRefresh(task) }
        }
        // An earlier build may have left a continued-processing request
        // pending. iOS terminates an app that is handed a task it has no
        // handler for, so these stay registered for one release and complete
        // at once, with nothing run and nothing shown.
        registeredRetired = BackgroundIdentifiers.retiredContinuedSlots.filter { identifier in
            BGTaskScheduler.shared.register(
                forTaskWithIdentifier: identifier, using: .main
            ) { task in
                Diagnostics.emit("scheduler.launch", outcome: "skipped", fields: [
                    "identifier": task.identifier, "kind": "retired"])
                task.setTaskCompleted(success: true)
            }
        }
        for identifier in BackgroundIdentifiers.retiredContinuedSlots {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
        UserDefaults.standard.removeObject(forKey: retiredSlotsKey)

        if registeredProcessing.count < BackgroundIdentifiers.processingIdentifiers.count
            || !registeredRefresh {
            // Not fatal: everything these tasks do also happens in the
            // foreground. Worth a line, because it removes background
            // catch-up for the life of the process.
            Diagnostics.emit("scheduler.register", outcome: "failed", fields: [
                "processing": registeredProcessing.sorted().joined(separator: ","),
                "refresh": "\(registeredRefresh)"])
        }
        Diagnostics.emit("scheduler.register", outcome: "succeeded", fields: [
            "processing": "\(registeredProcessing.count)", "refresh": "\(registeredRefresh)",
            "retired": "\(registeredRetired.count)"])
    }

    /// Every `BGTaskScheduler.submit` in the app goes through here.
    ///
    /// A refused submission is never worth more than a log line — the
    /// foreground does the same work — but it has to *be* a refusal. For an
    /// identifier the Info.plist permits but no launch handler is registered
    /// for, `submit` raises `NSInternalInconsistencyException` and the process
    /// is gone, so unregistered identifiers never reach it.
    @discardableResult
    private static func submit(_ request: BGTaskRequest, describedAs what: String) -> Bool {
        submissionObserver?(request)
        let identifier = request.identifier
        guard registeredProcessing.contains(identifier)
                || (identifier == BackgroundIdentifiers.refresh && registeredRefresh) else {
            return false
        }
        let requestID = DiagnosticRecorder.shared.isEnabled ? UUID().uuidString : "not_captured"
        Diagnostics.emit("scheduler.submit", outcome: "started", fields: ["identifier": identifier,
            "request_id": requestID, "kind": what, "earliest": request.earliestBeginDate?.description ?? "unspecified",
            "network": (request as? BGProcessingTaskRequest).map { "\($0.requiresNetworkConnectivity)" } ?? "unspecified",
            "power": (request as? BGProcessingTaskRequest).map { "\($0.requiresExternalPower)" } ?? "unspecified"])
        do {
            try BGTaskScheduler.shared.submit(request)
            Diagnostics.emit("scheduler.submit", outcome: "succeeded", fields: ["identifier": identifier, "request_id": requestID, "meaning": "accepted_not_launched"])
            return true
        } catch {
            Diagnostics.emit("scheduler.submit", outcome: "refused", fields: ["identifier": identifier, "request_id": requestID], error: error)
            return false
        }
    }

    /// The app is leaving the screen: start what the leaving grace window
    /// admits, leave processing requests for the rest, and keep feeds fresh.
    static func scheduleAll() {
        if let context = contextProvider?(), let pipeline = pipelineProvider?() {
            PreparationScheduler.reconcile(context: context, pipeline: pipeline, reason: "background")
        } else {
            submitProcessingRequests()
        }
        scheduleRefresh()
        logPendingRequests()
    }

    private static func scheduleRefresh() {
        let request = BGAppRefreshTaskRequest(identifier: BackgroundIdentifiers.refresh)
        request.earliestBeginDate = Date(timeIntervalSinceNow: refreshInterval)
        submit(request, describedAs: "Feed refresh")
    }

    /// Leaves silent processing requests for the work `items` still needs (G3).
    ///
    /// Two requests, both kept pending while there is work, because iOS
    /// schedules them differently: one waits for power, the other only for
    /// idle. "Only while charging" withdraws the second. On battery, chapters
    /// run last and a Foundation Models rate limit only pauses them.
    static func submitProcessingRequests(for items: [PreparationScheduler.Item]) {
        let stages = items.compactMap(\.stage)
        guard !stages.isEmpty else {
            // Nothing to do: withdraw rather than wake the app for nothing.
            for identifier in BackgroundIdentifiers.processingIdentifiers {
                BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            }
            return
        }
        let network = items.contains { item in
            switch item.stage {
            case .download?, .transcribe?:
                // Audio, or speech assets that may still need installing.
                return true
            case .chapters?:
                if case .publisher(let key) = ChapterPlanner.work(for: item.episode) {
                    return !key.hasPrefix("psc:")
                }
                return false
            default:
                return false
            }
        }
        submitProcessing(BackgroundIdentifiers.processingOnPower, onPower: true, network: network)
        let chargingOnly = UserDefaults.standard.bool(forKey: AppDefaults.prepareOnlyWhileChargingKey)
        if !chargingOnly {
            submitProcessing(BackgroundIdentifiers.processing, onPower: false, network: network)
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundIdentifiers.processing)
        }
    }

    /// For callers without a plan at hand.
    static func submitProcessingRequests() {
        guard let context = contextProvider?() else { return }
        submitProcessingRequests(for: PreparationScheduler.plan(in: context))
    }

    private static func submitProcessing(_ identifier: String, onPower: Bool, network: Bool) {
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresExternalPower = onPower
        request.requiresNetworkConnectivity = network
        submit(request, describedAs: onPower ? "Processing on power" : "Processing")
    }

    /// Called when a background URL session has finished delivering a batch of
    /// events, including on a relaunch into the background with no scene.
    ///
    /// Attaching the file is the half that has to happen right now: the
    /// downloader leaves the guid in its in-flight list until the store
    /// records the filename. The window then starts the next downloads — the
    /// only stage it admits — and leaves processing requests for the rest.
    static func resumeAfterBackgroundDownloads() {
        Diagnostics.emit("download.handoff", outcome: "started")
        guard let context = contextProvider?() else { return }
        let grant = BackgroundRuntime.beginWindow(.downloadDelivery)
        let meter = BackgroundWindowMeter(kind: .downloadDelivery)
        let pipeline = pipelineProvider?()
        let reconciled = reconcileDownloads(in: context, pipeline: pipeline)
        let plan = PreparationScheduler.plan(in: context)
        Diagnostics.emit("download.reconciliation", fields: [
            "attached": "\(reconciled)", "pending": "\(plan.count)"])
        chainDownloadDelivery(reconciled: reconciled, hasPending: !plan.isEmpty) {
            if let pipeline {
                PreparationScheduler.reconcile(
                    context: context, pipeline: pipeline, reason: "download_delivery")
            } else {
                submitProcessingRequests(for: plan)
            }
        }
        meter.finish(outcome: reconciled ? "attached" : "delivered")
        BackgroundRuntime.endSystemTask(grant)
    }

    /// Streaming downloads also become durable audio even when no preparation
    /// job was waiting for them. Failed saves keep the transfer mapping for retry.
    static func resumeAfterProgressiveDownload() {
        guard let context = contextProvider?() else { return }
        let pipeline = pipelineProvider?()
        if reconcileDownloads(in: context, pipeline: pipeline), let pipeline {
            PreparationScheduler.reconcile(context: context, pipeline: pipeline,
                                           reason: "progressive_download")
        }
    }

    /// The false reconciliation result is only "nothing was attached here."
    /// In the suspended-but-alive path it is positive evidence of work: the
    /// waiting continuation already took delivery and is walking into the next
    /// stage. G3 requires that event to leave a successor queued too.
    @discardableResult
    static func chainDownloadDelivery(
        reconciled: Bool, hasPending: Bool, submit: () -> Void
    ) -> Bool {
        guard reconciled || hasPending else { return false }
        submit()
        return true
    }

    @discardableResult
    static func chainRemainingPreparation(
        remaining: Int, submit: () -> Void
    ) -> Bool {
        guard remaining > 0 else { return false }
        submit()
        return true
    }

    /// Prepare now: the next thing the app works on, without any system UI.
    /// If the app leaves before it finishes, the rest continues while
    /// charging or when the app is next opened.
    static func prepareNow(_ episode: Episode, pipeline: Pipeline) {
        Diagnostics.emit("user.prepare", episode: episode.episodeID)
        guard episode.processing != .ready else { return }
        guard pipeline.recordPreparationRequest(episode, explicit: true) else { return }
        // A tap starts the episode even inside a failure backoff, which the
        // scheduler's plan honours.
        BackgroundDownloader.shared.start(
            guid: episode.episodeID, legacyGUID: episode.guid, from: episode.enclosureURL)
        pipeline.process(episode, priority: PreparationScheduler.priority(of: episode))
        PreparationScheduler.reconcile(
            context: pipeline.modelContext, pipeline: pipeline, reason: "prepare_now")
    }

    private static func handleProcessing(_ task: BGProcessingTask) {
        let onPower = BackgroundRuntime.isOnExternalPower
        Diagnostics.emit("scheduler.launch", outcome: "started", fields: [
            "identifier": task.identifier, "kind": "processing", "on_power": "\(onPower)"])
        let grant = BackgroundRuntime.beginWindow(.processing)
        let meter = BackgroundWindowMeter(kind: onPower ? .processingOnPower : .processingOnBattery)

        guard let pipeline = pipelineProvider?(),
              let context = contextProvider?() else {
            meter.finish(outcome: "unavailable")
            BackgroundRuntime.endSystemTask(grant)
            task.setTaskCompleted(success: false)
            return
        }

        // A transfer may have landed while the app was suspended, leaving the
        // file on disk and the store still saying "not downloaded". Attaching
        // it first lets this run start at transcription.
        reconcileDownloads(in: context, pipeline: pipeline)

        let work = Task { @MainActor in
            // G2: pipeline work in priority order, re-planned between
            // episodes so a request made during this window joins it.
            let drained = await BackgroundPreparationDrainer.run(
                fetchPending: { PreparationScheduler.pipelineEpisodes(in: context) },
                isExpired: { Task.isCancelled },
                isRetired: { pipeline.isForgotten($0) },
                process: { _ = await pipeline.processAndWait($0) })
            // Then chapters, last, so a short window is spent on ads first.
            if !Task.isCancelled {
                _ = await PreparationScheduler.drainChapters(context: context, pipeline: pipeline)
            }
            return drained
        }
        task.expirationHandler = {
            onMainActor { DiagnosticContext.snapshot(reason: "processing_expiration") }
            Diagnostics.emit("scheduler.expired", outcome: "canceled", fields: ["identifier": task.identifier, "decision": "cancel_worker"])
            work.cancel()
        }

        Task { @MainActor in
            let result = await work.value
            let expired = work.isCancelled
            // G3: whatever is left, pipeline work or chapters, gets a successor.
            let plan = PreparationScheduler.plan(in: context)
            let remaining = plan.filter { $0.stage != nil }.count
            chainRemainingPreparation(remaining: remaining) {
                submitProcessingRequests(for: plan)
            }
            // Episodes prepared overnight reach the watch by morning; file
            // transfers continue after this task ends.
            WatchSync.shared.sync()
            let success = !expired && remaining == 0 && result.failed == 0
            Diagnostics.emit("scheduler.drain_result", fields: [
                "attempted": "\(result.attempted)", "advanced": "\(result.advanced)",
                "remaining": "\(remaining)", "reported_success": "\(success)"])
            meter.finish(outcome: expired ? "expired" : (remaining == 0 ? "completed" : "incomplete"),
                         episodesAdvanced: result.advanced)
            BackgroundRuntime.endSystemTask(grant)
            task.setTaskCompleted(success: success)
        }
    }

    private static func handleRefresh(_ task: BGAppRefreshTask) {
        Diagnostics.emit("scheduler.launch", outcome: "started", fields: ["identifier": task.identifier, "kind": "refresh"])
        // A refresh grant is system-granted runtime like any other: while it
        // holds the process, only downloads may start (G5).
        let grant = BackgroundRuntime.beginWindow(.refresh)
        let meter = BackgroundWindowMeter(kind: .refresh)
        scheduleRefresh()

        guard let context = contextProvider?() else {
            meter.finish(outcome: "unavailable")
            BackgroundRuntime.endSystemTask(grant)
            task.setTaskCompleted(success: false)
            return
        }

        let work = Task { @MainActor in
            let startedAt = Date.now
            _ = await LibrarySyncCoordinator.shared.backgroundSync()
            let podcasts = (try? context.fetch(FetchDescriptor<Podcast>())) ?? []
            let ordered = BackgroundRefreshPass.ordered(podcasts)
            let pipeline = pipelineProvider?()
            let app = AppModel()
            var refreshed = 0
            var attempted = 0

            for podcast in ordered {
                guard !Task.isCancelled,
                      BackgroundRefreshPass.hasTimeRemaining(startedAt: startedAt) else {
                    break
                }
                let remaining = max(1, BackgroundRefreshPass.budget
                                    - Date.now.timeIntervalSince(startedAt))
                attempted += 1
                BackgroundRefreshPass.markAttempt(podcast)
                if await FeedRefresh.refresh(
                    podcast, context: context, app: app, pipeline: pipeline,
                    timeout: min(10, remaining)) {
                    refreshed += 1
                }
            }
            return (refreshed: refreshed, attempted: attempted,
                    partial: attempted < ordered.count)
        }
        task.expirationHandler = {
            Diagnostics.emit("scheduler.expired", outcome: "canceled", fields: ["identifier": task.identifier, "reason": "not_provided"])
            work.cancel()
            Task { @MainActor in LibrarySyncCoordinator.shared.cancelBackgroundSync() }
        }

        Task { @MainActor in
            let result = await work.value
            let outcome = work.isCancelled ? "expired" : (result.partial ? "partial" : "completed")
            // New episodes a show queues or prepares start downloading now;
            // the rest is left to processing requests.
            if let pipeline = pipelineProvider?() {
                PreparationScheduler.reconcile(context: context, pipeline: pipeline, reason: "refresh")
            } else {
                submitProcessingRequests()
            }
            Diagnostics.emit("scheduler.refresh_result", outcome: outcome, fields: [
                "refreshed": "\(result.refreshed)", "attempted": "\(result.attempted)"])
            meter.finish(outcome: outcome)
            BackgroundRuntime.endSystemTask(grant)
            // A bounded partial pass is intentional success. The persisted
            // cursor gives the next launch a fair continuation point.
            task.setTaskCompleted(success: !work.isCancelled)
        }
    }

    private static func episode(
        withInternalID identifier: String, context: ModelContext
    ) -> Episode? {
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.internalID == identifier })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private static func logPendingRequests() {
        BGTaskScheduler.shared.getPendingTaskRequests { requests in
            Diagnostics.emit("scheduler.pending", fields: [
                "identifiers": requests.map(\.identifier).sorted().joined(separator: ",")])
        }
    }

    /// Episodes with download, transcription, or ad detection left, in the
    /// scheduler's priority order: playing, Prepare now, the queue (when
    /// queued episodes are prepared), then each show's latest episodes.
    static func pendingEpisodes(in context: ModelContext) -> [Episode] {
        PreparationScheduler.pipelineEpisodes(in: context)
    }

    /// Re-attach audio that a background download delivered while the app was
    /// suspended or terminated. The filename is derived from the GUID, so the
    /// file is findable without any bookkeeping surviving the process.
    /// Returns whether any episode gained a filename, so a caller on the
    /// background-relaunch path can decide to schedule follow-on work without
    /// paying for a full pending-work scan.
    @discardableResult
    static func reconcileDownloads(in context: ModelContext,
                                   pipeline: Pipeline? = nil) -> Bool {
        guard pipeline?.libraryTransferSuspended != true else { return false }
        // Only a transfer this app actually started can deliver a file, so ask
        // about those episodes rather than reading the library. The old form
        // fetched every episode and probed the filesystem per row — 677 ms on
        // a 6,000-episode library, and it ran twice on every foreground.
        let transferIDs = BackgroundDownloader.inFlightGUIDs
        guard !transferIDs.isEmpty else { return false }

        // One directory listing, not a `fileExists` probe per episode. The
        // per-episode form also re-entered `audioDirectory`, which attempts a
        // `createDirectory` every time.
        let directory = BackgroundDownloader.audioDirectory
        let present = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        guard !present.isEmpty else { return false }

        let mappings = BackgroundDownloader.inFlightMappings
        let resolvedMappings = BackgroundDownloader.resolvedEpisodeMappings
        let fileNames = BackgroundDownloader.inFlightFileNames
        var changed = false
        var reconciledTransfers: [String] = []
        var staged: [EpisodeAudioAttachment] = []
        for transferID in transferIDs {
            let resolvedEpisode: Episode?
            if let current = episode(withInternalID: transferID, context: context) {
                resolvedEpisode = current
            } else if let episodeID = resolvedMappings[transferID],
                      let migrated = episode(withInternalID: episodeID, context: context) {
                resolvedEpisode = migrated
            } else {
                let legacyGUID = mappings[transferID] ?? transferID
                var descriptor = FetchDescriptor<Episode>(
                    predicate: #Predicate { $0.guid == legacyGUID })
                descriptor.fetchLimit = 2
                let matches = (try? context.fetch(descriptor)) ?? []
                // Never guess after two feeds publish the same GUID. Old
                // transfers are bound to an internal ID during migration.
                resolvedEpisode = matches.count == 1 ? matches[0] : nil
            }
            guard let episode = resolvedEpisode,
                  episode.localFileName == nil else { continue }
            guard let url = URL(string: episode.enclosureURL) else { continue }
            let currentName = BackgroundDownloader.fileName(for: transferID, url: url)
            let legacyName = BackgroundDownloader.fileName(for: episode.guid, url: url)
            let candidates = fileNames[transferID].map { [$0] } ?? [currentName, legacyName]
            guard let name = candidates.first(where: present.contains),
                  DownloadStore.isValidCachedFile(
                    BackgroundDownloader.audioDirectory.appending(path: name)) else {
                continue
            }
            let attachment = EpisodeAudioAttachment(episode)
            staged.append(attachment)
            attachment.apply(fileName: name, enclosureURL: episode.enclosureURL)
            changed = true
            reconciledTransfers.append(transferID)
        }
        if changed {
            do {
                try Persistence.saveRequired(
                    context, operation: "Reconcile background downloads",
                    pipeline: pipeline)
                // A mapping remains durable until the store commit succeeds,
                // so a failed save is retried on the next launch.
                for transferID in reconciledTransfers {
                    BackgroundDownloader.clearInFlight(transferID)
                }
            } catch {
                for attachment in staged { attachment.restore() }
                return false
            }
        }
        return changed
    }
}
