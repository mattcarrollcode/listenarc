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

/// The kinds of work one episode's preparation is made of.
enum PreparationStage: String, Sendable, CaseIterable {
    case download
    case transcribe
    case detect
    case chapters
}

/// The execution contexts iOS gives the app, and what each may start (G5 in
/// docs/plans/archive/SILENT-BACKGROUND-PREPARATION.md). None of them shows system UI (G4):
/// the app never submits a continued-processing task.
enum PreparationWindow: String, Sendable, CaseIterable {
    case foreground
    /// The roughly 30 seconds UIKit assertions keep running after the app
    /// leaves the screen.
    case leavingGrace
    case processingOnPower
    case processingOnBattery
    case refresh
    case downloadDelivery
    /// Experimental: background audio playback, limited to one episode.
    case playback
    case suspended

    /// Whether a stage may start in this window.
    func admitsNew(_ stage: PreparationStage) -> Bool {
        switch self {
        case .foreground, .processingOnPower, .processingOnBattery, .playback:
            // On battery, chapters run last and a rate limit only pauses them.
            return true
        case .leavingGrace, .refresh:
            // Every stage checkpoints, so starting one banks progress even if
            // the window ends first (transcription ~40x realtime, a chapter
            // chunk only when enough time is left; see `admitsNew` below).
            return true
        case .downloadDelivery:
            // Attach the file, start the next download, and begin transcribing.
            return stage == .download || stage == .transcribe
        case .suspended:
            return false
        }
    }

    /// A stage already running keeps going through the grace window; its own
    /// UIKit assertion expiring is what pauses it, at its last checkpoint.
    func admitsInFlight(_ stage: PreparationStage) -> Bool {
        self == .leavingGrace || admitsNew(stage)
    }

    /// Whether the system is granting sustained runtime for compute, so a
    /// UIKit assertion expiring says nothing about suspension.
    var grantsCompute: Bool {
        switch self {
        case .processingOnPower, .processingOnBattery, .playback: true
        default: false
        }
    }
}

/// Process-wide ownership of system-granted runtime and the window it
/// defines. Grants are counted, not flagged, because a refresh and a
/// processing task can overlap briefly while handing work to one another.
@MainActor
enum BackgroundRuntime {
    enum GrantKind: String, Sendable {
        case processing
        case refresh
        case downloadDelivery
        case playback
    }

    private static var grants: [String: GrantKind] = [:]
    private static var grantOrder: [String] = []
    private static var stages: [String: (PreparationWindow) -> Void] = [:]
    private static var graceDeadline: Date?
    private static var refreshStarted: Date?
    private static var graceMeter: BackgroundWindowMeter?
    /// When the last grace-window stage ended; the app is suspended after.
    private static var graceLastActivity: Date?
    /// The one episode the playback window may prepare.
    private(set) static var playbackTarget: String?
    private(set) static var stageCompletions = 0
    private(set) static var chapterCompletions = 0

    /// How long iOS usually honours assertions after the app leaves the
    /// screen. It only bounds admission of new short stages; each assertion's
    /// own expiration is what actually pauses running work.
    static let graceInterval: TimeInterval = 30

    /// Test seams. Production derives both from the system.
    static var windowOverride: PreparationWindow?
    static var powerOverride: Bool?

    static var hasLiveSystemTask: Bool { !grants.isEmpty }
    static var diagnosticGrantIDs: Set<String> { Set(grants.keys) }

    /// Requires `UIDevice.isBatteryMonitoringEnabled`, set at launch; without
    /// it the state is always `.unknown`.
    static var isOnExternalPower: Bool {
        if let powerOverride { return powerOverride }
        switch UIDevice.current.batteryState {
        case .charging, .full: return true
        default: return false
        }
    }

    static func currentWindow(now: Date = .now, foreground: Bool? = nil) -> PreparationWindow {
        if let windowOverride { return windowOverride }
        if foreground ?? (UIApplication.shared.applicationState != .background) {
            return .foreground
        }
        let kinds = Set(grants.values)
        if kinds.contains(.processing) {
            return isOnExternalPower ? .processingOnPower : .processingOnBattery
        }
        if kinds.contains(.playback) { return .playback }
        if kinds.contains(.refresh) { return .refresh }
        if kinds.contains(.downloadDelivery) { return .downloadDelivery }
        if let graceDeadline, now < graceDeadline { return .leavingGrace }
        return .suspended
    }

    /// A chapter chunk is one model call of several seconds that is lost if
    /// the window ends mid-call; start one only with this much time left.
    static let chapterStartMinimum: TimeInterval = 12
    /// iOS gives an app refresh about 30 seconds.
    static let refreshBudget: TimeInterval = 30

    /// Time left in a short window (leaving grace or app refresh); nil when the
    /// window is not time-boxed this way.
    static func shortWindowRemaining(_ window: PreparationWindow, now: Date = .now) -> TimeInterval? {
        switch window {
        case .leavingGrace: return graceDeadline.map { $0.timeIntervalSince(now) }
        case .refresh: return refreshStarted.map { refreshBudget - now.timeIntervalSince($0) }
        default: return nil
        }
    }

    static func admitsNew(_ stage: PreparationStage, episode: String?,
                          window: PreparationWindow? = nil) -> Bool {
        let window = window ?? currentWindow()
        guard window.admitsNew(stage) else { return false }
        if stage == .chapters, let remaining = shortWindowRemaining(window),
           remaining < chapterStartMinimum { return false }
        return window != .playback || (episode != nil && episode == playbackTarget)
    }

    static func admitsInFlight(_ stage: PreparationStage, episode: String?,
                               window: PreparationWindow? = nil) -> Bool {
        let window = window ?? currentWindow()
        guard window.admitsInFlight(stage) else { return false }
        return window != .playback || (episode != nil && episode == playbackTarget)
    }

    /// Kept for the processing and refresh handlers and their tests: compute
    /// grants are processing tasks, others are refreshes.
    @discardableResult
    static func beginSystemTask(compute: Bool = true) -> String? {
        beginWindow(compute ? .processing : .refresh)
    }

    @discardableResult
    static func beginWindow(_ kind: GrantKind, target: String? = nil) -> String {
        let id = UUID().uuidString
        grants[id] = kind
        grantOrder.append(id)
        if kind == .refresh, refreshStarted == nil { refreshStarted = .now }
        if kind == .playback { playbackTarget = target }
        Diagnostics.emit("runtime.grant.begin", fields: [
            "kind": kind.rawValue, "live_count": "\(grants.count)", "grant": id])
        return id
    }

    static func endSystemTask(_ id: String? = nil) {
        guard let id = id ?? grantOrder.first,
              let kind = grants.removeValue(forKey: id) else { return }
        grantOrder.removeAll { $0 == id }
        if kind == .playback, !grants.values.contains(.playback) { playbackTarget = nil }
        if kind == .refresh, !grants.values.contains(.refresh) { refreshStarted = nil }
        Diagnostics.emit("runtime.grant.end", fields: [
            "kind": kind.rawValue, "live_count": "\(grants.count)", "grant": id])
        pauseUnownedStages()
    }

    static func registerStage(_ stage: PreparationStage, episode: String?,
                              cancel: @escaping () -> Void) -> String {
        let id = UUID().uuidString
        stages[id] = { window in
            if !admitsInFlight(stage, episode: episode, window: window) { cancel() }
        }
        return id
    }

    static func unregisterStage(_ id: String) {
        stages.removeValue(forKey: id)
        if graceMeter != nil { graceLastActivity = .now }
    }

    /// Cancels running stages the current window no longer covers, for
    /// example when a processing grant ends.
    static func pauseUnownedStages(window: PreparationWindow? = nil) {
        let window = window ?? currentWindow()
        for check in Array(stages.values) { check(window) }
    }

    /// UIKit's short assertion and BGTaskScheduler's runtime grant are
    /// independent. Expiry of the former carries no information while the
    /// latter still holds the process alive, so cancelling then would destroy
    /// exactly the checkpointed work the system granted time to finish. In
    /// the leaving grace window, expiry is the end of the window: pause.
    static func handleStageExpiration(
        named name: String, foreground: Bool? = nil, cancel: () -> Void
    ) {
        let window = currentWindow(foreground: foreground)
        if window == .foreground || window.grantsCompute {
            Diagnostics.emit("runtime.assertion.expired", outcome: "observed", fields: [
                "stage": name, "decision": "continue", "window": window.rawValue,
                "live_count": "\(grants.count)"])
        } else {
            Diagnostics.emit("runtime.assertion.expired", outcome: "paused", fields: [
                "stage": name, "decision": "cancel", "window": window.rawValue,
                "live_count": "\(grants.count)"])
            cancel()
            graceMeter?.finish(outcome: "expired")
            graceMeter = nil
        }
    }

    /// The app left the screen. Running stages keep their assertions and
    /// continue (the leaving grace window) instead of being paused here.
    static func enterBackground(now: Date = .now) {
        graceDeadline = now.addingTimeInterval(graceInterval)
        if !stages.isEmpty, graceMeter == nil {
            graceMeter = BackgroundWindowMeter(kind: .leavingGrace)
            graceLastActivity = nil
        }
    }

    static func enterForeground() {
        graceDeadline = nil
        // Stages that all finished were followed by suspension; the window
        // ended with the last of them, not when the app returned.
        let drained = stages.isEmpty
        graceMeter?.finish(outcome: drained ? "drained" : "returned",
                           endedAt: drained ? graceLastActivity : nil)
        graceMeter = nil
        graceLastActivity = nil
    }

    /// Called after each completed stage or chapter run, so the playback
    /// window can move on to the next episode.
    static var workCompleted: (() -> Void)?

    static func recordStageCompletion() { stageCompletions += 1; workCompleted?() }
    static func recordChapterCompletion() { chapterCompletions += 1; workCompleted?() }

    /// The playback window moves on to the next episode that needs work.
    static func retargetPlayback(_ target: String) {
        guard grants.values.contains(.playback) else { return }
        playbackTarget = target
        Diagnostics.emit("runtime.playback.target", fields: ["episode": target])
    }

    static func resetForTesting() {
        grants.removeAll()
        grantOrder.removeAll()
        stages.removeAll()
        graceDeadline = nil
        refreshStarted = nil
        graceMeter = nil
        graceLastActivity = nil
        playbackTarget = nil
        windowOverride = nil
        powerOverride = nil
    }
}

/// A UIKit grace assertion for one checkpointed pipeline stage, admitted only
/// when the current window allows the stage (G5). This is measured in seconds,
/// not minutes; processing tasks remain the mechanism for sustained work.
@MainActor
func withBackgroundStage<T: Sendable>(
    _ name: String,
    episodeID: String? = nil,
    operation: @escaping @MainActor () async throws -> T
) async throws -> T {
    let episodeID = episodeID ?? Diagnostics.episode
    let kind = PreparationStage(rawValue: name) ?? .detect
    guard BackgroundRuntime.admitsNew(kind, episode: episodeID) else {
        Diagnostics.emit("stage.admission", outcome: "paused", fields: [
            "stage": name, "window": BackgroundRuntime.currentWindow().rawValue])
        throw CancellationError()
    }
    let stage = Task { @MainActor in
        DiagnosticContext.snapshot(reason: "stage_\(name)")
        return try await Diagnostics.$episode.withValue(episodeID) {
            try await Diagnostics.withOperation("stage.\(name)", body: operation)
        }
    }
    let assertion = BackgroundStageAssertion()
    let stageID = BackgroundRuntime.registerStage(kind, episode: episodeID) { stage.cancel() }
    defer { BackgroundRuntime.unregisterStage(stageID) }
    let identifier = UIApplication.shared.beginBackgroundTask(
        withName: "ListenArc.\(name)") {
            // The assertion has to be released here, before this handler
            // returns — UIKit kills the app if it is still held. G1 — runtime
            // loss never destroys work — means cancellation is requested only
            // when no processing grant still owns the process.
            assertion.end()
            BackgroundRuntime.handleStageExpiration(named: name) {
                stage.cancel()
            }
        }
    assertion.arm(identifier)
    defer { assertion.end() }
    let value = try await withTaskCancellationHandler {
        try await stage.value
    } onCancel: {
        stage.cancel()
    }
    BackgroundRuntime.recordStageCompletion()
    return value
}
