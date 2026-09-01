import Foundation
import BackgroundTasks
import CryptoKit
import SwiftData
import UIKit
import OSLog

/// Background downloads and background processing.
///
/// Two distinct mechanisms, because iOS treats them differently:
///
/// * **Downloads** use a background `URLSession`, which the system continues
///   after the app is suspended and even after it is terminated. Completion is
///   delivered by relaunching the app into the background.
/// * **Transcription and ad detection** use `BGProcessingTask`, which the
///   system schedules when the device is idle and (as we request) charging.
///   It is discretionary: iOS decides when, and may decide never.
///
/// Because of that second point, background processing is treated as an
/// optimisation, never a guarantee. Everything it does is also done in the
/// foreground, and every stage is resumable.
enum BackgroundIdentifiers {
    static let processing = "app.listenarc.processing"
    static let refresh = "app.listenarc.refresh"
    static let continuedPrefix = "app.listenarc.prepare."
    static let downloadSession = "app.listenarc.downloads"

    /// Concrete continued-processing identifiers, one per concurrent pipeline
    /// job. `BGTaskScheduler.register` **rejects a wildcard identifier** —
    /// registering `app.listenarc.prepare.*` logs "Registration rejected; …
    /// is not advertised in the application's Info.plist" and returns false,
    /// even though `BGTaskSchedulerPermittedIdentifiers` advertises exactly
    /// that wildcard. The plist wildcard only permits the concrete names
    /// below; each one still has to be registered by name at launch.
    ///
    /// Two of them, matching `Pipeline.maxConcurrentJobs`, which bounds how
    /// many preparations run at once. The count is written out rather than
    /// read from `Pipeline`: that type is main-actor isolated and this is not.
    static let continuedSlots: [String] = (0..<2).map { "\(continuedPrefix)\($0)" }
}

// MARK: - Background downloads

/// Downloads that survive app suspension.
///
/// The destination filename is derived deterministically from the episode GUID,
/// so a download that completes while the app is dead still lands in the right
/// place. `reconcile` then re-attaches those files on the next launch.
final class BackgroundDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundDownloader()

    private let lock = NSLock()
    private var progressHandlers: [String: @Sendable (Int64, Int64) -> Void] = [:]
    private var continuations: [String: CheckedContinuation<String, Error>] = [:]
    private var storedSystemCompletionHandler: (@Sendable () -> Void)?

    /// Set by the app delegate when iOS relaunches us to deliver events.
    var systemCompletionHandler: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedSystemCompletionHandler
        }
        set {
            lock.lock()
            storedSystemCompletionHandler = newValue
            lock.unlock()
        }
    }

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(
            withIdentifier: BackgroundIdentifiers.downloadSession)
        // Podcast publishing cadence is measured in hours, not seconds. Let
        // the system batch durable transfers into favorable network/power
        // windows instead of racing every enclosure onto the radio.
        config.isDiscretionary = true
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = false
        config.allowsConstrainedNetworkAccess = false
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    static var audioDirectory: URL {
        let dir = URL.documentsDirectory.appending(path: "audio")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// GUIDs whose transfer was handed to the session and has not been seen
    /// through to a delegate callback in this process.
    ///
    /// Persisted, because the whole point of a background session is that the
    /// delivery can outlive us. It is what lets launch reconciliation ask
    /// about the two episodes that were downloading instead of reading every
    /// episode in the library.
    private static let inFlightKey = "backgroundDownloadsInFlight"

    static var inFlightGUIDs: [String] {
        UserDefaults.standard.stringArray(forKey: inFlightKey) ?? []
    }

    static func markInFlight(_ guid: String) {
        var guids = Set(inFlightGUIDs)
        guard guids.insert(guid).inserted else { return }
        UserDefaults.standard.set(guids.sorted(), forKey: inFlightKey)
    }

    static func clearInFlight(_ guid: String) {
        var guids = Set(inFlightGUIDs)
        guard guids.remove(guid) != nil else { return }
        UserDefaults.standard.set(guids.sorted(), forKey: inFlightKey)
    }

    static func fileName(for guid: String, url: URL) -> String {
        let ext = url.pathExtension.isEmpty ? "mp3" : url.pathExtension
        let digest = SHA256.hash(data: Data(guid.utf8))
        let identifier = digest.map { String(format: "%02x", $0) }.joined()
        return "\(identifier).\(ext)"
    }

    /// Wake the session so downloads that finished while we were dead are
    /// delivered, and re-attach any files already on disk.
    func activate() { _ = session }

    func download(guid: String, from urlString: String,
                  progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> String {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }

        let name = Self.fileName(for: guid, url: url)
        let dest = Self.audioDirectory.appending(path: name)
        if FileManager.default.fileExists(atPath: dest.path) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: dest.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            progress(size, size)
            return name
        }

        // If a task for this episode is already in flight (started before the
        // app was suspended), attach to it rather than starting a second one.
        let existing = await session.allTasks.first {
            $0.taskDescription == guid && $0.state == .running
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            let displaced = continuations.updateValue(continuation, forKey: guid)
            progressHandlers[guid] = progress
            lock.unlock()
            displaced?.resume(throwing: BackgroundDownloadError.superseded(guid))

            Self.markInFlight(guid)
            if existing == nil {
                let task = session.downloadTask(with: url)
                task.taskDescription = guid
                task.resume()
            }
        }
    }

    /// Start a durable background download without waiting for it. Used by a
    /// refresh task whose process may be reclaimed before the transfer ends.
    func start(guid: String, from urlString: String) {
        guard let url = URL(string: urlString) else { return }
        let name = Self.fileName(for: guid, url: url)
        let dest = Self.audioDirectory.appending(path: name)
        guard !FileManager.default.fileExists(atPath: dest.path) else { return }

        Task { [weak self] in
            guard let self else { return }
            let existing = await self.session.allTasks.first {
                $0.taskDescription == guid && $0.state == .running
            }
            Self.markInFlight(guid)
            guard existing == nil else { return }
            let task = self.session.downloadTask(with: url)
            task.taskDescription = guid
            task.resume()
        }
    }

    private func finish(_ guid: String, with result: Result<String, Error>) {
        lock.lock()
        let continuation = continuations.removeValue(forKey: guid)
        progressHandlers.removeValue(forKey: guid)
        lock.unlock()
        // Seen through in this process, so the next launch has nothing to
        // reconcile for it.
        Self.clearInFlight(guid)
        continuation?.resume(with: result)
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let guid = downloadTask.taskDescription else { return }
        lock.lock()
        let handler = progressHandlers[guid]
        lock.unlock()
        handler?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let guid = downloadTask.taskDescription,
              let source = downloadTask.originalRequest?.url else { return }
        let name = Self.fileName(for: guid, url: source)
        let dest = Self.audioDirectory.appending(path: name)
        do {
            // The temporary file is deleted the moment this method returns, so
            // the move has to happen here rather than on another queue.
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: location, to: dest)
            finish(guid, with: .success(name))
        } catch {
            finish(guid, with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let guid = task.taskDescription else { return }
        if let error { finish(guid, with: .failure(error)) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = storedSystemCompletionHandler
        storedSystemCompletionHandler = nil
        lock.unlock()
        DispatchQueue.main.async { handler?() }
    }
}

enum BackgroundDownloadError: LocalizedError, Sendable {
    case superseded(String)

    var errorDescription: String? {
        switch self {
        case .superseded(let guid):
            return "A newer download request replaced the request for \(guid)."
        }
    }
}

/// Ends one `beginBackgroundTask` assertion exactly once.
///
/// Both halves of that "exactly once" are fatal to get wrong. UIKit terminates
/// the app when an expiration handler returns with its assertion still held,
/// and it traps when the same identifier is ended twice — so the handler and
/// the normal exit have to race for the same one-shot rather than each owning
/// their own `endBackgroundTask` call.
private final class BackgroundStageAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var ended = false

    /// Adopt the identifier `beginBackgroundTask` returned. If expiration
    /// somehow beat the assignment, end it immediately instead of storing it.
    func arm(_ value: UIBackgroundTaskIdentifier) {
        lock.lock()
        guard !ended else {
            lock.unlock()
            Self.end(value)
            return
        }
        identifier = value
        lock.unlock()
    }

    func end() {
        lock.lock()
        guard !ended else { lock.unlock(); return }
        ended = true
        let value = identifier
        identifier = .invalid
        lock.unlock()
        Self.end(value)
    }

    private static func end(_ value: UIBackgroundTaskIdentifier) {
        guard value != .invalid else { return }
        // Both callers are already on the main thread — UIKit documents that
        // it runs the expiration handler there — but this is the code that
        // exists to stop a termination, so it does not get to trap on an
        // assumption. Off-thread it hops instead of asserting.
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(value)
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(value)
                }
            }
        }
    }
}

/// A short UIApplication grace assertion for one checkpointed pipeline stage.
/// This is measured in seconds, not minutes; BGProcessing/continued processing
/// remain the mechanisms for sustained work.
@MainActor
func withBackgroundStage<T: Sendable>(
    _ name: String,
    operation: @escaping @MainActor () async throws -> T
) async rethrows -> T {
    let stage = Task { @MainActor in try await operation() }
    let assertion = BackgroundStageAssertion()
    let identifier = UIApplication.shared.beginBackgroundTask(
        withName: "ListenArc.\(name)") {
            // The assertion has to be released here, before this handler
            // returns — UIKit kills the app if it is still held, and asking
            // the stage to stop is not the same as it having stopped. Neither
            // `SpeechAnalyzer.analyzeSequence` nor a Core ML pass has a
            // cancellation point on the scale of the grace period, so waiting
            // for `stage.value` to unwind is exactly the termination UIKit
            // documents. Cancellation is still requested; already-persisted
            // prior stages remain valid and the next pass resumes from them.
            assertion.end()
            stage.cancel()
        }
    assertion.arm(identifier)
    defer { assertion.end() }
    return try await withTaskCancellationHandler {
        try await stage.value
    } onCancel: {
        stage.cancel()
    }
}

// MARK: - Feed refresh and run history

enum BackgroundRunHistory {
    static let refreshDateKey = "lastBackgroundRefreshAt"
    static let refreshOutcomeKey = "lastBackgroundRefreshOutcome"
    static let refreshCountKey = "lastBackgroundRefreshFeedCount"
    static let processingDateKey = "lastBackgroundProcessingAt"
    static let processingOutcomeKey = "lastBackgroundProcessingOutcome"
    static let processingCountKey = "lastBackgroundProcessingEpisodeCount"

    static func recordRefresh(outcome: String, feeds: Int,
                              defaults: UserDefaults = .standard) {
        defaults.set(Date.now, forKey: refreshDateKey)
        defaults.set(outcome, forKey: refreshOutcomeKey)
        defaults.set(feeds, forKey: refreshCountKey)
    }

    static func recordProcessing(outcome: String, episodes: Int,
                                 defaults: UserDefaults = .standard) {
        defaults.set(Date.now, forKey: processingDateKey)
        defaults.set(outcome, forKey: processingOutcomeKey)
        defaults.set(episodes, forKey: processingCountKey)
    }
}

struct BackgroundRefreshPass {
    static let budget: TimeInterval = 20
    static let cursorKey = "backgroundRefreshCursor"

    static func hasTimeRemaining(startedAt: Date, now: Date = .now,
                                 budget: TimeInterval = budget) -> Bool {
        now.timeIntervalSince(startedAt) < budget
    }

    static func ordered(_ podcasts: [Podcast],
                        defaults: UserDefaults = .standard) -> [Podcast] {
        let staleFirst = podcasts.sorted {
            ($0.lastRefreshedAt ?? .distantPast) < ($1.lastRefreshedAt ?? .distantPast)
        }
        guard staleFirst.count > 1,
              let cursor = defaults.string(forKey: cursorKey),
              let index = staleFirst.firstIndex(where: { $0.feedURL == cursor }) else {
            return staleFirst
        }
        let next = staleFirst.index(after: index)
        return Array(staleFirst[next...]) + Array(staleFirst[..<next])
    }

    static func markAttempt(_ podcast: Podcast,
                            defaults: UserDefaults = .standard) {
        defaults.set(podcast.feedURL, forKey: cursorKey)
    }
}

@MainActor
enum FeedRefresh {
    /// Returns true for both a parsed 2xx response and a cache-validating 304.
    @discardableResult
    static func refresh(_ podcast: Podcast, context: ModelContext,
                        app: AppModel? = nil, pipeline: Pipeline? = nil,
                        timeout: TimeInterval = 10) async -> Bool {
        let validators = FeedValidators(eTag: podcast.feedETag,
                                        lastModified: podcast.feedLastModified)
        do {
            let result = try await FeedService.fetch(
                podcast.feedURL, validators: validators, timeout: timeout)
            switch result {
            case .notModified(let returned):
                podcast.feedETag = returned.eTag
                podcast.feedLastModified = returned.lastModified
                podcast.lastRefreshedAt = .now
                Persistence.save(context, operation: "Validate podcast feed",
                                 pipeline: pipeline)
            case .modified(let parsed, let returned):
                guard !parsed.items.isEmpty,
                      let refreshed = addPodcast(
                        feed: podcast.feedURL, parsed: parsed, context: context,
                        app: app, pipeline: pipeline) else { return false }
                refreshed.feedETag = returned.eTag
                refreshed.feedLastModified = returned.lastModified
                Persistence.save(context, operation: "Save feed validators",
                                 pipeline: pipeline)
            }
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Background processing

@MainActor
enum BackgroundWork {
    private static var pipelineProvider: (() -> Pipeline?)?
    private static var contextProvider: (() -> ModelContext?)?
    private static var registered = false
    private static var registeredContinuedSlots: [String] = []
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "ListenArc",
        category: "BackgroundWork")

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

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundIdentifiers.processing, using: nil
        ) { task in
            guard let task = task as? BGProcessingTask else { return }
            Task { @MainActor in handleProcessing(task) }
        }
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundIdentifiers.refresh, using: nil
        ) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            Task { @MainActor in handleRefresh(task) }
        }
        // Submitting an identifier with no registered launch handler raises
        // NSInternalInconsistencyException from inside BGTaskScheduler, which
        // Swift cannot catch — it terminates the app. Only slots that really
        // registered are ever submitted.
        registeredContinuedSlots = BackgroundIdentifiers.continuedSlots.filter { identifier in
            BGTaskScheduler.shared.register(
                forTaskWithIdentifier: identifier, using: nil
            ) { task in
                guard let task = task as? BGContinuedProcessingTask else { return }
                Task { @MainActor in handleContinuedProcessing(task) }
            }
        }
        // Drop assignments for slots this build no longer registers, so a
        // renamed or reduced pool cannot leave unreachable entries behind.
        let live = Set(registeredContinuedSlots)
        let assignments = continuedSlots().filter { live.contains($0.key) }
        setContinuedSlots(assignments)

        logger.info("""
            Registered background launch handlers; \
            continued slots: \(registeredContinuedSlots.count, privacy: .public)
            """)
    }

    static func scheduleAll() {
        // Submitting the same identifier replaces the pending request, so
        // backgrounding with work already waiting must not push processing
        // three hours out. The floor is a cadence for periodic sweeps, not a
        // delay applied to episodes the user is waiting on.
        let hasPendingWork = contextProvider?()
            .map { !pendingEpisodes(in: $0).isEmpty } ?? false
        schedule(processing: true, immediate: hasPendingWork)
        schedule(processing: false)
        logPendingRequests()
    }

    private static func schedule(processing: Bool, immediate: Bool = false) {
        do {
            if processing {
                // Podcasts change over hours, not minutes. Let the system pick
                // the useful idle window instead of creating needless wakeups.
                try submitProcessing(earliestBeginDate: immediate
                                     ? nil
                                     : Date(timeIntervalSinceNow: 3 * 60 * 60))
            } else {
                let request = BGAppRefreshTaskRequest(
                    identifier: BackgroundIdentifiers.refresh)
                request.earliestBeginDate = Date(timeIntervalSinceNow: 3 * 60 * 60)
                try BGTaskScheduler.shared.submit(request)
            }
        } catch {
            logger.debug("Background submission unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    static func submitProcessingSoon() {
        try? submitProcessing(earliestBeginDate: nil)
    }

    private static func submitProcessing(earliestBeginDate: Date?) throws {
        let request = BGProcessingTaskRequest(identifier: BackgroundIdentifiers.processing)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = UserDefaults.standard.bool(
            forKey: AppDefaults.prepareOnlyWhileChargingKey)
        request.earliestBeginDate = earliestBeginDate
        try BGTaskScheduler.shared.submit(request)
    }

    /// Direct user actions get an immediate system-owned task and progress UI.
    /// Durable downloading is also started up front, so even a rejected request
    /// still survives ordinary app suspension.
    static func prepareNow(_ episode: Episode, pipeline: Pipeline) {
        guard episode.processing != .ready else { return }
        BackgroundDownloader.shared.start(guid: episode.guid,
                                          from: episode.enclosureURL)
        submitContinuedProcessing(for: episode)
        pipeline.process(episode)
        // A continued-processing request can be refused outright when the
        // per-app limit is reached, so always leave a BGProcessing successor
        // queued rather than making the tap depend on getting a slot.
        submitProcessingSoon()
    }

    private static func submitContinuedProcessing(for episode: Episode) {
        // No registered slot means no submittable identifier. Skipping is the
        // only safe option: BGTaskScheduler raises an uncatchable exception
        // for an unregistered identifier rather than throwing.
        guard !registeredContinuedSlots.isEmpty else { return }

        var slots = continuedSlots()
        // Reuse this episode's slot, else a free one, else the oldest. That
        // last fallback matters: a slot whose task died with the process is
        // never released, and without reuse two of those would wedge the
        // feature permanently. Replacing a pending request is the documented
        // behaviour for a repeated identifier, and the episode being displaced
        // still has its BGProcessing successor and its foreground job.
        let identifier = slots.first(where: { $0.value == episode.guid })?.key
            ?? registeredContinuedSlots.first(where: { slots[$0] == nil })
            ?? registeredContinuedSlots[0]

        slots[identifier] = episode.guid
        setContinuedSlots(slots)

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: "Preparing episode",
            subtitle: episode.title)
        request.strategy = .queue
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            releaseContinuedSlot(identifier)
            // Foreground pipeline work and its durable download still proceed.
            logger.debug("Continued processing unavailable: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func continuedSlots() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: continuedSlotsKey)
            as? [String: String] ?? [:]
    }

    private static func setContinuedSlots(_ slots: [String: String]) {
        UserDefaults.standard.set(slots, forKey: continuedSlotsKey)
    }

    private static func releaseContinuedSlot(_ identifier: String) {
        var slots = continuedSlots()
        guard slots.removeValue(forKey: identifier) != nil else { return }
        setContinuedSlots(slots)
    }

    private static func handleProcessing(_ task: BGProcessingTask) {
        schedule(processing: true)

        guard let pipeline = pipelineProvider?(),
              let context = contextProvider?() else {
            BackgroundRunHistory.recordProcessing(outcome: "Unavailable", episodes: 0)
            task.setTaskCompleted(success: false)
            return
        }

        let work = Task { @MainActor in
            var advanced = 0
            for episode in pendingEpisodes(in: context) {
                if Task.isCancelled { break }
                let before = episode.processing
                await pipeline.processAndWait(episode)
                if episode.processing != before { advanced += 1 }
            }
            return advanced
        }
        task.expirationHandler = { work.cancel() }

        Task { @MainActor in
            let advanced = await work.value
            let success = !work.isCancelled
            let outcome = success ? "Completed" : "Expired"
            BackgroundRunHistory.recordProcessing(outcome: outcome, episodes: advanced)
            logger.info("Processing run \(outcome, privacy: .public); advanced \(advanced) episodes")
            // An expired run leaves its remaining episodes checkpointed. Pull
            // the successor submitted at the top of this handler back in from
            // the periodic floor so the rest is not held for three hours.
            if !pendingEpisodes(in: context).isEmpty { submitProcessingSoon() }
            task.setTaskCompleted(success: success)
        }
    }

    private static func handleRefresh(_ task: BGAppRefreshTask) {
        schedule(processing: false)

        guard let context = contextProvider?() else {
            BackgroundRunHistory.recordRefresh(outcome: "Unavailable", feeds: 0)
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
        task.expirationHandler = { work.cancel() }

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
            logger.info("Refresh run \(outcome, privacy: .public); refreshed \(result.refreshed) feeds")
            // A bounded partial pass is intentional success. The persisted
            // cursor gives the next launch a fair continuation point.
            task.setTaskCompleted(success: !work.isCancelled)
            submitProcessingSoon()
        }
    }

    private static func handleContinuedProcessing(_ task: BGContinuedProcessingTask) {
        guard let pipeline = pipelineProvider?(),
              let context = contextProvider?(),
              let episode = episode(forContinuedIdentifier: task.identifier,
                                    context: context) else {
            releaseContinuedSlot(task.identifier)
            task.setTaskCompleted(success: false)
            return
        }

        task.progress.totalUnitCount = 100
        if episode.processing == .ready {
            task.progress.completedUnitCount = 100
            releaseContinuedSlot(task.identifier)
            BackgroundRunHistory.recordProcessing(
                outcome: "Already prepared", episodes: 0)
            task.setTaskCompleted(success: true)
            return
        }
        task.progress.completedUnitCount = 0
        let work = Task { @MainActor in
            let reporter = Task { @MainActor in
                while !Task.isCancelled {
                    let value = pipeline.progress(for: episode.guid)?.value
                        ?? Pipeline.forecast(for: episode)
                    let fractions = [value.download.fraction,
                                     value.transcribe.fraction,
                                     value.analyze.fraction]
                    let completed = Int64((fractions.reduce(0, +) / 3 * 100).rounded())
                    task.progress.completedUnitCount = min(99, max(0, completed))
                    task.updateTitle("Preparing episode", subtitle: value.currentLabel)
                    try? await Task.sleep(for: .milliseconds(500))
                }
            }
            await pipeline.processAndWait(episode)
            reporter.cancel()
            task.progress.completedUnitCount = episode.processing == .ready ? 100 : 99
        }
        task.expirationHandler = { work.cancel() }
        Task { @MainActor in
            await work.value
            releaseContinuedSlot(task.identifier)
            let success = !work.isCancelled && episode.processing == .ready
            BackgroundRunHistory.recordProcessing(
                outcome: success ? "Continued task completed" : "Continued task expired",
                episodes: success ? 1 : 0)
            logger.info("Continued processing finished; success=\(success)")
            task.setTaskCompleted(success: success)
        }
    }

    private static func episode(forContinuedIdentifier identifier: String,
                                context: ModelContext) -> Episode? {
        guard let guid = continuedSlots()[identifier] else { return nil }
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.guid == guid })
        descriptor.fetchLimit = 1
        return (try? context.fetch(descriptor))?.first
    }

    private static func logPendingRequests() {
        let log = logger
        BGTaskScheduler.shared.getPendingTaskRequests { requests in
            log.debug("Pending background requests: \(requests.map(\.identifier).joined(separator: ", "), privacy: .public)")
        }
    }

    /// Episodes that still need automated work, deduplicated across queue and
    /// per-podcast latest-N rules.
    static func pendingEpisodes(in context: ModelContext) -> [Episode] {
        let podcasts = (try? context.fetch(FetchDescriptor<Podcast>())) ?? []
        let autoPrepareQueued = UserDefaults.standard.bool(
            forKey: AppDefaults.autoPrepareQueuedEpisodesKey)

        func eligible(_ episode: Episode) -> Bool {
            episode.processing != .ready &&
            episode.processing != .failed &&
            !episode.isCompleted &&
            !episode.enclosureURL.isEmpty
        }

        var episodesByGUID: [String: Episode] = [:]
        if autoPrepareQueued {
            // The queue is a handful of rows; the episode table is the whole
            // library. Ask for the queue.
            let queued = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.addedToQueueAt != nil })
            for episode in (try? context.fetch(queued)) ?? [] where eligible(episode) {
                episodesByGUID[episode.guid] = episode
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
                episodesByGUID[episode.guid] = episode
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
            return left.pubDate > right.pubDate
        }
    }

    /// Re-attach audio that a background download delivered while the app was
    /// suspended or terminated. The filename is derived from the GUID, so the
    /// file is findable without any bookkeeping surviving the process.
    static func reconcileDownloads(in context: ModelContext,
                                   pipeline: Pipeline? = nil) {
        // Only a transfer this app actually started can deliver a file, so ask
        // about those episodes rather than reading the library. The old form
        // fetched every episode and probed the filesystem per row — 677 ms on
        // a 6,000-episode library, and it ran twice on every foreground.
        let guids = BackgroundDownloader.inFlightGUIDs
        guard !guids.isEmpty else { return }

        // One directory listing, not a `fileExists` probe per episode. The
        // per-episode form also re-entered `audioDirectory`, which attempts a
        // `createDirectory` every time.
        let directory = BackgroundDownloader.audioDirectory
        let present = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        guard !present.isEmpty else { return }

        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { guids.contains($0.guid) })
        let candidates = (try? context.fetch(descriptor)) ?? []
        var changed = false
        for episode in candidates where episode.localFileName == nil {
            guard let url = URL(string: episode.enclosureURL) else { continue }
            let name = BackgroundDownloader.fileName(for: episode.guid, url: url)
            if present.contains(name) {
                episode.localFileName = name
                BackgroundDownloader.clearInFlight(episode.guid)
                changed = true
            }
        }
        if changed {
            Persistence.save(context, operation: "Reconcile background downloads",
                             pipeline: pipeline)
        }
    }
}

// MARK: - App delegate

private final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Owns launch-time background registration and URL-session event delivery.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions:
                        [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // This delegate callback is the last safe registration point. A SwiftUI
        // view task is too late and might never run on a background relaunch.
        BackgroundWork.registerLaunchHandlers()
        BackgroundDownloader.shared.activate()
        return true
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        // UIKit hands this over as a non-Sendable closure; it is documented to
        // be called on the main thread, so hop back there to invoke it.
        let box = UncheckedBox(completionHandler)
        BackgroundDownloader.shared.systemCompletionHandler = {
            DispatchQueue.main.async { box.value() }
        }
        BackgroundDownloader.shared.activate()
    }
}
