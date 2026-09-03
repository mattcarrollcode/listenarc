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

    /// Concrete continued-processing identifiers. `BGTaskScheduler.register`
    /// **rejects a wildcard identifier** —
    /// registering `app.listenarc.prepare.*` logs "Registration rejected; …
    /// is not advertised in the application's Info.plist" and returns false,
    /// even though `BGTaskSchedulerPermittedIdentifiers` advertises exactly
    /// that wildcard. The plist wildcard only permits the concrete names
    /// below; each one still has to be registered by name at launch.
    ///
    /// These are deliberately unrelated to pipeline concurrency: slot 0 is
    /// the queue drainer and slot 1 is the direct, jump-the-queue request. The
    /// Info.plist permits exactly these names, so keeping them concrete also
    /// prevents a permitted-but-unregistered submission from terminating us.
    static let continuedDrainer = "\(continuedPrefix)0"
    static let continuedDirect = "\(continuedPrefix)1"
    static let continuedSlots = [continuedDrainer, continuedDirect]
}

/// Main-actor admission closes the gap before `URLSession.allTasks` returns.
/// Both `start` and `download` claim here synchronously, so only the winner may
/// create a transfer even when neither asynchronous duplicate check has run.
@MainActor
enum BackgroundDownloadStartGate {
    private static var starting: Set<String> = []

    static func claim(_ guid: String) -> Bool {
        starting.insert(guid).inserted
    }

    static func release(_ guid: String) {
        starting.remove(guid)
    }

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

    /// The transfer policy, separated from the session so it can be asserted
    /// without standing up a real background session. These flags decide
    /// whether a queued episode ever actually arrives.
    static func makeSessionConfiguration(
        identifier: String = BackgroundIdentifiers.downloadSession
    ) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        // Not discretionary. Every transfer this session runs was asked for —
        // the person queued the episode, tapped Prepare, or subscribed to a
        // show with automation on. `isDiscretionary` hands the start time to
        // the system, which waits for charging and Wi-Fi and may hold an
        // enclosure for hours; the symptom is an episode that just never
        // downloads. The session is still a *background* session, so transfers
        // survive suspension and termination either way.
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        // These three have to agree. `allowsCellularAccess = true` alone is
        // not enough: iOS classifies cellular as expensive, so leaving
        // `allowsExpensiveNetworkAccess` false silently blocked every transfer
        // that was not on Wi-Fi. Constrained (Low Data Mode) stays off — that
        // one is an explicit request from the person to stop bulk transfers.
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = false
        return config
    }

    private lazy var session: URLSession = {
        URLSession(configuration: Self.makeSessionConfiguration(),
                   delegate: self, delegateQueue: nil)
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

    @MainActor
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

        let ownsStart = BackgroundDownloadStartGate.claim(guid)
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
            if existing == nil && ownsStart {
                let task = session.downloadTask(with: url)
                task.taskDescription = guid
                task.resume()
            }
        }
    }

    /// Start a durable background download without waiting for it. Used by a
    /// refresh task whose process may be reclaimed before the transfer ends.
    @MainActor
    func start(guid: String, from urlString: String) {
        guard let url = URL(string: urlString) else { return }
        let name = Self.fileName(for: guid, url: url)
        let dest = Self.audioDirectory.appending(path: name)
        guard !FileManager.default.fileExists(atPath: dest.path) else { return }
        guard BackgroundDownloadStartGate.claim(guid) else { return }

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
        // Delegate callbacks arrive off the actor. Release on the main actor,
        // where every creation claim is serialized, before a resumed pipeline
        // can make another foreground request for this GUID.
        Task { @MainActor in BackgroundDownloadStartGate.release(guid) }
        lock.lock()
        let continuation = continuations.removeValue(forKey: guid)
        progressHandlers.removeValue(forKey: guid)
        lock.unlock()

        if let continuation {
            // A live pipeline job received the result, so it is about to write
            // `localFileName` itself and the next launch has nothing to
            // reconcile for this episode.
            Self.clearInFlight(guid)
            continuation.resume(with: result)
            return
        }

        // Nobody was waiting. This is the case the in-flight list exists for:
        // iOS relaunched us in the background purely to deliver this event, so
        // the process that started the transfer — and the continuation that
        // would have persisted the filename — is gone. Clearing the marker
        // here used to strand the file, because `reconcileDownloads` reads
        // exactly this list to decide which episodes to attach. Keep the guid
        // until reconciliation has written it to the store, and let a failed
        // transfer go so it is retried rather than reconciled forever.
        if case .failure = result { Self.clearInFlight(guid) }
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

    /// Every event in this batch has been delivered.
    ///
    /// On a background relaunch this is the only chance to act on them. The
    /// delegate callbacks above moved files into place but wrote nothing to
    /// the store, and there is no scene — so `RootView.catchUpForegroundWork`
    /// never runs and `scenePhase` never reaches `.background`, which is what
    /// otherwise schedules the follow-on work. Without this hop, a download
    /// that completed while the app was suspended sat on disk, unattached and
    /// untranscribed, until the person next opened the app.
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = storedSystemCompletionHandler
        storedSystemCompletionHandler = nil
        lock.unlock()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let assertion = BackgroundStageAssertion()
                let identifier = UIApplication.shared.beginBackgroundTask(
                    withName: "ListenArc.download-delivery") {
                        assertion.end()
                    }
                assertion.arm(identifier)
                // G3 — every event that could yield runtime chains to the next
                // one. Keep the UIKit assertion across the store write, pending
                // scan, and scheduler XPC call; suspension between those steps
                // otherwise strands a successfully delivered file.
                BackgroundWork.resumeAfterBackgroundDownloads()
                assertion.end()
            }
            // Documented contract: call this once the events are handled, or
            // the system takes the app's background time away next launch.
            handler?()
        }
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

/// Runs `body` on the main actor, immediately when already there.
///
/// `BGTaskScheduler` callbacks arrive on the queue their handler was
/// registered with. That is `.main` here, but a wrong assumption traps, and a
/// trap inside background-task plumbing is precisely the failure this file
/// exists to stop — so it is checked rather than assumed.
private func onMainActor(_ body: @escaping @MainActor () -> Void) {
    if Thread.isMainThread {
        MainActor.assumeIsolated(body)
    } else {
        DispatchQueue.main.async { MainActor.assumeIsolated(body) }
    }
}

/// Process-wide ownership of system-granted runtime. A count, rather than a
/// Boolean, is required because a continued task and a processing task can
/// overlap briefly while handing work to one another.
@MainActor
enum BackgroundRuntime {
    private static var liveSystemTasks = 0
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "ListenArc",
        category: "BackgroundRuntime")

    static var hasLiveSystemTask: Bool { liveSystemTasks > 0 }

    static func beginSystemTask() {
        liveSystemTasks += 1
    }

    static func endSystemTask() {
        liveSystemTasks = max(0, liveSystemTasks - 1)
    }

    /// UIKit's short assertion and BGTaskScheduler's runtime grant are
    /// independent. Expiry of the former carries no information while the
    /// latter still holds the process alive, so cancelling then would destroy
    /// exactly the checkpointed work the system granted time to finish.
    static func handleStageExpiration(
        named name: String, cancel: () -> Void
    ) {
        if hasLiveSystemTask {
            logger.info("UIKit assertion expired for \(name, privacy: .public); system task remains live, continuing stage")
        } else {
            logger.info("UIKit assertion expired for \(name, privacy: .public); no system task is live, pausing stage")
            cancel()
        }
    }

    static func resetForTesting() {
        liveSystemTasks = 0
    }
}

/// The system-facing half of one continued-processing task.
///
/// `setTaskCompleted` has to be called exactly once. Never, and the system
/// kills the app for holding a task past its time; twice, and it kills the app
/// for completing a finished one. Expiration and the work finishing both want
/// to call it, so the decision lives here instead of in a flag each of them
/// checks — and the progress reporter is owned here too, so expiring the task
/// stops it in the same step.
@MainActor
private final class ContinuedTaskSession {
    private let task: BGContinuedProcessingTask
    private let identifier: String
    private var reporter: Task<Void, Never>?
    private(set) var isCompleted = false

    init(task: BGContinuedProcessingTask) {
        self.task = task
        self.identifier = task.identifier
        BackgroundRuntime.beginSystemTask()
    }

    func observe(with reporter: Task<Void, Never>) {
        guard !isCompleted else {
            // Expired before reporting even began.
            reporter.cancel()
            return
        }
        self.reporter = reporter
    }

    func complete(success: Bool) {
        guard !isCompleted else { return }
        isCompleted = true
        reporter?.cancel()
        reporter = nil
        BackgroundWork.releaseContinuedSlot(identifier)
        BackgroundRuntime.endSystemTask()
        task.setTaskCompleted(success: success)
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
            // returns — UIKit kills the app if it is still held. G1 — runtime
            // loss never destroys work — means cancellation is requested only
            // when this was the last grant; a live BG task, not this assertion,
            // is then the authority on whether the process may continue.
            assertion.end()
            BackgroundRuntime.handleStageExpiration(named: name) {
                stage.cancel()
            }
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

struct BackgroundPreparationDrainResult: Equatable {
    let attempted: Int
    let advanced: Int
    let expired: Bool
    let remaining: Int
}

/// Shared queue-draining loop for the continued task and Simulator logic
/// tests. It re-fetches after every episode so work requested during a live
/// pass joins that same grant, while the attempted set prevents a retryable
/// failure from spinning forever inside one grant.
@MainActor
enum BackgroundPreparationDrainer {
    static func run(
        fetchPending: () -> [Episode],
        isExpired: () -> Bool,
        willProcess: (Episode, Int, Int) -> Void = { _, _, _ in },
        process: (Episode) async -> Void
    ) async -> BackgroundPreparationDrainResult {
        var attemptedGUIDs: Set<String> = []
        var attempted = 0
        var advanced = 0
        var seenGUIDs = Set(fetchPending().map(\.guid))

        while !isExpired() {
            let pending = fetchPending()
            seenGUIDs.formUnion(pending.map(\.guid))
            guard let episode = pending.first(where: {
                !attemptedGUIDs.contains($0.guid)
            }) else { break }

            willProcess(episode, attempted, max(1, seenGUIDs.count))
            attemptedGUIDs.insert(episode.guid)
            let before = episode.processing
            await process(episode)
            attempted += 1
            if episode.processing != before { advanced += 1 }
        }

        return BackgroundPreparationDrainResult(
            attempted: attempted,
            advanced: advanced,
            expired: isExpired(),
            remaining: fetchPending().count)
    }
}

@MainActor
private final class ContinuedDrainerProgress {
    var episode: Episode?
    var completed = 0
    var advanced = 0
    var total = 1
}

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
            logger.error("""
                Background launch handler rejected \
                (processing: \(registeredProcessing, privacy: .public), \
                refresh: \(registeredRefresh, privacy: .public)); \
                those requests will not be submitted this launch
                """)
        }
        logger.info("""
            Registered background launch handlers; \
            continued slots: \(registeredContinuedSlots.count, privacy: .public)
            """)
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
    private static func submit(_ request: BGTaskRequest, describedAs what: String) {
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            logger.error("""
                \(what, privacy: .public) not scheduled: \
                \(error.localizedDescription, privacy: .public)
                """)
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
        guard let context = contextProvider?() else { return }
        let reconciled = reconcileDownloads(
            in: context, pipeline: pipelineProvider?())
        let pending = pendingEpisodes(in: context)
        if chainDownloadDelivery(
            reconciled: reconciled, hasPending: !pending.isEmpty,
            submit: { submitProcessingSoon(pending: pending) }) {
            logger.info("Background download batch delivered; queued a processing pass")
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
        // Only the download stage touches the network. Once the audio is on
        // disk the pass is transcription and detection, both entirely local,
        // and an unnecessary constraint only narrows the windows in which iOS
        // will agree to run the task at all.
        let episodes = pending
            ?? contextProvider?().map { pendingEpisodes(in: $0) }
            ?? []
        request.requiresNetworkConnectivity = episodes.contains {
            $0.verifiedLocalURL == nil
        }
        request.requiresExternalPower = UserDefaults.standard.bool(
            forKey: AppDefaults.prepareOnlyWhileChargingKey)
        request.earliestBeginDate = earliestBeginDate
        submit(request, describedAs: "Background processing")
    }

    /// Direct user actions get their own system progress UI and also keep the
    /// pipeline-wide drainer alive for everything else that is pending.
    static func prepareNow(_ episode: Episode, pipeline: Pipeline) {
        guard episode.processing != .ready else { return }
        pipeline.recordPreparationRequest(episode)
        startPreparation(episode, pipeline: pipeline)
        submitDirectContinuedProcessing(for: episode)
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
        BackgroundDownloader.shared.start(guid: episode.guid,
                                          from: episode.enclosureURL)
        pipeline.process(episode)
        if scheduleContinuation { continueForegroundPreparations() }
    }

    /// Batch automation calls this once after admitting all of its episodes;
    /// repeating either XPC submission per row only replaces the same pending
    /// request and turns a foreground sweep into avoidable launch work.
    static func continueForegroundPreparations() {
        submitForegroundDrainer()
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
        submit(request, describedAs: "Continued preparation drainer")
    }

    private static func submitDirectContinuedProcessing(for episode: Episode) {
        // No registered slot means no submittable identifier. Skipping is the
        // only safe option: BGTaskScheduler raises an uncatchable exception
        // for an unregistered identifier rather than throwing.
        let identifier = BackgroundIdentifiers.continuedDirect
        guard registeredContinuedSlots.contains(identifier),
              !liveContinuedSlots.contains(identifier) else {
            logger.debug("Direct continued-processing slot is busy; skipping request")
            return
        }

        var slots = continuedSlots()
        slots[identifier] = episode.guid
        setContinuedSlots(slots)

        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: "Preparing episode",
            subtitle: continuedTaskText(episode.title))
        request.strategy = .queue
        // Foreground pipeline work and its durable download proceed either
        // way, so a refusal here is only ever a log line.
        submit(request, describedAs: "Continued processing")
    }

    private static func continuedSlots() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: continuedSlotsKey)
            as? [String: String] ?? [:]
    }

    private static func setContinuedSlots(_ slots: [String: String]) {
        UserDefaults.standard.set(slots, forKey: continuedSlotsKey)
    }

    fileprivate static func releaseContinuedSlot(_ identifier: String) {
        liveContinuedSlots.remove(identifier)
        var slots = continuedSlots()
        guard slots.removeValue(forKey: identifier) != nil else { return }
        setContinuedSlots(slots)
    }

    private static func handleProcessing(_ task: BGProcessingTask) {
        BackgroundRuntime.beginSystemTask()
        schedule(processing: true)

        guard let pipeline = pipelineProvider?(),
              let context = contextProvider?() else {
            BackgroundRunHistory.recordProcessing(outcome: "Unavailable", episodes: 0)
            BackgroundRuntime.endSystemTask()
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
                process: { await pipeline.processAndWait($0) })
        }
        task.expirationHandler = { work.cancel() }

        Task { @MainActor in
            let result = await work.value
            let success = !work.isCancelled
            let outcome = success ? "Completed" : "Expired"
            BackgroundRunHistory.recordProcessing(
                outcome: outcome, episodes: result.advanced)
            logger.info("Processing run \(outcome, privacy: .public); advanced \(result.advanced) episodes")
            // An expired run leaves its remaining episodes checkpointed. Pull
            // the successor submitted at the top of this handler back in from
            // the periodic floor so the rest is not held for three hours.
            let remaining = pendingEpisodes(in: context)
            if !remaining.isEmpty { submitProcessingSoon(pending: remaining) }
            BackgroundRuntime.endSystemTask()
            task.setTaskCompleted(success: success)
        }
    }

    private static func handleRefresh(_ task: BGAppRefreshTask) {
        // A refresh grant is system-granted runtime like any other, and
        // `FeedRefresh` can admit pipeline work through `applyPodcastRules`.
        // Counting it keeps G1's rule honest: while this task holds the
        // process, a UIKit stage assertion expiring is not evidence that the
        // app is about to be suspended.
        BackgroundRuntime.beginSystemTask()
        schedule(processing: false)

        guard let context = contextProvider?() else {
            BackgroundRunHistory.recordRefresh(outcome: "Unavailable", feeds: 0)
            BackgroundRuntime.endSystemTask()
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
            BackgroundRuntime.endSystemTask()
            // A bounded partial pass is intentional success. The persisted
            // cursor gives the next launch a fair continuation point.
            task.setTaskCompleted(success: !work.isCancelled)
            submitProcessingSoon()
        }
    }

    private static func handleContinuedProcessing(_ task: BGContinuedProcessingTask) {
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
                let value = pipeline.progress(for: episode.guid)?.value
                    ?? Pipeline.forecast(for: episode)
                task.progress.completedUnitCount = unitCount(for: value)
                task.updateTitle(continuedTaskText(value.currentLabel),
                                 subtitle: continuedTaskText(episode.title))
                try? await Task.sleep(for: .milliseconds(500))
            }
        })

        Task { @MainActor in
            await work.value
            guard !session.isCompleted else { return }
            let success = episode.processing == .ready
            task.progress.completedUnitCount = success ? 100 : 99
            BackgroundRunHistory.recordProcessing(
                outcome: success ? "Continued task completed" : "Continued task ended",
                episodes: success ? 1 : 0)
            logger.info("Continued processing finished; success=\(success)")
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
        task.progress.totalUnitCount = 100
        task.progress.completedUnitCount = 0

        // Expiry stops the drainer from selecting another episode, but does not
        // cancel the current pipeline stage. The UIKit assertion rule and its
        // checkpoints own safe pausing; destroying work here would violate G1.
        task.expirationHandler = {
            onMainActor {
                guard !session.isCompleted else { return }
                let remaining = pendingEpisodes(in: context)
                BackgroundRunHistory.recordProcessing(
                    outcome: "Continued drainer expired", episodes: state.advanced)
                chainRemainingPreparation(
                    remaining: remaining.count,
                    submit: { submitProcessingSoon(pending: remaining) })
                logger.info("Continued drainer expired; advanced \(state.advanced) episodes; \(remaining.count) remain")
                session.complete(success: false)
            }
        }

        let work = Task { @MainActor in
            await BackgroundPreparationDrainer.run(
                fetchPending: { pendingEpisodes(in: context) },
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
            // G2 — whenever the app has runtime, it works on everything
            // pending. Progress therefore represents completed episodes plus
            // the current episode's three-stage fraction, not one fixed GUID.
            while !Task.isCancelled, !session.isCompleted {
                let perEpisode: Int64
                if let episode = state.episode {
                    let value = pipeline.progress(for: episode.guid)?.value
                        ?? Pipeline.forecast(for: episode)
                    perEpisode = unitCount(for: value)
                    task.updateTitle(continuedTaskText(value.currentLabel),
                                     subtitle: continuedTaskText(episode.title))
                } else {
                    perEpisode = 0
                    task.updateTitle(
                        "Preparing episodes", subtitle: "Checking pending work")
                }
                task.progress.totalUnitCount = Int64(max(1, state.total) * 100)
                task.progress.completedUnitCount = min(
                    task.progress.totalUnitCount - 1,
                    Int64(state.completed * 100) + perEpisode)
                try? await Task.sleep(for: .milliseconds(500))
            }
        })

        Task { @MainActor in
            let result = await work.value
            guard !session.isCompleted else { return }
            let hasRemaining = result.remaining > 0
            task.progress.completedUnitCount = hasRemaining
                ? max(0, task.progress.totalUnitCount - 1)
                : task.progress.totalUnitCount
            let outcome = hasRemaining
                ? "Continued drainer ended with work remaining"
                : "Continued drainer completed"
            BackgroundRunHistory.recordProcessing(
                outcome: outcome, episodes: result.advanced)
            logger.info("\(outcome, privacy: .public); advanced \(result.advanced) episodes")
            // G3 — completing a scarce continued grant with work left always
            // leaves the discretionary processor queued behind it.
            chainRemainingPreparation(
                remaining: result.remaining, submit: { submitProcessingSoon() })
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

    /// Episodes that still need automated work, deduplicated across durable
    /// preparation intent, queue, and per-podcast latest-N rules.
    static func pendingEpisodes(in context: ModelContext) -> [Episode] {
        let podcasts = (try? context.fetch(FetchDescriptor<Podcast>())) ?? []
        let autoPrepareQueued = UserDefaults.standard.bool(
            forKey: AppDefaults.autoPrepareQueuedEpisodesKey)

        // Shared with the foreground automation paths so a background pass and
        // a feed refresh never disagree about what still needs work.
        func eligible(_ episode: Episode) -> Bool { episode.needsPreparation() }

        var episodesByGUID: [String: Episode] = [:]
        // Explicit intent is independent of current automation settings. A
        // person who tapped Prepare must not lose that request merely because
        // the episode is not queued and its show has latest-N disabled.
        let requested = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.preparationRequestedAt != nil })
        for episode in (try? context.fetch(requested)) ?? [] where eligible(episode) {
            episodesByGUID[episode.guid] = episode
        }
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
        let guids = BackgroundDownloader.inFlightGUIDs
        guard !guids.isEmpty else { return false }

        // One directory listing, not a `fileExists` probe per episode. The
        // per-episode form also re-entered `audioDirectory`, which attempts a
        // `createDirectory` every time.
        let directory = BackgroundDownloader.audioDirectory
        let present = Set(
            (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
        guard !present.isEmpty else { return false }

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
        return changed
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
