import AVFoundation
import Foundation

enum PlaybackTransportEvent: Equatable, Sendable {
    case state(generation: Int, PlaybackTransportObservation)
    case failure(generation: Int, message: String)
    case position(generation: Int, seconds: Double)
    case duration(generation: Int, seconds: Double)
    case ended(generation: Int)
    case interruptionBegan(generation: Int)
    case interruptionEnded(generation: Int, shouldResume: Bool)
    case oldOutputUnavailable(generation: Int)

    var generation: Int {
        switch self {
        case let .state(generation, _),
             let .failure(generation, _),
             let .position(generation, _),
             let .duration(generation, _),
             let .ended(generation),
             let .interruptionBegan(generation),
             let .interruptionEnded(generation, _),
             let .oldOutputUnavailable(generation):
            return generation
        }
    }
}

@MainActor
protocol PlaybackTransporting: AnyObject {
    var eventHandler: ((PlaybackTransportEvent) -> Void)? { get set }

    func load(url: URL, initialTime: Double, generation: Int)
    /// Loads bytes a progressive download serves as they arrive.
    func load(progressive loader: ProgressiveAudioLoader, initialTime: Double, generation: Int)
    func play(rate: Double)
    func setRate(_ rate: Double)
    func pause()
    func seek(to seconds: Double)
    func stop()
}

extension PlaybackTransporting {
    func load(progressive loader: ProgressiveAudioLoader, initialTime: Double, generation: Int) {
        load(url: loader.assetURL, initialTime: initialTime, generation: generation)
    }
}

/// The only type that owns AVPlayer and AVAudioSession. It translates
/// framework callbacks into generation-tagged events; PlayerService owns the
/// product policy applied to those events.
@MainActor
final class AVPlayerTransport: NSObject, PlaybackTransporting {
    var eventHandler: ((PlaybackTransportEvent) -> Void)?

    private var player: AVPlayer?
    private var generation = 0
    /// The resource loader delegate is weak; keep the loader alive with its asset.
    private var progressiveLoader: ProgressiveAudioLoader?
    private var itemStatusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var durationTask: Task<Void, Never>?

    /// AVPlayer raises if it dies with a periodic observer still registered.
    /// The box is thread-safe because `deinit` is nonisolated in Swift 6.
    private final class ObserverBox: @unchecked Sendable {
        private let lock = NSLock()
        private var player: AVPlayer?
        private var token: Any?

        func store(player: AVPlayer, token: Any) {
            lock.lock()
            let oldPlayer = self.player
            let oldToken = self.token
            self.player = player
            self.token = token
            lock.unlock()
            if let oldPlayer, let oldToken { oldPlayer.removeTimeObserver(oldToken) }
        }

        func cancel() {
            lock.lock()
            let player = self.player
            let token = self.token
            self.player = nil
            self.token = nil
            lock.unlock()
            if let player, let token { player.removeTimeObserver(token) }
        }
    }

    private let observerBox = ObserverBox()

    private final class NotificationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var token: NSObjectProtocol?

        func store(_ token: NSObjectProtocol) {
            lock.lock()
            let oldToken = self.token
            self.token = token
            lock.unlock()
            if let oldToken { NotificationCenter.default.removeObserver(oldToken) }
        }

        func cancel() {
            lock.lock()
            let token = self.token
            self.token = nil
            lock.unlock()
            if let token { NotificationCenter.default.removeObserver(token) }
        }
    }

    private let endObserverBox = NotificationBox()

    override init() {
        super.init()
        configureSession()
    }

    deinit {
        observerBox.cancel()
        endObserverBox.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    private func configureSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        } catch {
            Diagnostics.emit("playback.audio_session", outcome: "failed", error: error)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification, object: nil)
    }

    func load(url: URL, initialTime: Double, generation: Int) {
        load(asset: AVURLAsset(url: url), initialTime: initialTime, generation: generation)
    }

    func load(progressive loader: ProgressiveAudioLoader, initialTime: Double, generation: Int) {
        let asset = AVURLAsset(url: loader.assetURL)
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        progressiveLoader = loader
        load(asset: asset, initialTime: initialTime, generation: generation)
    }

    private func load(asset: AVURLAsset, initialTime: Double, generation: Int) {
        tearDownPlayer()
        self.generation = generation
        if asset.url.scheme != ProgressiveAudioLoader.scheme { progressiveLoader = nil }

        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .pause
        self.player = player

        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) {
            [weak self, weak item] _, _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item,
                      generation == self.generation,
                      item === self.player?.currentItem,
                      item.status == .failed else { return }
                self.eventHandler?(.failure(
                    generation: generation,
                    message: item.error?.localizedDescription
                        ?? "This episode could not be played."))
            }
        }

        timeControlObservation = player.observe(
            \.timeControlStatus, options: [.initial, .new]
        ) { [weak self, weak player] _, _ in
            Task { @MainActor [weak self, weak player] in
                guard let self, let player,
                      generation == self.generation,
                      player === self.player else { return }
                let observation: PlaybackTransportObservation = switch player.timeControlStatus {
                case .playing: .playing
                case .waitingToPlayAtSpecifiedRate: .waiting
                case .paused: .paused
                @unknown default: .paused
                }
                self.eventHandler?(.state(generation: generation, observation))
            }
        }

        let endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item, queue: nil
        ) { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item,
                      generation == self.generation,
                      item === self.player?.currentItem else { return }
                self.eventHandler?(.ended(generation: generation))
            }
        }
        endObserverBox.store(endObserver)

        if initialTime > 1 {
            player.seek(to: CMTime(seconds: initialTime, preferredTimescale: 600))
        }

        durationTask = Task { [weak self] in
            guard let seconds = try? await asset.load(.duration).seconds,
                  seconds.isFinite, seconds > 0,
                  !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, generation == self.generation else { return }
                self.eventHandler?(.duration(generation: generation, seconds: seconds))
            }
        }

        let token = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, generation == self.generation else { return }
                let seconds = time.seconds
                guard seconds.isFinite else { return }
                self.eventHandler?(.position(generation: generation, seconds: seconds))

                let measured = player.currentItem?.duration.seconds ?? .nan
                if measured.isFinite, measured > 0 {
                    self.eventHandler?(.duration(generation: generation, seconds: measured))
                }
            }
        }
        observerBox.store(player: player, token: token)
    }

    func play(rate: Double) {
        guard let player else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            eventHandler?(.failure(
                generation: generation,
                message: "Audio could not start: \(error.localizedDescription)"))
            return
        }
        player.defaultRate = Float(rate)
        player.play()
    }

    func pause() { player?.pause() }

    func setRate(_ rate: Double) { player?.rate = Float(rate) }

    func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    func stop() {
        tearDownPlayer()
        generation &+= 1
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func tearDownPlayer() {
        player?.pause()
        observerBox.cancel()
        itemStatusObservation?.invalidate()
        timeControlObservation?.invalidate()
        itemStatusObservation = nil
        timeControlObservation = nil
        durationTask?.cancel()
        durationTask = nil
        endObserverBox.cancel()
        player = nil
    }

    @objc private nonisolated func handleRouteChange(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable
        else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.eventHandler?(.oldOutputUnavailable(generation: self.generation))
        }
    }

    @objc private nonisolated func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let shouldResume = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
            .map(AVAudioSession.InterruptionOptions.init(rawValue:))?
            .contains(.shouldResume) == true
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch type {
            case .began:
                self.eventHandler?(.interruptionBegan(generation: self.generation))
            case .ended:
                self.eventHandler?(.interruptionEnded(
                    generation: self.generation, shouldResume: shouldResume))
            @unknown default:
                break
            }
        }
    }
}
