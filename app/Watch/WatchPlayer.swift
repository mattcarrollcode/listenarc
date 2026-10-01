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
    private(set) var isStarting = false
    private(set) var outputName = "No output connected"
    private(set) var outputVolume: Float = 0
    private(set) var isConnectingOutput = false
    private(set) var outputNotice: String?
    private(set) var playbackRate: Double
    @ObservationIgnored private var outputRequest: UUID?
    @ObservationIgnored private var volumeObservation: NSKeyValueObservation?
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
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var playbackObservation: NSKeyValueObservation?
    @ObservationIgnored private var audioObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var playRequest: UUID?
    @ObservationIgnored private var ownsPosition = false

    init() {
        skipsAds = UserDefaults.standard.object(forKey: Self.skipsAdsKey) as? Bool ?? true
        playbackRate = WatchPlaybackSpeed.normalized(UserDefaults.standard.double(forKey: "watchPlaybackRate"))
        let session = AVAudioSession.sharedInstance()
        outputVolume = session.outputVolume
        volumeObservation = session.observe(\.outputVolume, options: [.new]) { @Sendable [weak self] audio, _ in
            let volume = audio.outputVolume
            Task { @MainActor in self?.outputVolume = volume }
        }
    }

    /// Loads an episode at its saved position. Playing is a separate step
    /// because the audio route may need the person to pick headphones.
    func open(_ episode: WatchEpisode) {
        guard current?.id != episode.id else { return }
        stop()
        ownsPosition = false
        UserDefaults.standard.set(episode.id, forKey: "watchLastEpisodeID")
        duration = episode.duration
        time = episode.position
        let url = WatchLibrary.shared.fileURL(for: episode)
        guard FileManager.default.fileExists(atPath: url.path) else {
            current = episode
            notice = "Audio is missing. Send this episode again from the Queue."
            return
        }
        notice = nil
        let item = AVPlayerItem(url: url)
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
        itemObservation = item.observe(\.status, options: [.initial, .new]) { @Sendable [weak self] item, _ in
            let error = item.status == .failed ? item.error?.localizedDescription ?? "The audio file couldn’t be played." : nil
            Task { @MainActor in
                guard let self, self.current?.id == episode.id, let error else { return }
                self.isPlaying = false
                self.isStarting = false
                self.playRequest = nil
                self.notice = error
                self.publishNowPlaying()
            }
        }
        playbackObservation = player.observe(\.timeControlStatus, options: [.new]) { @Sendable [weak self] audio, _ in
            let playing = audio.timeControlStatus == .playing
            let waiting = audio.timeControlStatus == .waitingToPlayAtSpecifiedRate
            Task { @MainActor in
                guard let self, self.current?.id == episode.id else { return }
                self.isPlaying = playing
                self.isStarting = waiting || self.playRequest != nil
                self.publishNowPlaying()
            }
        }
        let center = NotificationCenter.default
        audioObservers = [center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                             object: nil, queue: .main) { [weak self] notification in
            let disconnected = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue
            Task { @MainActor in
                self?.refreshOutput()
                if disconnected { self?.pause() }
            }
        }, center.addObserver(forName: AVAudioSession.interruptionNotification,
                              object: nil, queue: .main) { [weak self] notification in
            let began = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                == AVAudioSession.InterruptionType.began.rawValue
            if began { Task { @MainActor in self?.pause() } }
        }]
        refreshOutput()
        installCommands()
        publishNowPlaying()
    }

    /// watchOS selects an eligible long-form route and prompts when needed.
    func play() {
        guard player != nil, !isPlaying else { return }
        let request = UUID()
        playRequest = request
        isStarting = true
        guard let id = current?.id else { return }
        WatchSession.shared.requestHandoff(id) { [weak self] in
            guard let self, self.playRequest == request else { return }
            self.activatePlayback()
        }
    }

    func applyRemotePlayback(_ update: PlaybackHandoff) {
        guard current?.id == update.episodeID, !isPlaying else { return }
        ownsPosition = false
        current?.position = update.position
        current?.played = update.played
        time = duration > 0 ? min(update.position, duration) : update.position
        player?.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        suppressedUntil = time + 1
        publishNowPlaying()
    }

    private func activatePlayback() {
        isStarting = false
        playRequest = nil
        guard let player, player.currentItem?.status != .failed else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        } catch {
            notice = "Audio isn’t available: \(error.localizedDescription)"
            return
        }
        let request = UUID()
        playRequest = request
        isStarting = true
        notice = nil
        session.activate(options: []) { @Sendable [weak self] activated, error in
            let message = error?.localizedDescription
            Task { @MainActor in
                guard let self, self.playRequest == request, let audio = self.player else { return }
                self.playRequest = nil
                self.isStarting = false
                guard activated else {
                    self.notice = message ?? "Connect headphones to listen."
                    return
                }
                self.notice = nil
                if self.current?.played == true {
                    self.current?.played = false
                    self.seek(to: 0)
                }
                self.ownsPosition = true
                self.savePosition(force: true)
                audio.playImmediately(atRate: Float(self.playbackRate))
                self.isStarting = audio.timeControlStatus != .playing
                self.isPlaying = audio.timeControlStatus == .playing
                self.refreshOutput()
                self.publishNowPlaying()
            }
        }
    }

    func updateArtwork(_ data: Data, for id: String) {
        guard current?.id == id else { return }
        current?.artworkData = data
        publishNowPlaying()
    }

    func restoreLastEpisode() {
        guard current == nil,
              let id = UserDefaults.standard.string(forKey: "watchLastEpisodeID"),
              let episode = WatchLibrary.shared.episode(id) else { return }
        open(episode)
    }

    func changeSpeed(by delta: Double) {
        playbackRate = WatchPlaybackSpeed.normalized(playbackRate + delta)
        UserDefaults.standard.set(playbackRate, forKey: "watchPlaybackRate")
        if isPlaying { player?.rate = Float(playbackRate) }
        publishNowPlaying()
    }

    /// The public watchOS API may present its route picker if no eligible
    /// output is connected. It does not expose an always-presentable picker.
    /// Requesting an output must never start paused audio.
    func connectAudio() {
        guard !isConnectingOutput, !isStarting else { return }
        outputNotice = nil
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        } catch {
            outputNotice = error.localizedDescription
            return
        }
        let request = UUID()
        outputRequest = request
        isConnectingOutput = true
        session.activate(options: []) { @Sendable [weak self] activated, error in
            let message = error?.localizedDescription
            Task { @MainActor in
                guard let self, self.outputRequest == request else { return }
                self.outputRequest = nil
                self.isConnectingOutput = false
                self.outputNotice = activated ? nil : message ?? "No audio output connected."
                self.refreshOutput()
            }
        }
    }

    func cancelOutputRequest() {
        outputRequest = nil
        isConnectingOutput = false
    }

    func refreshOutput() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        outputName = outputs.first?.portName ?? "No output connected"
    }

    func pause() {
        isStarting = false
        playRequest = nil
        player?.pause()
        isPlaying = false
        savePosition(force: true)
        publishNowPlaying()
    }

    func toggle() {
        (isPlaying || isStarting) ? pause() : play()
    }

    func skip(by delta: Double) {
        seek(to: time + delta)
    }

    func seek(to seconds: Double, suppressingSkipsUntil boundary: Double = -1) {
        guard let player else { return }
        let upper = duration > 0 ? duration : seconds
        guard seconds.isFinite else { return }
        ownsPosition = true
        let target = min(max(0, seconds), upper)
        if target < duration { current?.played = false }
        suppressedUntil = boundary
        time = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        savePosition(force: true)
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
        cancelOutputRequest()
        itemObservation = nil
        playbackObservation = nil
        for observer in audioObservers { NotificationCenter.default.removeObserver(observer) }
        audioObservers = []
        isStarting = false
        notice = nil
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
        guard seconds.isFinite, isPlaying else { return }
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

    /// Coalesced progress every 15 seconds and immediately on pause or seek.
    private func savePosition(force: Bool) {
        guard let current, !current.played, ownsPosition else { return }
        let now = Date.now
        if force || now.timeIntervalSince(lastSaved) > 15 {
            lastSaved = now
            WatchLibrary.shared.updatePlayback(current.id, position: time, played: false)
        }
        if force || now.timeIntervalSince(lastReported) > 15 {
            lastReported = now
            WatchSession.shared.reportPlayback(id: current.id, position: time, played: false)
        }
    }

    private func publishNowPlaying() {
        guard let current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: current.title,
            MPMediaItemPropertyArtist: current.show,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackRate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: playbackRate,
        ]
        if let data = current.artworkData, let image = UIImage(data: data) {
            info[MPMediaItemPropertyArtwork] = Self.makeArtwork(image)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    /// MediaPlayer requests artwork on its own queue, not the main actor.
    nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func installCommands() {
        guard !commandsInstalled else { return }
        commandsInstalled = true
        let center = MPRemoteCommandCenter.shared()
        center.changePlaybackRateCommand.supportedPlaybackRates = stride(from: 0.5, through: 3.0, by: 0.25).map { NSNumber(value: $0) }
        center.changePlaybackRateCommand.addTarget { @Sendable event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            let rate = Double(event.playbackRate)
            Task { @MainActor in
                let player = WatchPlayer.shared
                player.changeSpeed(by: rate - player.playbackRate)
            }
            return .success
        }
        center.playCommand.addTarget { @Sendable _ in
            Task { @MainActor in WatchPlayer.shared.play() }
            return .success
        }
        center.pauseCommand.addTarget { @Sendable _ in
            Task { @MainActor in WatchPlayer.shared.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { @Sendable _ in
            Task { @MainActor in WatchPlayer.shared.toggle() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [30]
        center.skipForwardCommand.addTarget { @Sendable _ in
            Task { @MainActor in WatchPlayer.shared.skip(by: 30) }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { @Sendable _ in
            Task { @MainActor in WatchPlayer.shared.skip(by: -15) }
            return .success
        }
    }
}
