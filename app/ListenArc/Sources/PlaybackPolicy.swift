import Foundation

enum PlaybackTransportObservation: Equatable, Sendable {
    case paused
    case waiting
    case playing
}

/// Platform-independent playback intent/state reducer. AVPlayer observations
/// are inputs; UI state is derived here so buffering cannot masquerade as a
/// pause and a second toggle cancels the outstanding play request.
struct PlaybackTransportState: Equatable, Sendable {
    private(set) var playbackRequested = false
    private(set) var isPlaying = false
    private(set) var isBuffering = false
    private(set) var error: String?

    mutating func requestPlay() {
        playbackRequested = true
        isPlaying = false
        isBuffering = true
        error = nil
    }

    mutating func requestPause() {
        playbackRequested = false
        isPlaying = false
        isBuffering = false
    }

    mutating func observe(_ observation: PlaybackTransportObservation) {
        switch observation {
        case .playing:
            isPlaying = playbackRequested
            isBuffering = false
        case .waiting:
            isPlaying = false
            isBuffering = playbackRequested
        case .paused:
            isPlaying = false
            // AVPlayer reports an initial paused state while a requested item
            // is preparing. Intent distinguishes that from a user pause.
            isBuffering = playbackRequested
        }
    }

    mutating func fail(_ message: String) {
        playbackRequested = false
        isPlaying = false
        isBuffering = false
        error = message
    }

    mutating func reset() { self = Self() }
}

/// Rejects observations produced by an AVPlayer instance that has already
/// been replaced. A generation is advanced before every load and stop, so an
/// item's delayed KVO, duration, timer, and completion callbacks all share the
/// same inexpensive stale-work check.
struct PlaybackEventGate: Equatable, Sendable {
    private(set) var generation = 0

    mutating func advance() -> Int {
        generation &+= 1
        return generation
    }

    func accepts(_ candidate: Int) -> Bool { candidate == generation }
}

/// Keeps interruption resume intent separate from the AVPlayer state. In
/// particular, a player waiting for data still has playback intent and should
/// resume after a permitted interruption.
struct PlaybackInterruptionPolicy: Equatable, Sendable {
    private var shouldResume = false

    mutating func began(playbackRequested: Bool) {
        shouldResume = playbackRequested
    }

    mutating func ended(systemAllowsResume: Bool) -> Bool {
        defer { shouldResume = false }
        return shouldResume && systemAllowsResume
    }

    mutating func reset() { shouldResume = false }
}

extension SkipTypes {
    /// Where the app's own choice is kept. A string so it syncs with the
    /// other portable preferences.
    static let appKey = "skipTypes"

    /// What every show skips unless it or an episode chooses otherwise.
    static var app: SkipTypes { app(UserDefaults.standard) }

    static func app(_ defaults: UserDefaults) -> SkipTypes {
        if let raw = defaults.string(forKey: appKey).flatMap(Int.init) { return SkipTypes(rawValue: raw) }
        // Before skip types the app had one "Skip ads" switch.
        return defaults.object(forKey: "skipAds") as? Bool == false ? [] : .adsOnly
    }

    static func setApp(_ types: SkipTypes, _ defaults: UserDefaults = .standard) {
        defaults.set(String(types.rawValue), forKey: appKey)
        // Older versions on the listener's other devices read this one.
        defaults.set(types.contains(.ad), forKey: "skipAds")
    }
}

enum PlaybackPositionPolicy {
    static let writeInterval: TimeInterval = 5

    static func shouldWrite(
        lastWrite: Date, now: Date, force: Bool,
        interval: TimeInterval = writeInterval
    ) -> Bool {
        force || now.timeIntervalSince(lastWrite) >= interval
    }

    /// Only a measured duration may clamp the playhead. Feed duration is a
    /// display placeholder because dynamic ad insertion changes asset length.
    static func validTime(_ value: Double, measuredDuration: Double?) -> Double {
        guard value.isFinite, value >= 0 else { return 0 }
        guard let measuredDuration,
              measuredDuration.isFinite, measuredDuration > 0 else { return value }
        return min(value, measuredDuration)
    }

    static func resumePosition(
        savedPosition: Double, feedDuration: Double, isPlayed: Bool
    ) -> Double {
        let restart = restartsFromStart(position: savedPosition, duration: feedDuration, isPlayed: isPlayed)
        return validTime(restart ? 0 : savedPosition, measuredDuration: nil)
    }

    /// Only a played episode at its very end starts over. One marked played
    /// at 90% and paused in its last tenth resumes where it was.
    static func restartsFromStart(position: Double, duration: Double, isPlayed: Bool) -> Bool {
        isPlayed && duration.isFinite && duration > 0 && position >= Episode.restartFraction * duration
    }
}

enum PlaybackQueuePolicy {
    /// `episodes` is the Queue in order. Playback continues below the episode
    /// that was playing and never wraps to the top; one no longer in the Queue
    /// (removed while it played) continues from the top.
    static func eligible(_ episodes: [Episode], after episodeID: String?) -> [Episode] {
        let start = episodes.firstIndex { $0.episodeID == episodeID }.map { $0 + 1 } ?? 0
        return episodes[start...].filter { $0.episodeID != episodeID && !$0.isCompleted }
    }

    static func shouldComplete(position: Double, duration: Double) -> Bool {
        position.isFinite && duration.isFinite && duration > 0
            && position >= Episode.completionFraction * duration
    }
}
