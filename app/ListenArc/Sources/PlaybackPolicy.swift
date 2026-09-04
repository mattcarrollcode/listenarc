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

enum PlaybackSkipPolicy {
    struct Segment: Equatable, Sendable {
        let start: Double
        let end: Double

        var duration: Double { end - start }
    }

    struct Event: Identifiable, Equatable, Sendable {
        let id: UUID
        let from: Double
        let to: Double

        init(id: UUID = UUID(), from: Double, to: Double) {
            self.id = id
            self.from = from
            self.to = to
        }

        var duration: Double { to - from }
    }

    static func validSegments(_ segments: [AdSegment]) -> [Segment] {
        let sorted: [Segment] = segments.compactMap { segment in
            guard segment.start.isFinite, segment.end.isFinite,
                  segment.start >= 0, segment.end > segment.start else { return nil }
            guard segment.override != .notAnAd else { return nil }
            return Segment(start: segment.start, end: segment.end)
        }
        .sorted { $0.start < $1.start }

        var merged: [Segment] = []
        for segment in sorted {
            guard var previous = merged.last else {
                merged.append(segment)
                continue
            }
            // Manual annotations are transcript-line aligned. Merge a tiny
            // seam so a short annotated tail is not stranded below minSkip.
            if segment.start - previous.end <= 1 {
                previous = Segment(
                    start: min(previous.start, segment.start),
                    end: max(previous.end, segment.end))
                merged[merged.count - 1] = previous
            } else {
                merged.append(segment)
            }
        }
        return merged
    }

    static func target(
        at time: Double,
        segments: [Segment],
        suppressedUntil: Double,
        minimumDuration: Double = 5
    ) -> Double? {
        guard time.isFinite, time > suppressedUntil else { return nil }
        return segments.first { segment in
            segment.duration >= minimumDuration &&
                time >= segment.start && time < segment.end - 0.3
        }?.end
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
        let shouldRestart = isPlayed && feedDuration > 0 &&
            savedPosition >= Episode.restartFraction * feedDuration
        return validTime(shouldRestart ? 0 : savedPosition, measuredDuration: nil)
    }
}

enum PlaybackQueuePolicy {
    static func eligible(_ episodes: [Episode], excluding episodeID: String?) -> [Episode] {
        episodes.filter { $0.episodeID != episodeID && !$0.isCompleted }
    }

    static func shouldComplete(position: Double, duration: Double) -> Bool {
        position.isFinite && duration.isFinite && duration > 0
            && position >= Episode.completionFraction * duration
    }
}
