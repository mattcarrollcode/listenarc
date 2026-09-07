import Foundation
import BackgroundTasks
import SwiftData
import UIKit

// MARK: - Background processing

@MainActor
enum BackgroundWork {
    private static var pipelineProvider: (() -> Pipeline?)?
    private static var contextProvider: (() -> ModelContext?)?
    private static var registered = false
    private static var registeredProcessing = false
    private static var registeredRefresh = false
    private static var registeredContinuedSlots: [String] = []
    /// Identifiers whose continued-processing task is running right now, in
    /// this process. A running task is not a pending request, so submitting
    /// its identifier again is not the documented "replace the pending
    /// request" case; it is a second task for a slot that already has one.
    private static var liveContinuedSlots: Set<String> = []


    /// Which slot a continued-processing task belongs to. Persisted because a
    /// continued task can outlive the process that submitted it, and the
    /// identifier alone no longer names the episode.
    private static let continuedSlotsKey = "continuedProcessingSlots"

    static var launchHandlersRegistered: Bool { registered }

    /// The continued-processing identifiers this launch may submit. Empty
    /// means the feature is unavailable and `prepareNow` simply skips it.
    static var availableContinuedSlots: [String] { registeredContinuedSlots }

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
        // uncatchable, and fatal. That applies to these two exactly as much
        // as to the slots below, so their result is checked rather than
        // discarded: `prepareNow` ends in `submitProcessingSoon()`, and the
        // `try?` that used to guard it cannot see an NSException.
        // Registration can be refused for reasons that have nothing to do
        // with this build — a system identifier list left stale by an OS
        // upgrade is a reported one — so it is never assumed.
        //
        // Every handler below runs *synchronously* on the main queue, and both
        // halves of that matter.
        //
        // Synchronously, because `BGTask.expirationHandler` documents that
        // "not setting an expiration handler results in the system marking
        // your task as complete and unsuccessful". A launch handler that hands
        // the task to `Task { @MainActor in … }` and returns has not set one
        // yet, so the system completes the task before the real handler ever
        // runs — that is the "Task failed" live activity — and every later
        // `progress`, `updateTitle` and `setTaskCompleted` call is then aimed
        // at a finished task. Each handler assigns its expiration handler
        // before it returns.
        //
        // On the main queue, because `using: nil` is documented as "a default
        // background queue" and all of this state is main-actor isolated.
        // Asking for `.main` is what makes the synchronous call above legal.
        registeredProcessing = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundIdentifiers.processing, using: .main
        ) { task in
            guard let task = task as? BGProcessingTask else { return }
            MainActor.assumeIsolated { handleProcessing(task) }
        }
        registeredRefresh = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundIdentifiers.refresh, using: .main
        ) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            MainActor.assumeIsolated { handleRefresh(task) }
        }
        registeredContinuedSlots = BackgroundIdentifiers.continuedSlots.filter { identifier in
            BGTaskScheduler.shared.register(
                forTaskWithIdentifier: identifier, using: .main
            ) { task in
                guard let task = task as? BGContinuedProcessingTask else { return }
                MainActor.assumeIsolated { handleContinuedProcessing(task) }
            }
        }
        // Drop assignments for slots this build no longer registers, so a
        // renamed or reduced pool cannot leave unreachable entries behind.
        let live = Set(registeredContinuedSlots)
        let assignments = continuedSlots().filter { live.contains($0.key) }
        setContinuedSlots(assignments)

        if !registeredProcessing || !registeredRefresh {
            // Not fatal: everything these tasks do also happens in the
            // foreground. Worth a non-debug line, because it silently removes
            // all background catch-up for the life of the process.
            Diagnostics.emit("legacy.BackgroundScheduling.error", fields: ["message": """
                Background launch handler rejected \
                (processing: \(registeredProcessing), \
                refresh: \(registeredRefresh)); \
                those requests will not be submitted this launch
                """])
        }
        Diagnostics.emit("legacy.BackgroundScheduling.info", fields: ["message": """
            Registered background launch handlers; \
            continued slots: \(registeredContinuedSlots.count)
            """])
    }

    /// Every `BGTaskScheduler.submit` in the app goes through here.
    ///
    /// A refused submission is never worth more than a log line — the
    /// foreground pipeline does the same work — but it has to *be* a refusal.
    /// `submit` only throws for an identifier the caller had no business
    /// sending; for one the Info.plist permits but no launch handler is
    /// registered for, it raises `NSInternalInconsistencyException` and the
    /// process is gone. Swift cannot catch that, and an Objective-C
    /// `@try`/`@catch` around it is no help either: the catch runs, and the
    /// process still dies moments later (measured). Prevention is the only
    /// defence, which is what the registration gates and the concrete
    /// permitted-identifier list exist for.
    @discardableResult
    private static func submit(_ request: BGTaskRequest, describedAs what: String) -> Bool {
        let requestID = DiagnosticRecorder.shared.isEnabled ? UUID().uuidString : "not_captured"
        Diagnostics.emit("scheduler.submit", outcome: "started", fields: ["identifier": request.identifier,
            "request_id": requestID, "resources": "cpu_network", "kind": what, "earliest": request.earliestBeginDate?.description ?? "unspecified",
            "network": (request as? BGProcessingTaskRequest).map { "\($0.requiresNetworkConnectivity)" } ?? "unspecified",
            "power": (request as? BGProcessingTaskRequest).map { "\($0.requiresExternalPower)" } ?? "unspecified"])
        do {
            try BGTaskScheduler.shared.submit(request)
            Diagnostics.emit("scheduler.submit", outcome: "succeeded", fields: ["identifier": request.identifier, "request_id": requestID, "meaning": "accepted_not_launched"])
            return true
        } catch {
            Diagnostics.emit("scheduler.submit", outcome: "refused", fields: ["identifier": request.identifier, "request_id": requestID], error: error)
            Diagnostics.emit("legacy.BackgroundScheduling.error", fields: ["message": """
                \(what) not scheduled: \
                \(error.localizedDescription)
                """])
            return false
        }
    }

    static func scheduleAll() {
        // Submitting the same identifier replaces the pending request, so
        // backgrounding with work already waiting must not push processing
        // three hours out. The floor is a cadence for periodic sweeps, not a
        // delay applied to episodes the user is waiting on.
        //
        // Scanned once and handed down. `pendingEpisodes` costs a fetch per
        // podcast, and `submitProcessing` needs the same answer to decide
        // whether the request needs the network; letting each of them ask
        // independently doubles a library sweep on every background
        // transition.
        let pending = contextProvider?().map { pendingEpisodes(in: $0) } ?? []
        schedule(processing: true, immediate: !pending.isEmpty, pending: pending)
        schedule(processing: false)
        logPendingRequests()
    }

    private static func schedule(processing: Bool, immediate: Bool = false,
                                 pending: [Episode]? = nil) {
        if processing {
            // Podcasts change over hours, not minutes. Let the system pick
            // the useful idle window instead of creating needless wakeups.
            submitProcessing(earliestBeginDate: immediate
                             ? nil
                             : Date(timeIntervalSinceNow: 3 * 60 * 60),
                             pending: pending)
        } else {
            guard registeredRefresh else { return }
            let request = BGAppRefreshTaskRequest(
                identifier: BackgroundIdentifiers.refresh)
            request.earliestBeginDate = Date(timeIntervalSinceNow: 3 * 60 * 60)
            submit(request, describedAs: "Feed refresh")
        }
    }

    /// `pending` is the caller's already-computed pending set, passed through
    /// so a path that has just scanned the library does not scan it again.
    static func submitProcessingSoon(pending: [Episode]? = nil) {
        submitProcessing(earliestBeginDate: nil, pending: pending)
    }

    /// Called when a background URL session has finished delivering a batch of
    /// events, including on a relaunch into the background with no scene.
    ///
    /// Attaching the file is the half that has to happen right now: the
    /// downloader deliberately leaves the guid in its in-flight list until the
    /// store records the filename, and this is the only code that closes that
    /// loop outside a foreground launch. Transcription and detection are then
    /// left to a BGProcessing task rather than started here, because the
    /// runtime this callback gets is measured in seconds and the person may
    /// not open the app for hours.
    static func resumeAfterBackgroundDownloads() {
        Diagnostics.emit("download.handoff", outcome: "started")
        guard let context = contextProvider?() else { return }
        let reconciled = reconcileDownloads(
            in: context, pipeline: pipelineProvider?())
        let pending = pendingEpisodes(in: context)
        Diagnostics.emit("download.reconciliation", fields: ["attached": "\(reconciled)", "pending": "\(pending.count)"])
        if chainDownloadDelivery(
            reconciled: reconciled, hasPending: !pending.isEmpty,
            submit: { submitProcessingSoon(pending: pending) }) {
            Diagnostics.emit("legacy.BackgroundScheduling.info", fields: ["message": "Background download batch delivered; queued a processing pass"])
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

    private static func submitProcessing(earliestBeginDate: Date?,
                                         pending: [Episode]? = nil) {
        guard registeredProcessing else { return }
        let request = BGProcessingTaskRequest(identifier: BackgroundIdentifiers.processing)
        // Speech asset installation may need network even after audio lands.
        // Conservatively request network for unfinished transcripts; do not
        // probe Speech just to build a scheduler request.
        let episodes = pending
            ?? contextProvider?().map { pendingEpisodes(in: $0) }
            ?? []
        request.requiresNetworkConnectivity = episodes.contains {
            $0.verifiedLocalURL == nil || $0.transcriptJSON == nil || $0.transcriptCompleteThrough != nil
        }
        request.requiresExternalPower = UserDefaults.standard.bool(
            forKey: AppDefaults.prepareOnlyWhileChargingKey)
        request.earliestBeginDate = earliestBeginDate
        submit(request, describedAs: "Background processing")
    }

    /// User actions use one batch progress surface, never duplicate direct and
    /// drainer tasks for the same preparation.
    static func prepareNow(_ episode: Episode, pipeline: Pipeline) {
        Diagnostics.emit("user.prepare", episode: episode.episodeID)
        guard episode.processing != .ready else { return }
        guard pipeline.recordPreparationRequest(episode) else { return }
        startPreparation(episode, pipeline: pipeline)
        continueForegroundPreparations(userInitiated: true)
    }

    /// Common foreground preparation entry point used by queue and podcast
    /// automation as well as direct taps. Continued-processing submission is
    /// guarded by application state because the API requires foreground user
    /// activity; a background refresh still starts durable work and queues its
    /// BGProcessing successor without making an invalid continued request.
    static func startPreparation(
        _ episode: Episode, pipeline: Pipeline,
        scheduleContinuation: Bool = true
    ) {
        BackgroundDownloader.shared.start(
            guid: episode.episodeID, legacyGUID: episode.guid,
            from: episode.enclosureURL)
        pipeline.process(episode)
        if scheduleContinuation { continueForegroundPreparations() }
    }

    /// Batch automation calls this once after admitting all of its episodes;
    /// repeating either XPC submission per row only replaces the same pending
    /// request and turns a foreground sweep into avoidable launch work.
    static func continueForegroundPreparations(userInitiated: Bool = false) {
        Diagnostics.emit("scheduler.origin", fields: ["origin": userInitiated ? "user_action" : "automatic_catchup"])
        if userInitiated { submitForegroundDrainer() }
        // A continued-processing request can be refused outright when the
        // per-app limit is reached, so always leave a BGProcessing successor
        // queued rather than making the tap depend on getting a slot.
        submitProcessingSoon()
    }

    static func submitForegroundDrainer() {
        // Foreground, not *active*. A continued-processing request requires
        // foreground user activity, and `.inactive` is still foreground — it
        // is what the app reports while it is launching, which is exactly when
        // `catchUpForegroundWork` starts the queued work this drainer exists
        // to carry. Testing for `.active` silently skipped that path.
        guard UIApplication.shared.applicationState != .background else { return }
        submitDrainerContinuedProcessing()
    }

    private static func submitDrainerContinuedProcessing() {
        let identifier = BackgroundIdentifiers.continuedDrainer
        guard registeredContinuedSlots.contains(identifier),
              !liveContinuedSlots.contains(identifier) else { return }

        var slots = continuedSlots()
        // Slot 0's persisted value is deliberately only a marker. Its handler
        // re-fetches the queue, so episodes added after submission join the
        // same scarce runtime grant instead of needing another task.
        slots[identifier] = "drain-pending-preparations"
        setContinuedSlots(slots)

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: "Preparing episodes",
            subtitle: "Checking pending work")
        request.strategy = .queue
        if !submit(request, describedAs: "Continued preparation drainer") {
            releaseContinuedSlot(identifier)
        }
    }

    private static func continuedSlots() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: continuedSlotsKey)
            as? [String: String] ?? [:]
    }

    private static func setContinuedSlots(_ slots: [String: String]) {
        UserDefaults.standard.set(slots, forKey: continuedSlotsKey)
    }

    static func releaseContinuedSlot(_ identifier: String) {
        liveContinuedSlots.remove(identifier)
        var slots = continuedSlots()
        guard slots.removeValue(forKey: identifier) != nil else { return }
        setContinuedSlots(slots)
    }

    private static func handleProcessing(_ task: BGProcessingTask) {
        Diagnostics.emit("scheduler.launch", outcome: "started", fields: ["identifier": task.identifier, "kind": "processing"])
        let diagnosticGrant = BackgroundRuntime.beginSystemTask()
        schedule(processing: true)

        guard let pipeline = pipelineProvider?(),
              let context = contextProvider?() else {
            BackgroundRunHistory.recordProcessing(outcome: "Unavailable", episodes: 0)
            BackgroundRuntime.endSystemTask(diagnosticGrant)
            task.setTaskCompleted(success: false)
            return
        }

        // A transfer may have landed while the app was suspended, leaving the
        // file on disk and the store still saying "not downloaded". Attaching
        // it first is what lets this run start at transcription instead of
        // re-entering the download stage.
        reconcileDownloads(in: context, pipeline: pipeline)

        let work = Task { @MainActor in
            // G2 — whenever the app has runtime, it works on everything
            // pending. Re-fetching between episodes also admits requests made
            // while this system grant is already running.
            await BackgroundPreparationDrainer.run(
                fetchPending: { pendingEpisodes(in: context) },
                isExpired: { Task.isCancelled },
                process: { _ = await pipeline.processAndWait($0) })
        }
        task.expirationHandler = {
            onMainActor { DiagnosticContext.snapshot(reason: "processing_expiration") }
            Diagnostics.emit("scheduler.expired", outcome: "canceled", fields: ["identifier": task.identifier, "decision": "cancel_worker"])
            work.cancel()
        }

        Task { @MainActor in
            let result = await work.value
            let success = !work.isCancelled && result.remaining == 0 && result.failed == 0
            Diagnostics.emit("scheduler.drain_result", fields: ["attempted": "\(result.attempted)", "advanced": "\(result.advanced)", "remaining": "\(result.remaining)", "reported_success": "\(success)"])
            let outcome = success ? "Completed" : (work.isCancelled ? "Expired" : "Incomplete")
            BackgroundRunHistory.recordProcessing(
                outcome: outcome, episodes: result.advanced)
            Diagnostics.emit("legacy.BackgroundScheduling.info", fields: ["message": "Processing run \(outcome); advanced \(result.advanced) episodes"])
            // An expired run leaves its remaining episodes checkpointed. Pull
            // the successor submitted at the top of this handler back in from
            // the periodic floor so the rest is not held for three hours.
            let remaining = pendingEpisodes(in: context)
            if !remaining.isEmpty { submitProcessingSoon(pending: remaining) }
            BackgroundRuntime.endSystemTask(diagnosticGrant)
            task.setTaskCompleted(success: success)
        }
    }

    private static func handleRefresh(_ task: BGAppRefreshTask) {
        Diagnostics.emit("scheduler.launch", outcome: "started", fields: ["identifier": task.identifier, "kind": "refresh"])
        // A refresh grant is system-granted runtime like any other, and
        // `FeedRefresh` can admit pipeline work through `applyPodcastRules`.
        // Counting it keeps G1's rule honest: while this task holds the
        // process, a UIKit stage assertion expiring is not evidence that the
        // app is about to be suspended.
        let diagnosticGrant = BackgroundRuntime.beginSystemTask(compute: false)
        schedule(processing: false)

        guard let context = contextProvider?() else {
            BackgroundRunHistory.recordRefresh(outcome: "Unavailable", feeds: 0)
            BackgroundRuntime.endSystemTask(diagnosticGrant)
            task.setTaskCompleted(success: false)
            return
        }

        let work = Task { @MainActor in
            let startedAt = Date.now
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
        }

        Task { @MainActor in
            let result = await work.value
            let outcome: String
            if work.isCancelled {
                outcome = "Expired after \(result.attempted)"
            } else if result.partial {
                outcome = "Partial pass"
            } else {
                outcome = "Completed"
            }
            BackgroundRunHistory.recordRefresh(outcome: outcome,
                                               feeds: result.refreshed)
            Diagnostics.emit("legacy.BackgroundScheduling.info", fields: ["message": "Refresh run \(outcome); refreshed \(result.refreshed) feeds"])
            BackgroundRuntime.endSystemTask(diagnosticGrant)
            // A bounded partial pass is intentional success. The persisted
            // cursor gives the next launch a fair continuation point.
            task.setTaskCompleted(success: !work.isCancelled)
            submitProcessingSoon()
        }
    }

    private static func handleContinuedProcessing(_ task: BGContinuedProcessingTask) {
        Diagnostics.emit("scheduler.launch", outcome: "started", fields: ["identifier": task.identifier, "kind": "continued"])
        let identifier = task.identifier
        // Live from the moment the system hands the task over, so a second
        // submission cannot aim at a slot that is already running one.
        liveContinuedSlots.insert(identifier)
        let session = ContinuedTaskSession(task: task)

        // First, before any early return: a launch handler that returns with
        // no expiration handler set gets its task marked complete and
        // unsuccessful straight away, and everything below would then be
        // talking to a finished task.
        //
        // Expiring deliberately does *not* cancel the pipeline. This task is a
        // progress surface for a preparation the person asked for in the
        // foreground; the old handler cancelled the work that surface was
        // describing. Every stage is checkpointed, and the foreground app and
        // the BGProcessing successor both resume it.
        task.expirationHandler = {
            onMainActor { session.complete(success: false) }
        }

        guard let pipeline = pipelineProvider?(),
              let context = contextProvider?() else {
            session.complete(success: false)
            return
        }

        if identifier == BackgroundIdentifiers.continuedDrainer {
            handleContinuedDrainer(
                task, session: session, pipeline: pipeline, context: context)
            return
        }

        guard identifier == BackgroundIdentifiers.continuedDirect,
              let episode = episode(forContinuedIdentifier: identifier,
                                    context: context) else {
            let remaining = pendingEpisodes(in: context)
            chainRemainingPreparation(
                remaining: remaining.count,
                submit: { submitProcessingSoon(pending: remaining) })
            session.complete(success: false)
            return
        }

        task.expirationHandler = {
            onMainActor {
                guard !session.isCompleted else { return }
                BackgroundRunHistory.recordProcessing(
                    outcome: "Direct continued task expired", episodes: 0)
                let remaining = pendingEpisodes(in: context)
                if !remaining.isEmpty {
                    submitProcessingSoon(pending: remaining)
                }
                session.complete(success: false)
            }
        }

        task.progress.totalUnitCount = 100
        if episode.processing == .ready {
            task.progress.completedUnitCount = 100
            BackgroundRunHistory.recordProcessing(
                outcome: "Already prepared", episodes: 0)
            let remaining = pendingEpisodes(in: context)
            chainRemainingPreparation(
                remaining: remaining.count,
                submit: { submitProcessingSoon(pending: remaining) })
            session.complete(success: true)
            return
        }
        task.progress.completedUnitCount = 0

        // Drives the episode as well as watching it: on a background relaunch
        // this task is the only thing running, so it has to start the work.
        let work = Task { @MainActor in await pipeline.processAndWait(episode) }
        session.observe(with: Task { @MainActor in
            // A continued task must keep reporting progress — the scheduler
            // expires ones that look stalled — and must stop the moment the
            // task is finished, because these calls are illegal after that.
            while !Task.isCancelled, !session.isCompleted {
                let value = pipeline.progress(for: episode.episodeID)?.value
                    ?? Pipeline.forecast(for: episode)
                task.progress.completedUnitCount = unitCount(for: value)
                task.updateTitle(continuedTaskText(value.currentLabel),
                                 subtitle: continuedTaskText(episode.title))
                try? await Task.sleep(for: .milliseconds(500))
            }
        })

        Task { @MainActor in
            _ = await work.value
            guard !session.isCompleted else { return }
            let success = episode.processing == .ready && episode.analysisDegradation == nil
            task.progress.completedUnitCount = success ? 100 : 99
            BackgroundRunHistory.recordProcessing(
                outcome: success ? "Continued task completed" : "Continued task ended",
                episodes: success ? 1 : 0)
            Diagnostics.emit("legacy.BackgroundScheduling.info", fields: ["message": "Continued processing finished; success=\(success)"])
            // G3 — a direct task is only a priority lane for one episode. Its
            // completion must not spend the remaining queue's successor.
            let remaining = pendingEpisodes(in: context)
            if !remaining.isEmpty { submitProcessingSoon(pending: remaining) }
            session.complete(success: success)
        }
    }

    private static func handleContinuedDrainer(
        _ task: BGContinuedProcessingTask,
        session: ContinuedTaskSession,
        pipeline: Pipeline,
        context: ModelContext
    ) {
        let state = ContinuedDrainerProgress()
        let batch = pendingEpisodes(in: context)
        BackgroundRuntime.bind(session.leaseID, episodes: Set(batch.map(\.episodeID)))
        var aggregate = PreparationBatchProgress(members: Set(batch.map(\.episodeID)))
        var lastUnitChange = ProcessInfo.processInfo.systemUptime
        var lastUnits: Int64 = 0
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = 0

        // Completion revokes this batch's lease. The runtime owner pauses any
        // now-unowned stage; another valid owner or foreground work can continue.
        task.expirationHandler = {
            onMainActor {
                guard !session.isCompleted else { return }
                Diagnostics.emit("scheduler.expired", outcome: "canceled", fields: [
                    "identifier": task.identifier, "reason": "not_provided",
                    "completed_units": "\(task.progress.completedUnitCount)",
                    "total_units": "\(task.progress.totalUnitCount)",
                    "last_change_age": "\(ProcessInfo.processInfo.systemUptime - lastUnitChange)",
                    "lease": session.leaseID ?? "unknown", "workers": pipeline.diagnosticWorkers()])
                DiagnosticContext.snapshot(reason: "continued_expiration")
                let remaining = pendingEpisodes(in: context)
                BackgroundRunHistory.recordProcessing(
                    outcome: "Continued drainer expired", episodes: state.advanced)
                chainRemainingPreparation(
                    remaining: remaining.count,
                    submit: { submitProcessingSoon(pending: remaining) })
                Diagnostics.emit("legacy.BackgroundScheduling.info", fields: ["message": "Continued drainer expired; advanced \(state.advanced) episodes; \(remaining.count) remain"])
                session.complete(success: false)
            }
        }

        let work = Task { @MainActor in
            await BackgroundPreparationDrainer.run(
                fetchPending: { batch.filter { $0.processing != .ready } },
                isExpired: { session.isCompleted },
                willProcess: { episode, completed, total in
                    state.episode = episode
                    state.completed = completed
                    state.total = total
                },
                process: { episode in
                    let before = episode.processing
                    await pipeline.processAndWait(episode)
                    state.completed += 1
                    if episode.processing != before { state.advanced += 1 }
                })
        }
        session.observe(with: Task { @MainActor in
            // Aggregate every member, including the worker that won Speech
            // capacity while the drainer itself is awaiting a different job.
            while !Task.isCancelled, !session.isCompleted {
                for episode in batch {
                    let value = pipeline.progress(for: episode.episodeID)?.value ?? Pipeline.forecast(for: episode)
                    aggregate.update(episode.episodeID,
                        fraction: (value.download.fraction + value.transcribe.fraction + value.analyze.fraction) / 3,
                        ready: episode.processing == .ready)
                }
                if let episode = batch.first(where: { pipeline.isTranscribing($0.episodeID) }) ?? state.episode {
                    let value = pipeline.progress(for: episode.episodeID)?.value
                        ?? Pipeline.forecast(for: episode)
                    task.updateTitle(continuedTaskText(value.currentLabel),
                                     subtitle: continuedTaskText(episode.title))
                } else {
                    task.updateTitle(
                        "Preparing episodes", subtitle: "Checking pending work")
                }
                task.progress.totalUnitCount = aggregate.total
                task.progress.completedUnitCount = aggregate.completed
                if aggregate.completed != lastUnits {
                    lastUnits = aggregate.completed
                    lastUnitChange = ProcessInfo.processInfo.systemUptime
                }
                Diagnostics.sampled("scheduler.progress", key: task.identifier, fields: [
                    "identifier": task.identifier, "completed_units": "\(aggregate.completed)",
                    "total_units": "\(aggregate.total)", "last_change_age": "\(ProcessInfo.processInfo.systemUptime - lastUnitChange)",
                    "lease": session.leaseID ?? "unknown",
                    "workers": pipeline.diagnosticWorkers()])
                try? await Task.sleep(for: .milliseconds(500))
            }
        })

        Task { @MainActor in
            let result = await work.value
            guard !session.isCompleted else { return }
            let hasRemaining = result.remaining > 0 || result.failed > 0
            task.progress.completedUnitCount = hasRemaining
                ? task.progress.completedUnitCount
                : task.progress.totalUnitCount
            let outcome = hasRemaining
                ? "Continued drainer ended with work remaining"
                : "Continued drainer completed"
            BackgroundRunHistory.recordProcessing(
                outcome: outcome, episodes: result.advanced)
            Diagnostics.emit("legacy.BackgroundScheduling.info", fields: ["message": "\(outcome); advanced \(result.advanced) episodes"])
            // G3 — completing a scarce continued grant with work left always
            // leaves the discretionary processor queued behind it.
            chainRemainingPreparation(
                remaining: pendingEpisodes(in: context).count, submit: { submitProcessingSoon() })
            session.complete(success: !hasRemaining)
        }
    }

    /// Text handed to `BGContinuedProcessingTask`.
    ///
    /// Two rules, both about the system's layout rather than ours:
    ///
    /// * The **title slot stays short and stable** — the stage, not the
    ///   episode. It is a single line, and iOS lays the title/subtitle block
    ///   out from the space the title asks for; an episode title long enough
    ///   to overflow leaves the visible text sitting low in the panel with a
    ///   band of empty space above it in the expanded (unlocked) presentation.
    ///   The lock-screen banner is narrower and shows the same strings without
    ///   the gap, which is why this looked like a per-presentation bug.
    /// * Both strings are **whitespace-normalised**. A feed title is trimmed
    ///   when it is parsed, but nothing collapses a newline *inside* one, and
    ///   an embedded newline in a system label is another way to buy a blank
    ///   line nobody asked for.
    static func continuedTaskText(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Mean stage progress as the system's 0...100 units.
    ///
    /// `Int64(_: Double)` traps on NaN and infinity. Nothing should feed one
    /// in, but this runs only inside a system-launched task, where a trap
    /// surfaces as a crash report with no user action attached to it.
    private static func unitCount(for value: PipelineProgress) -> Int64 {
        let fractions = [value.download.fraction,
                         value.transcribe.fraction,
                         value.analyze.fraction]
        let mean = fractions.reduce(0, +) / Double(fractions.count)
        guard mean.isFinite else { return 0 }
        return min(99, max(0, Int64((mean * 100).rounded())))
    }

    private static func episode(forContinuedIdentifier identifier: String,
                                context: ModelContext) -> Episode? {
        guard let storedID = continuedSlots()[identifier] else { return nil }
        if let current = episode(withInternalID: storedID, context: context) {
            return current
        }
        // Compatibility for a continued task persisted before internal IDs.
        var legacy = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.guid == storedID })
        legacy.fetchLimit = 2
        let matches = (try? context.fetch(legacy)) ?? []
        return matches.count == 1 ? matches[0] : nil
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
            Diagnostics.emit("legacy.BackgroundScheduling.debug", fields: ["message": "Pending background requests: \(requests.map(\.identifier).joined(separator: ", "))"])
        }
    }

    /// Episodes that still need automated work, deduplicated across durable
    /// preparation intent, queue, and per-podcast latest-N rules.
    static func pendingEpisodes(in context: ModelContext) -> [Episode] {
        let podcasts = (try? context.fetch(FetchDescriptor<Podcast>())) ?? []
        let autoPrepareQueued = UserDefaults.standard.bool(
            forKey: AppDefaults.autoPrepareQueuedEpisodesKey)

        // Shared with the foreground automation paths so a background pass and
        // a feed refresh never disagree about what still needs work.
        func eligible(_ episode: Episode) -> Bool {
            PreparationEligibility.allows(episode)
        }

        var episodesByGUID: [String: Episode] = [:]
        // Explicit intent is independent of current automation settings. A
        // person who tapped Prepare must not lose that request merely because
        // the episode is not queued and its show has latest-N disabled.
        let requested = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.preparationRequestedAt != nil })
        for episode in (try? context.fetch(requested)) ?? [] where eligible(episode) {
            episodesByGUID[episode.episodeID] = episode
        }
        if autoPrepareQueued {
            // The queue is a handful of rows; the episode table is the whole
            // library. Ask for the queue.
            let queued = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.addedToQueueAt != nil })
            for episode in (try? context.fetch(queued)) ?? [] where eligible(episode) {
                episodesByGUID[episode.episodeID] = episode
            }
        }
        // `podcast.episodes` faults the show's entire back catalogue in order
        // to keep two rows. Ask the store for the newest eligible episodes
        // instead, with the same eligibility rule expressed as a predicate.
        for podcast in podcasts where podcast.preparesLatestCount > 0 {
            let feedURL = podcast.feedURL
            var descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.podcast?.feedURL == feedURL },
                sortBy: [SortDescriptor(\.pubDate, order: .reverse)])
            // Bounded window rather than the whole catalogue. Eligibility is
            // still applied exactly, in memory; the only case this window
            // misses is a show whose newest 20 episodes are all already
            // prepared, played, or failed — where "prepare the latest N" has
            // nothing left to do anyway.
            descriptor.fetchLimit = max(20, podcast.preparesLatestCount * 5)
            let latest = ((try? context.fetch(descriptor)) ?? [])
                .filter { eligible($0) }
                .prefix(podcast.preparesLatestCount)
            for episode in latest {
                episodesByGUID[episode.episodeID] = episode
            }
        }

        return episodesByGUID.values.sorted { left, right in
            let leftQueued = left.addedToQueueAt != nil
            let rightQueued = right.addedToQueueAt != nil
            if leftQueued != rightQueued { return leftQueued }
            if leftQueued,
               left.addedToQueueAt != right.addedToQueueAt {
                return (left.addedToQueueAt ?? .distantPast) <
                    (right.addedToQueueAt ?? .distantPast)
            }
            if left.preparationRequestedAt != right.preparationRequestedAt,
               let leftRequested = left.preparationRequestedAt,
               let rightRequested = right.preparationRequestedAt {
                return leftRequested < rightRequested
            }
            return left.pubDate > right.pubDate
        }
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
        var changed = false
        var reconciledTransfers: [String] = []
        var staged: [(Episode, String?, String?)] = []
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
            guard let name = [currentName, legacyName].first(where: present.contains),
                  DownloadStore.isValidCachedFile(
                    BackgroundDownloader.audioDirectory.appending(path: name)) else {
                continue
            }
            staged.append((episode, episode.localFileName,
                           episode.downloadedEnclosureURL))
            episode.localFileName = name
            episode.downloadedEnclosureURL = episode.enclosureURL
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
                for (episode, localFileName, downloadedEnclosureURL) in staged {
                    episode.localFileName = localFileName
                    episode.downloadedEnclosureURL = downloadedEnclosureURL
                }
                return false
            }
        }
        return changed
    }
}
