import Foundation
import Observation

enum AdModelSettings {
    static let skipModelBlocksKey = "skipModelBlocks"
    private static let skipModelBlocksStore = LockedPreference<Bool>(
        boolKey: skipModelBlocksKey)

    /// Must run before anything reads the key — `LockedPreference` snapshots it
    /// once, and `AppModel` mirrors that snapshot for SwiftUI to observe.
    static func registerDefaults(_ defaults: UserDefaults = .standard) {
        defaults.register(defaults: [skipModelBlocksKey: true])
    }

    static var skipModelBlocks: Bool {
        get { skipModelBlocksStore.value }
        set { skipModelBlocksStore.value = newValue }
    }

    static let usesNeuralEngineKey = "adModelUsesNeuralEngine"
    private static let usesNeuralEngineStore = LockedPreference<Bool>(
        boolKey: usesNeuralEngineKey)

    /// Off until a device benchmark shows the Neural Engine is faster and
    /// survives background preparation (docs/plans/archive/CHAPTERS-AND-CODEBASE-FIXES.md
    /// §2.2). A release that fails to load this way falls back to CPU-only.
    static var usesNeuralEngine: Bool {
        get { usesNeuralEngineStore.value }
        set { usesNeuralEngineStore.value = newValue }
    }
}

enum AppDefaults {
    static let autoPrepareQueuedEpisodesKey = "autoPrepareQueuedEpisodes"
    static let prepareOnlyWhileChargingKey = "prepareOnlyWhileCharging"
    static let transcriptChapterIndexExpandedKey = "transcriptChapterIndexExpanded"
    static let addToQueueTopKey = "addToQueueTop"
    /// Experiment: prepare the next queued episode while playing in the
    /// background. Off unless someone turns it on in Developer settings.
    static let prepareWhilePlayingKey = "prepareWhilePlaying"
    static let readinessAtOpenKey = "readinessAtOpen"
    static let selectedTabKey = "selectedTab"
    static let hasSeenWelcomeKey = "hasSeenWelcome"

    /// Register the product defaults before any model or view reads them.
    ///
    /// Queue preparation defaults on because the queue promises preparation.
    /// The charging requirement defaults off: iOS already schedules bulk work
    /// when the device has power to spare, while requiring external power can
    /// leave a queue idle for someone who does not charge overnight.
    static func register(_ defaults: UserDefaults = .standard) {
        AdModelSettings.registerDefaults(defaults)
        defaults.register(defaults: [
            autoPrepareQueuedEpisodesKey: true,
            prepareOnlyWhileChargingKey: false,
            prepareWhilePlayingKey: true,
            // Newly queued episodes go to the top. The queue is usually a
            // "play this next" list rather than a long-lived backlog.
            addToQueueTopKey: true
        ])
    }
}

/// `activeAdSegments` is read while constructing transcript snapshots and on
/// playback paths. Keep the preference lookup out of those per-segment loops.
final class LockedPreference<Value>: @unchecked Sendable {
    private let key: String
    private let lock = NSLock()
    private let save: @Sendable (Value, UserDefaults, String) -> Void
    private var cachedValue: Value

    init(
        key: String,
        load: @Sendable (UserDefaults, String) -> Value,
        save: @escaping @Sendable (Value, UserDefaults, String) -> Void
    ) {
        self.key = key
        self.save = save
        cachedValue = load(.standard, key)
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return cachedValue
        }
        set {
            lock.lock()
            cachedValue = newValue
            lock.unlock()
            save(newValue, .standard, key)
        }
    }
}

extension LockedPreference where Value == Bool {
    convenience init(boolKey key: String) {
        self.init(
            key: key,
            load: { $0.bool(forKey: $1) },
            save: { $1.set($0, forKey: $2) })
    }
}

@MainActor
@Observable
final class AppModel {
    func reloadAfterLibraryImport() {
        autoPrepareQueuedEpisodes = defaults.bool(forKey: AppDefaults.autoPrepareQueuedEpisodesKey)
        prepareOnlyWhileCharging = defaults.bool(forKey: AppDefaults.prepareOnlyWhileChargingKey)
        addsToQueueTop = defaults.bool(forKey: AppDefaults.addToQueueTopKey)
        skipModelBlocks = defaults.object(forKey: AdModelSettings.skipModelBlocksKey) as? Bool ?? true
        playedRetention = PlayedRetention(rawValue: defaults.string(forKey: PlayedRetention.defaultsKey) ?? "") ?? .threeDays
        hasSeenWelcome = defaults.bool(forKey: AppDefaults.hasSeenWelcomeKey)
    }
    @ObservationIgnored private let defaults: UserDefaults

    var showingPlayer = false

    var autoPrepareQueuedEpisodes: Bool {
        didSet {
            Diagnostics.emit("settings.changed", fields: ["setting": "autoPrepareQueuedEpisodes", "old": "\(oldValue)", "new": "\(autoPrepareQueuedEpisodes)"])
            defaults.set(
                autoPrepareQueuedEpisodes,
                forKey: AppDefaults.autoPrepareQueuedEpisodesKey)
        }
    }

    var skipModelBlocks: Bool {
        didSet {
            Diagnostics.emit("settings.changed", fields: ["setting": "skipModelBlocks", "old": "\(oldValue)", "new": "\(skipModelBlocks)"])
            AdModelSettings.skipModelBlocks = skipModelBlocks
        }
    }

    var adModelUsesNeuralEngine: Bool {
        didSet {
            Diagnostics.emit("settings.changed", fields: ["setting": "adModelUsesNeuralEngine", "old": "\(oldValue)", "new": "\(adModelUsesNeuralEngine)"])
            AdModelSettings.usesNeuralEngine = adModelUsesNeuralEngine
        }
    }

    var playedRetention: PlayedRetention {
        didSet {
            Diagnostics.emit("settings.changed", fields: ["setting": "playedRetention", "old": "\(oldValue)", "new": "\(playedRetention)"])
            PlayedRetention.current = playedRetention
        }
    }

    var prepareOnlyWhileCharging: Bool {
        didSet {
            Diagnostics.emit("settings.changed", fields: ["setting": "prepareOnlyWhileCharging", "old": "\(oldValue)", "new": "\(prepareOnlyWhileCharging)"])
            defaults.set(
                prepareOnlyWhileCharging,
                forKey: AppDefaults.prepareOnlyWhileChargingKey)
        }
    }

    var addsToQueueTop: Bool {
        didSet {
            Diagnostics.emit("settings.changed", fields: ["setting": "addsToQueueTop", "old": "\(oldValue)", "new": "\(addsToQueueTop)"])
            defaults.set(addsToQueueTop, forKey: AppDefaults.addToQueueTopKey)
        }
    }

    /// The tab on screen, restored at the next launch. Up Next is home.
    var selectedTab: AppTab {
        didSet { defaults.set(selectedTab.rawValue, forKey: AppDefaults.selectedTabKey) }
    }

    /// First run is shown once, to someone with no shows yet.
    var hasSeenWelcome: Bool {
        didSet { defaults.set(hasSeenWelcome, forKey: AppDefaults.hasSeenWelcomeKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        autoPrepareQueuedEpisodes = defaults.bool(
            forKey: AppDefaults.autoPrepareQueuedEpisodesKey)
        skipModelBlocks = AdModelSettings.skipModelBlocks
        adModelUsesNeuralEngine = AdModelSettings.usesNeuralEngine
        playedRetention = PlayedRetention.current
        prepareOnlyWhileCharging = defaults.bool(
            forKey: AppDefaults.prepareOnlyWhileChargingKey)
        addsToQueueTop = defaults.bool(forKey: AppDefaults.addToQueueTopKey)
        selectedTab = AppTab(rawValue: defaults.string(forKey: AppDefaults.selectedTabKey) ?? "")
            ?? .upNext
        hasSeenWelcome = defaults.bool(forKey: AppDefaults.hasSeenWelcomeKey)
    }
}
