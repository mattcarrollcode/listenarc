import Foundation
import AVFoundation
import MediaPlayer
import UIKit
import Observation
import SwiftData

extension Notification.Name {
    static let listenArcEpisodeSegmentsDidChange = Notification.Name(
        "ListenArc.EpisodeSegmentsDidChange")
    static let listenArcEpisodeChaptersDidChange = Notification.Name(
        "ListenArc.EpisodeChaptersDidChange")
}

/// Playback plus the skip logic.
///
/// Skipping is deliberately conservative: we only jump a segment when the
/// playhead enters it, we never skip a segment shorter than `minSkip`, and
/// every skip is undoable. Skipping real content is far worse than playing an
/// ad (plans/PLAN.md §3).
@MainActor
@Observable
final class PlayerService: NSObject {
    struct SkipEvent: Identifiable, Equatable {
        let id = UUID()
        let from: Double
        let to: Double
        var duration: Double { to - from }
    }

    private struct PlaybackSegment {
        let start: Double
        let end: Double

        var duration: Double { end - start }
    }

    private(set) var current: Episode?
    private(set) var isPlaying = false
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var lastSkip: SkipEvent?

    var rate: Double = 1.0 {
        didSet {
            UserDefaults.standard.set(rate, forKey: "defaultRate")
            if isPlaying { player?.rate = Float(rate) }
        }
    }
    var skipAdsEnabled: Bool = true {
        didSet { UserDefaults.standard.set(skipAdsEnabled, forKey: "skipAds") }
    }

    private var player: AVPlayer?
    private var observer: Any?
    private var endObserverItem: AVPlayerItem?
    private var endObserverGeneration = 0
    private var artworkTask: Task<Void, Never>?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var playbackSegments: [PlaybackSegment] = []
    private var skipSuppressedUntil: Double = -1
    private var skipToastTask: Task<Void, Never>?
    private var durationTask: Task<Void, Never>?
    private var modelContext: ModelContext?
    private var playbackGeneration = 0
    private var isAdvancing = false
    private var wasPlayingBeforeInterruption = false

    /// The decoded asset's real duration, once known.
    ///
    /// `Episode.duration` comes from the feed's `itunes:duration`, which
    /// dynamic ad insertion makes wrong by construction: the file we downloaded
    /// has ads stitched into it and is therefore longer than the publisher
    /// declared. Trusting the feed value made the playhead freeze at the
    /// declared end and — far worse — silently discarded every ad detected
    /// past it, which is why post-rolls were never skipped. The asset is the
    /// only authority; the feed value is a placeholder for display until this
    /// resolves.
    private var assetDuration: Double?

    /// Position is written to SwiftData on a timer, not on every tick.
    /// `tick` runs four times a second and each write invalidates the @Query
    /// behind the library grid, which is what made scrolling choppy.
    private var lastPositionWrite: Date = .distantPast
    private static let positionWriteInterval: TimeInterval = 5

    /// Holds the periodic-time-observer registration so it can be undone from
    /// `deinit`, which is nonisolated and therefore cannot touch main-actor
    /// state. AVPlayer raises if it is deallocated while an observer is still
    /// registered, so this cannot rely on `load` being called again to clean up.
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

            if let oldToken, let oldPlayer { oldPlayer.removeTimeObserver(oldToken) }
        }

        func cancel() {
            lock.lock()
            let player = self.player
            let token = self.token
            self.token = nil
            self.player = nil
            lock.unlock()

            if let token, let player { player.removeTimeObserver(token) }
        }
    }

    private let observerBox = ObserverBox()

    deinit {
        observerBox.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    override init() {
        super.init()
        let defaults = UserDefaults.standard
        rate = Self.validRate(defaults.object(forKey: "defaultRate") as? Double ?? 1.0)
        skipAdsEnabled = defaults.object(forKey: "skipAds") as? Bool ?? true
        configureSession()
        configureRemoteCommands()
    }

    /// Sets the category only. Activating the session here would seize audio
    /// from whatever else is playing the moment the app is opened, even though
    /// we have nothing to play yet — activation belongs in `play()`.
    private func configureSession() {
        try? AVAudioSession.sharedInstance()
            .setCategory(.playback, mode: .spokenAudio)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSegmentsChanged),
            name: .listenArcEpisodeSegmentsDidChange, object: nil)
    }

    @objc private nonisolated func handleInterruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let shouldResume = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt)
            .map(AVAudioSession.InterruptionOptions.init(rawValue:))?
            .contains(.shouldResume) == true
        Task { @MainActor in
            switch type {
            case .began:
                // A call or another app took over. Reflect that rather than
                // showing a playing state that isn't true.
                self.wasPlayingBeforeInterruption = self.isPlaying
                self.pause()
            case .ended:
                if self.wasPlayingBeforeInterruption,
                   shouldResume {
                    self.play()
                }
                self.wasPlayingBeforeInterruption = false
            @unknown default:
                break
            }
        }
    }

    @objc private nonisolated func handleSegmentsChanged(_ note: Notification) {
        guard let guid = note.object as? String else { return }
        Task { @MainActor [weak self] in
            guard let self, self.current?.guid == guid else { return }
            self.refreshSegments()
        }
    }

    @objc private nonisolated func handleItemDidEnd(_ note: Notification) {
        let itemID = (note.object as? AVPlayerItem).map { ObjectIdentifier($0) }
        Task { @MainActor [weak self] in
            self?.finishAndAdvance(forItemID: itemID)
        }
    }

    /// Attach the context used for durable playback checkpoints and measured
    /// asset durations. The player is created before SwiftUI supplies the
    /// model environment, so this is intentionally a separate one-time hook.
    func attach(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    @discardableResult
    func load(_ episode: Episode, autoplay: Bool = true) -> Bool {
        let source: URL?
        if let local = episode.localURL { source = local }
        else { source = URL(string: episode.enclosureURL) }
        guard let url = source, Self.isPlayableURL(url) else { return false }

        persistPosition(force: true)
        player?.pause()
        observerBox.cancel()
        observer = nil
        artworkTask?.cancel()
        durationTask?.cancel()
        skipToastTask?.cancel()
        nowPlayingArtwork = nil
        lastSkip = nil
        assetDuration = nil
        lastPositionWrite = .distantPast
        NotificationCenter.default.removeObserver(
            self, name: AVPlayerItem.didPlayToEndTimeNotification,
            object: endObserverItem)
        endObserverItem = nil
        playbackGeneration &+= 1
        isPlaying = false
        wasPlayingBeforeInterruption = false
        playbackSegments = []
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        deactivateSession()

        playbackSegments = Self.validPlaybackSegments(episode.activeAdSegments)
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .pause
        self.player = player
        self.current = episode
        self.duration = Self.validDuration(episode.duration)
        // The feed duration is only a display placeholder. Do not use it to
        // clamp a resume position or an ad segment before the asset resolves.
        let initialPosition = episode.isPlayed &&
            episode.playPosition >= 0.95 * max(episode.duration, 1)
            ? 0
            : episode.playPosition
        self.time = Self.validTime(initialPosition, duration: nil)
        self.skipSuppressedUntil = -1

        NotificationCenter.default.addObserver(
            self, selector: #selector(handleItemDidEnd),
            name: AVPlayerItem.didPlayToEndTimeNotification, object: item)
        endObserverItem = item
        endObserverGeneration = playbackGeneration

        if self.time > 1 {
            player.seek(to: CMTime(seconds: self.time, preferredTimescale: 600))
        }

        // Ask the asset what it actually is. Until this lands, `duration` is
        // only the feed's claim and must not be used to clamp anything.
        let guid = episode.guid
        let generation = playbackGeneration
        durationTask = Task { [weak self] in
            guard let seconds = try? await asset.load(.duration).seconds,
                  seconds.isFinite, seconds > 0 else { return }
            await MainActor.run { [weak self] in
                guard let self, self.playbackGeneration == generation,
                      self.current?.guid == guid else { return }
                self.adoptAssetDuration(seconds)
            }
        }
        let token = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] t in
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                self.tick(t.seconds)
            }
        }
        observer = token
        observerBox.store(player: player, token: token)
        if autoplay { play() }
        updateNowPlaying()
        updateNextTrackCommand()
        loadNowPlayingArtwork(for: episode)
        return true
    }

    /// The measured duration wins over the feed's, and is written back so the
    /// rest of the app stops repeating the publisher's wrong number.
    private func adoptAssetDuration(_ seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        assetDuration = seconds
        duration = seconds
        if let episode = current {
            if abs(episode.duration - seconds) > 1 { episode.duration = seconds }
            let safeTime = Self.validTime(time, duration: seconds)
            if safeTime != time {
                time = safeTime
                player?.seek(to: CMTime(seconds: safeTime, preferredTimescale: 600))
            }
        }
        persistPosition(force: true)
        // Segments were never clamped, but a stale list may predate detection.
        refreshSegments()
        updateNowPlaying()
    }

    /// Re-read the episode's ad segments.
    ///
    /// `load` snapshots them because `tick` runs four times a second and must
    /// not walk SwiftData relationships that often. The snapshot has to be
    /// refreshed whenever the segments change — after the user annotates one,
    /// after they reject one, and after detection finishes — otherwise the
    /// player keeps skipping by a stale list and user annotations do nothing.
    func refreshSegments() {
        guard let episode = current else { return }
        playbackSegments = Self.validPlaybackSegments(episode.activeAdSegments)
    }

    /// Tear everything down and give the audio session back.
    func stop() {
        persistPosition(force: true)
        player?.pause()
        isPlaying = false
        wasPlayingBeforeInterruption = false
        playbackGeneration &+= 1
        NotificationCenter.default.removeObserver(
            self, name: AVPlayerItem.didPlayToEndTimeNotification,
            object: endObserverItem)
        endObserverItem = nil
        endObserverGeneration = 0
        observerBox.cancel()
        observer = nil
        artworkTask?.cancel()
        durationTask?.cancel()
        skipToastTask?.cancel()
        player = nil
        current = nil
        lastSkip = nil
        playbackSegments = []
        assetDuration = nil
        time = 0
        duration = 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        updateNextTrackCommand()
        deactivateSession()
    }

    @discardableResult
    private func activateSession() -> Bool {
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            return true
        } catch {
            NSLog("ListenArc: could not activate the audio session: %@", error.localizedDescription)
            return false
        }
    }

    private func deactivateSession() {
        // `notifyOthersOnDeactivation` is what lets the music we interrupted
        // resume instead of staying ducked.
        try? AVAudioSession.sharedInstance()
            .setActive(false, options: .notifyOthersOnDeactivation)
    }

    func play() {
        guard let player else { return }
        guard activateSession() else { return }
        refreshSegments()
        let safeRate = Self.validRate(rate)
        if safeRate != rate { rate = safeRate }
        // Set the default before starting. Setting the live rate while an
        // item is still loading is an unnecessary startup race.
        player.defaultRate = Float(safeRate)
        player.play()
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        persistPosition(force: true)
        deactivateSession()
        updateNowPlaying()
    }

    func toggle() { isPlaying ? pause() : play() }

    func seek(to seconds: Double) {
        guard let player else { return }
        guard seconds.isFinite else { return }
        let upperBound = assetDuration ?? .infinity
        let clamped = max(0, min(seconds, upperBound))
        // A deliberate seek into an ad shouldn't immediately bounce back out.
        skipSuppressedUntil = clamped + 1
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        time = clamped
        persistPosition(force: true)
    }

    func skip(_ delta: Double) { seek(to: time + delta) }

    func undoLastSkip() {
        guard let event = lastSkip else { return }
        skipSuppressedUntil = event.to
        seek(to: event.from)
        lastSkip = nil
    }

    func dismissSkipToast() { lastSkip = nil }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite else { return }
        if assetDuration == nil,
           let d = player?.currentItem?.duration.seconds,
           d.isFinite, d > 0 {
            adoptAssetDuration(d)
        }
        let safeTime = Self.validTime(seconds, duration: assetDuration)
        time = safeTime
        persistPosition()
        if isPlaying, let assetDuration,
           safeTime >= assetDuration - 0.25 {
            finishAndAdvance()
            return
        }
        guard skipAdsEnabled, current != nil else { return }
        guard safeTime > skipSuppressedUntil else { return }

        for segment in playbackSegments {
            let minSkip = 5.0
            guard segment.duration >= minSkip else { continue }
            if safeTime >= segment.start && safeTime < segment.end - 0.3 {
                let event = SkipEvent(from: safeTime, to: segment.end)
                skipSuppressedUntil = segment.end
                player?.seek(to: CMTime(seconds: segment.end, preferredTimescale: 600))
                time = segment.end
                persistPosition(force: true)
                if segment.end >= (assetDuration ?? .infinity) - 0.5 {
                    finishAndAdvance()
                } else {
                    showSkipToast(event)
                }
                break
            }
        }
    }

    private func finishAndAdvance(forItemID expectedItemID: ObjectIdentifier? = nil) {
        guard !isAdvancing else { return }
        if let expectedItemID {
            guard let endObserverItem,
                  ObjectIdentifier(endObserverItem) == expectedItemID,
                  endObserverItem === player?.currentItem,
                  endObserverGeneration == playbackGeneration else { return }
        }
        guard let finished = current else { return }

        isAdvancing = true
        defer { isAdvancing = false }

        finished.isPlayed = true
        if finished.playedAt == nil { finished.playedAt = .now }
        finished.playPosition = assetDuration ?? finished.duration
        finished.addedToQueueAt = nil
        if let modelContext {
            Persistence.save(modelContext, operation: "Finish episode playback")
        }

        guard modelContext != nil else {
            stop()
            return
        }

        for next in nextQueuedEpisodes(excluding: finished.guid) {
            if load(next, autoplay: true) { return }
        }
        stop()
    }

    /// Move to the next queued episode without consuming this one.
    ///
    /// "Next track" is a navigation gesture, not a statement that the listener
    /// finished. Routing it through `finishAndAdvance` would mark a partly
    /// heard episode fully played, overwrite its position with the duration,
    /// and drop it from the queue — destroying exactly the place the listener
    /// meant to come back to.
    func skipToNextInQueue() {
        guard !isAdvancing, let current else { return }
        isAdvancing = true
        defer { isAdvancing = false }

        persistPosition(force: true)
        for next in nextQueuedEpisodes(excluding: current.guid) {
            if load(next, autoplay: true) { return }
        }
    }

    private func nextQueuedEpisodes(excluding guid: String?) -> [Episode] {
        guard let modelContext else { return [] }
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.addedToQueueAt != nil },
            sortBy: [SortDescriptor(\Episode.addedToQueueAt)])
        let episodes = (try? modelContext.fetch(descriptor)) ?? []
        return episodes.filter { episode in
            episode.guid != guid && !episode.isCompleted
        }
    }

    private func updateNextTrackCommand() {
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled =
            current != nil && !nextQueuedEpisodes(excluding: current?.guid).isEmpty
    }

    private func showSkipToast(_ event: SkipEvent) {
        lastSkip = event
        skipToastTask?.cancel()
        skipToastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.lastSkip = nil }
        }
    }

    private func persistPosition(force: Bool = false) {
        guard let episode = current else { return }
        let now = Date()
        guard force || now.timeIntervalSince(lastPositionWrite) >= Self.positionWriteInterval else {
            return
        }
        episode.playPosition = time
        let bestKnownDuration = assetDuration ?? episode.duration
        if !episode.isPlayed,
           bestKnownDuration > 0,
           time >= 0.9 * bestKnownDuration {
            episode.isPlayed = true
            episode.playedAt = .now
        }
        lastPositionWrite = now
        if let modelContext {
            Persistence.save(modelContext, operation: "Checkpoint playback position")
        }
    }

    /// Called by the scene when the app is backgrounded. Keeping this public
    /// makes the checkpoint explicit instead of depending on SwiftData's
    /// eventual autosave timing.
    func persistPositionNow() { persistPosition(force: true) }

    // MARK: - Now Playing / remote controls

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }; return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }; return .success
        }
        center.skipForwardCommand.preferredIntervals = [30]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(30) }; return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(-15) }; return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skipToNextInQueue() }; return .success
        }
        center.nextTrackCommand.isEnabled = false
    }

    private func updateNowPlaying() {
        guard let episode = current else { return }
        let elapsed = Self.validTime(time, duration: assetDuration)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.title,
            MPMediaItemPropertyArtist: episode.podcast?.title ?? "",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Self.validRate(rate) : 0
        ]
        if let assetDuration, assetDuration.isFinite, assetDuration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = assetDuration
        }
        if let nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = nowPlayingArtwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func loadNowPlayingArtwork(for episode: Episode) {
        guard let artworkString = episode.podcast?.artworkURL,
              let url = URL(string: artworkString) else { return }

        if let cached = ArtworkCache.image(for: artworkString, pixelSize: 600),
           let artwork = Self.makeNowPlayingArtwork(for: cached) {
            nowPlayingArtwork = artwork
            updateNowPlaying()
            return
        }

        let guid = episode.guid
        artworkTask = Task { @MainActor [weak self] in
            guard let image = await ArtworkLoader.image(from: url, pixelSize: 600),
                  !Task.isCancelled,
                  let artwork = Self.makeNowPlayingArtwork(for: image),
                  self?.current?.guid == guid else { return }
            ArtworkCache.insert(image, for: artworkString, pixelSize: 600)
            self?.nowPlayingArtwork = artwork
            self?.updateNowPlaying()
        }
    }

    private static func validRate(_ value: Double) -> Double {
        guard value.isFinite, value > 0, value <= 4 else { return 1.0 }
        return value
    }

    private static func validDuration(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        return value
    }

    private static func validTime(_ value: Double, duration: Double?) -> Double {
        guard value.isFinite, value >= 0 else { return 0 }
        guard let duration, duration.isFinite, duration > 0 else { return value }
        return min(value, duration)
    }

    private static func validPlaybackSegments(_ segments: [AdSegment]) -> [PlaybackSegment] {
        let sorted: [PlaybackSegment] = segments.compactMap { segment in
            guard segment.start.isFinite, segment.end.isFinite,
                  segment.start >= 0, segment.end > segment.start else { return nil }
            guard segment.override != .notAnAd else { return nil }
            return PlaybackSegment(start: segment.start, end: segment.end)
        }
        .sorted { $0.start < $1.start }

        // A manual annotation is transcript-line aligned, so its first line
        // can start just after the detector's end. Coalesce that small seam
        // before tick applies the minimum-skip rule; otherwise a short manual
        // tail would play and the player would need a later tick to discover
        // the next segment.
        var merged: [PlaybackSegment] = []
        for segment in sorted {
            guard var previous = merged.last else {
                merged.append(segment)
                continue
            }

            if segment.start - previous.end <= 1.0 {
                previous = PlaybackSegment(
                    start: min(previous.start, segment.start),
                    end: max(previous.end, segment.end))
                merged[merged.count - 1] = previous
            } else {
                merged.append(segment)
            }
        }
        return merged
    }

    /// `nonisolated` is load-bearing. `PlayerService` is `@MainActor`, so a
    /// closure created inside it inherits main-actor isolation — but
    /// MediaPlayer invokes this handler on its own background queue
    /// (`-[MPMediaItemArtwork jpegDataWithSize:]`). Swift 6 then asserts the
    /// executor and traps with SIGTRAP, roughly a third of a second after
    /// playback starts. Marking the factory `nonisolated` keeps the escaping
    /// closure free of isolation so it can legally run anywhere.
    nonisolated private static func makeNowPlayingArtwork(
        for image: UIImage
    ) -> MPMediaItemArtwork? {
        let size = image.size
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }

        // Bound the source once, on whatever thread built it.
        let bounded = image.preparingThumbnail(of: CGSize(width: 600, height: 600)) ?? image
        guard let source = bounded.cgImage else { return nil }
        let boundsSize = CGSize(width: source.width, height: source.height)

        // MediaPlayer invokes this handler on a background thread and requires
        // an image whose size matches the size it asked for. Both halves of
        // that matter: returning a fixed image raises NSInvalidArgumentException
        // on a mismatch, and redrawing with UIKit (UIGraphicsImageRenderer)
        // off the main thread trips the main-thread checker. Core Graphics is
        // thread-safe, so scale with CGContext and hand back a CGImage-backed
        // UIImage at scale 1, whose `size` is exactly what was requested.
        return MPMediaItemArtwork(boundsSize: boundsSize) { requested in
            let fallback = UIImage(cgImage: source, scale: 1, orientation: .up)
            guard requested.width.isFinite, requested.height.isFinite else { return fallback }
            let width = Int(requested.width.rounded())
            let height = Int(requested.height.rounded())
            guard width > 0, height > 0 else { return fallback }
            if width == source.width && height == source.height { return fallback }

            let space = source.colorSpace ?? CGColorSpaceCreateDeviceRGB()
            guard let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return fallback }

            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { return fallback }
            return UIImage(cgImage: scaled, scale: 1, orientation: .up)
        }
    }

    private static func isPlayableURL(_ url: URL) -> Bool {
        if url.isFileURL {
            return FileManager.default.fileExists(atPath: url.path)
        }
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}

// MARK: - Annotation export (plans/MVP.md §5)

enum AnnotationExport {
    /// Exports at *episode* granularity, not annotation granularity: every
    /// detector prediction for an annotated episode ships alongside the user's
    /// corrections, so the file is an evaluation set rather than a bug list.
    static func build(episodes: [Episode]) -> String {
        var lines: [String] = []
        for episode in episodes where !episode.annotations.isEmpty {
            let segments = transcriptSegments(episode)
            var payload: [String: Any] = [
                "schema": 1,
                "episode": [
                    "show": episode.podcast?.title ?? "",
                    "feedURL": episode.podcast?.feedURL ?? "",
                    "guid": episode.guid,
                    "title": episode.title,
                    "duration": episode.duration
                ],
                "detector": [
                    "version": AdDetector.version,
                    "app": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
                ]
            ]
            payload["predictions"] = episode.adSegments
                .filter { $0.source == .detector || $0.source == .model }
                .map { segment in
                    [
                        "start": segment.start,
                        "end": segment.end,
                        "evidence": segment.evidence,
                        "source": segment.source == .model ? "model" : "detector",
                        "user": segment.override == .notAnAd ? "rejected" : "confirmed"
                    ] as [String: Any]
                }
            payload["annotations"] = episode.annotations.map { note in
                [
                    "start": note.start, "end": note.end, "type": note.kind,
                    "category": note.category, "source": note.sourceKind,
                    "needsReview": note.needsReview
                ] as [String: Any]
            }
            // Transcript windows around every prediction and annotation.
            // Timestamps alone can't improve a lexical parser; we need words.
            var windows: [ClosedRange<Double>] = []
            for segment in episode.adSegments { windows.append((segment.start - 60)...(segment.end + 60)) }
            for note in episode.annotations { windows.append((note.start - 60)...(note.end + 60)) }
            let excerpt = segments.filter { seg in
                windows.contains { $0.contains(seg.start) || $0.contains(seg.end) }
            }
            payload["transcript"] = excerpt.map {
                ["start": $0.start, "end": $0.end, "text": $0.text] as [String: Any]
            }
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    static func write(_ contents: String) -> URL? {
        let url = URL.documentsDirectory.appending(path: "listenarc-annotations.jsonl")
        try? contents.write(to: url, atomically: true, encoding: .utf8)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
