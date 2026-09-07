import Foundation
import BackgroundTasks
import UIKit

/// Ends one `beginBackgroundTask` assertion exactly once.
///
/// Both halves of that "exactly once" are fatal to get wrong. UIKit terminates
/// the app when an expiration handler returns with its assertion still held,
/// and it traps when the same identifier is ended twice — so the handler and
/// the normal exit have to race for the same one-shot rather than each owning
/// their own `endBackgroundTask` call.
final class BackgroundStageAssertion: @unchecked Sendable {
    private let lock = NSLock()
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private var ended = false

    /// Adopt the identifier `beginBackgroundTask` returned. If expiration
    /// somehow beat the assignment, end it immediately instead of storing it.
    func arm(_ value: UIBackgroundTaskIdentifier) {
        Diagnostics.emit("runtime.assertion.arm", fields: ["identifier": "\(value.rawValue)", "invalid": "\(value == .invalid)"])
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
        Diagnostics.emit("runtime.assertion.end")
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
func onMainActor(_ body: @escaping @MainActor () -> Void) {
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
    private(set) static var diagnosticGrantIDs: Set<String> = []
    private static var computeGrants: Set<String> = []
    private static var grantMembers: [String: Set<String>] = [:]
    private static var stages: [String: (Bool) -> Void] = [:]
    static var permitsCompute: Bool {
        UIApplication.shared.applicationState != .background || !computeGrants.isEmpty
    }
    static func permitsCompute(for episode: String?, foreground: Bool? = nil) -> Bool {
        if foreground ?? (UIApplication.shared.applicationState != .background) { return true }
        return computeGrants.contains { id in
            guard let members = grantMembers[id] else { return true }
            return episode.map(members.contains) ?? false
        }
    }
    static func bind(_ id: String?, episodes: Set<String>) {
        if let id { grantMembers[id] = episodes }
    }

    static func registerStage(episode: String? = nil, _ cancel: @escaping () -> Void) -> String {
        let id = UUID().uuidString
        stages[id] = { foreground in if !permitsCompute(for: episode, foreground: foreground) { cancel() } }
        return id
    }
    static func unregisterStage(_ id: String) { stages.removeValue(forKey: id) }
    static func pauseUnownedStages(foreground: Bool? = nil) {
        let foreground = foreground ?? (UIApplication.shared.applicationState != .background)
        for cancel in Array(stages.values) { cancel(foreground) }
    }


    static var hasLiveSystemTask: Bool { liveSystemTasks > 0 }

    @discardableResult
    static func beginSystemTask(compute: Bool = true) -> String? {
        liveSystemTasks += 1
        let id: String? = UUID().uuidString
        if let id {
            diagnosticGrantIDs.insert(id)
            if compute { computeGrants.insert(id) }
        }
        Diagnostics.emit("runtime.grant.begin", fields: ["live_count": "\(liveSystemTasks)", "grant": id ?? "start_not_observed"])
        return id
    }

    static func endSystemTask(_ id: String? = nil) {
        let id = id ?? diagnosticGrantIDs.first
        liveSystemTasks = max(0, liveSystemTasks - 1)
        if let id { diagnosticGrantIDs.remove(id) }
        if let id { computeGrants.remove(id) }
        if let id { grantMembers.removeValue(forKey: id) }
        Diagnostics.emit("runtime.grant.end", fields: ["live_count": "\(liveSystemTasks)", "grant": id ?? "start_not_observed"])
        pauseUnownedStages()
    }

    /// UIKit's short assertion and BGTaskScheduler's runtime grant are
    /// independent. Expiry of the former carries no information while the
    /// latter still holds the process alive, so cancelling then would destroy
    /// exactly the checkpointed work the system granted time to finish.
    static func handleStageExpiration(
        named name: String, foreground: Bool? = nil, cancel: () -> Void
    ) {
        if (foreground ?? (UIApplication.shared.applicationState != .background)) || !computeGrants.isEmpty {
            Diagnostics.emit("runtime.assertion.expired", outcome: "observed", fields: ["stage": name, "decision": "continue", "live_count": "\(liveSystemTasks)"])
        } else {
            Diagnostics.emit("runtime.assertion.expired", outcome: "paused", fields: ["stage": name, "decision": "cancel", "live_count": "\(liveSystemTasks)"])
            cancel()
        }
    }

    static func resetForTesting() {
        liveSystemTasks = 0
        diagnosticGrantIDs.removeAll()
        computeGrants.removeAll()
        grantMembers.removeAll()
        stages.removeAll()
    }
}

/// Pure one-shot used at the OS task boundary. Expiration and delayed work
/// completion may both arrive, but only the first owns `setTaskCompleted`.
struct BackgroundTaskCompletionGate: Sendable {
    private(set) var isCompleted = false

    mutating func claim() -> Bool {
        guard !isCompleted else { return false }
        isCompleted = true
        return true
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
final class ContinuedTaskSession {
    private let task: BGContinuedProcessingTask
    private let identifier: String
    private let diagnosticGrant: String?
    private var reporter: Task<Void, Never>?
    private var completionGate = BackgroundTaskCompletionGate()
    var isCompleted: Bool { completionGate.isCompleted }
    var leaseID: String? { diagnosticGrant }

    init(task: BGContinuedProcessingTask) {
        self.task = task
        self.identifier = task.identifier
        diagnosticGrant = BackgroundRuntime.beginSystemTask()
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
        Diagnostics.emit("runtime.continued.complete", outcome: success ? "succeeded" : "failed",
                         fields: ["identifier": identifier, "already_completed": "\(isCompleted)"])
        guard completionGate.claim() else { return }
        DiagnosticRecorder.shared.requestFlush()
        reporter?.cancel()
        reporter = nil
        BackgroundWork.releaseContinuedSlot(identifier)
        BackgroundRuntime.endSystemTask(diagnosticGrant)
        task.setTaskCompleted(success: success)
    }
}

/// A short UIApplication grace assertion for one checkpointed pipeline stage.
/// This is measured in seconds, not minutes; BGProcessing/continued processing
/// remain the mechanisms for sustained work.
@MainActor
func withBackgroundStage<T: Sendable>(
    _ name: String,
    episodeID: String? = nil,
    operation: @escaping @MainActor () async throws -> T
) async throws -> T {
    let episodeID = episodeID ?? Diagnostics.episode
    guard name == "download" || BackgroundRuntime.permitsCompute(for: episodeID) else {
        Diagnostics.emit("stage.admission", outcome: "paused", fields: ["stage": name, "reason": "no_compute_owner"])
        throw CancellationError()
    }
    let stage = Task { @MainActor in
        DiagnosticContext.snapshot(reason: "stage_\(name)")
        return try await Diagnostics.$episode.withValue(episodeID) {
            try await Diagnostics.withOperation("stage.\(name)", body: operation)
        }
    }
    let assertion = BackgroundStageAssertion()
    let stageID = BackgroundRuntime.registerStage(episode: episodeID) { stage.cancel() }
    defer { BackgroundRuntime.unregisterStage(stageID) }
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
