import AVFoundation
import MediaPlayer
import Observation
import WatchKit

/// Plays episodes from the watch's library and skips their ads with the same
/// rule the iPhone uses.
@MainActor
@Observable
final class WatchPlayer {
    static let shared = WatchPlayer()
    static let skipsAdsKey = "skipAds"

    private(set) var current: WatchEpisode?
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var isPlaying = false
    private(set) var lastSkip: PlaybackSkipPolicy.Event?
    /// Why playback couldn't start, such as no headphones connected.
    private(set) var notice: String?
    var skipsAds: Bool {
        didSet { UserDefaults.standard.set(skipsAds, forKey: Self.skipsAdsKey) }
    }

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var segments: [PlaybackSkipPolicy.Segment] = []
    @ObservationIgnored private var suppressedUntil: Double = -1
    @ObservationIgnored private var lastSaved = Date.distantPast
    @ObservationIgnored private var lastReported = Date.distantPast
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored private var commandsInstalled = false
    @ObservationIgnored private var playRequest: UUID?

    init() {
        skipsAds = UserDefaults.standard.object(forKey: Self.skipsAdsKey) as? Bool ?? true
    }

    /// Loads an episode at its saved position. Playing is a separate step
    /// because the audio route may need the person to pick headphones.
    func open(_ episode: WatchEpisode) {
        guard current?.id != episode.id else { return }
        stop()
        let item = AVPlayerItem(url: WatchLibrary.shared.fileURL(for: episode))
        let player = AVPlayer(playerItem: item)
        self.player = player
        current = episode
        duration = episode.duration
        segments = PlaybackSkipPolicy.merged(
            episode.ads.map { PlaybackSkipPolicy.Segment(start: $0.start, end: $0.end) })
        suppressedUntil = -1
        let start = episode.played ? 0 : min(episode.position, max(0, episode.duration - 5))
        time = start
        if start > 0 {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600))
        }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        installCommands()
        publishNowPlaying()
    }

    /// Long-form audio on the watch needs a Bluetooth route; activating the
    /// session offers the picker when none is connected.
    func play() {
        guard player != nil else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
        } catch {
            notice = "Audio isn’t available right now."
            return
        }
        let request = UUID()
        playRequest = request
        session.activate(options: []) { [weak self] activated, _ in
            Task { @MainActor in
                guard let self, self.playRequest == request, let audio = self.player else { return }
                self.playRequest = nil
                guard activated else {
                    self.notice = "Connect headphones to listen."
                    return
                }
                self.notice = nil
                if self.current?.played == true {
                    self.current?.played = false
                    self.seek(to: 0)
                }
                audio.play()
                self.isPlaying = true
                self.publishNowPlaying()
            }
        }
    }

    func pause() {
        playRequest = nil
        player?.pause()
        isPlaying = false
        savePosition(force: true)
        publishNowPlaying()
    }

    func toggle() {
        isPlaying ? pause() : play()
    }

    func skip(by delta: Double) {
        seek(to: time + delta)
    }

    func seek(to seconds: Double, suppressingSkipsUntil boundary: Double = -1) {
        guard let player else { return }
        let upper = duration > 0 ? duration : seconds
        guard seconds.isFinite else { return }
        let target = min(max(0, seconds), upper)
        if target < duration { current?.played = false }
        suppressedUntil = boundary
        time = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        publishNowPlaying()
    }

    /// A correction from iPhone applies to the episode playing now, too.
    func updateAds(_ ads: [WatchEpisode.Ad], for id: String) {
        guard current?.id == id else { return }
        current?.ads = ads
        segments = PlaybackSkipPolicy.merged(
            ads.map { PlaybackSkipPolicy.Segment(start: $0.start, end: $0.end) })
    }

    /// Back to where the ad began, without skipping it again.
    func undoSkip() {
        guard let event = lastSkip else { return }
        lastSkip = nil
        seek(to: event.from, suppressingSkipsUntil: event.to)
    }

    func stop() {
        playRequest = nil
        toastTask?.cancel()
        savePosition(force: true)
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.pause()
        player = nil
        current = nil
        isPlaying = false
        lastSkip = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite else { return }
        time = seconds
        if let measured = player?.currentItem?.duration.seconds, measured.isFinite, measured > 0 {
            duration = measured
        }
        if skipsAds, let target = PlaybackSkipPolicy.target(
            at: seconds, segments: segments, suppressedUntil: suppressedUntil) {
            suppressedUntil = target
            player?.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                         toleranceBefore: .zero, toleranceAfter: .zero)
            time = target
            showSkip(PlaybackSkipPolicy.Event(from: seconds, to: target))
        }
        savePosition(force: false)
    }

    private func showSkip(_ event: PlaybackSkipPolicy.Event) {
        lastSkip = event
        WKInterfaceDevice.current().play(.click)
        publishNowPlaying()
        toastTask?.cancel()
        toastTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            WatchPlayer.shared.lastSkip = nil
        }
    }

    private func finish() {
        guard let current else { return }
        isPlaying = false
        playRequest = nil
        self.current?.played = true
        WatchLibrary.shared.updatePlayback(current.id, position: 0, played: true)
        WatchSession.shared.reportPlayback(id: current.id, position: 0, played: true)
        publishNowPlaying()
    }

    /// Locally every 15 seconds; to the iPhone on pause and every 5 minutes,
    /// since each report is a queued transfer.
    private func savePosition(force: Bool) {
        guard let current, !current.played else { return }
        let now = Date.now
        if force || now.timeIntervalSince(lastSaved) > 15 {
            lastSaved = now
            WatchLibrary.shared.updatePlayback(current.id, position: time, played: false)
        }
        if force || now.timeIntervalSince(lastReported) > 300 {
            lastReported = now
            WatchSession.shared.reportPlayback(id: current.id, position: time, played: false)
        }
    }

    private func publishNowPlaying() {
        guard let current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: current.title,
            MPMediaItemPropertyArtist: current.show,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
    }

    private func installCommands() {
        guard !commandsInstalled else { return }
        commandsInstalled = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { _ in
            Task { @MainActor in WatchPlayer.shared.play() }
            return .success
        }
        center.pauseCommand.addTarget { _ in
            Task { @MainActor in WatchPlayer.shared.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { _ in
            Task { @MainActor in WatchPlayer.shared.toggle() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [30]
        center.skipForwardCommand.addTarget { _ in
            Task { @MainActor in WatchPlayer.shared.skip(by: 30) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { _ in
            Task { @MainActor in WatchPlayer.shared.skip(by: -15) }
            return .success
        }
    }
}
