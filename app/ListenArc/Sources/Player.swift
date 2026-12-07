import AdDetectionCore
import Foundation
import Observation
import SwiftData

extension Notification.Name {
    static let listenArcEpisodeSegmentsDidChange = Notification.Name(
        "ListenArc.EpisodeSegmentsDidChange")
    static let listenArcEpisodeChaptersDidChange = Notification.Name(
        "ListenArc.EpisodeChaptersDidChange")
}

/// Where playback continues from when an episode ends.
enum PlaybackSource: Equatable, Sendable {
    /// The Queue, read live so edits while listening count.
    case queue
    /// A rules playlist, in the order it had when playback started from it.
    case playlist(id: String, name: String)
    /// One episode on its own, for example from a show page.
    case single
}

/// Coordinates playback policy. Framework transport, storage, queue lookup,
/// skip decisions, and MediaPlayer publication live behind focused boundaries
/// so their behavior can be tested without a network or audio device.
@MainActor
@Observable
final class PlayerService: NSObject {
    typealias SkipEvent = PlaybackSkipPolicy.Event
    typealias PlaybackSegment = PlaybackSkipPolicy.Segment

    private(set) var current: Episode?
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var lastSkip: SkipEvent?
    /// Spans of the current episode the listener chose to hear ("Don't skip
    /// this one"). They last until another episode loads.
    private(set) var heardSpans: [ClosedRange<Double>] = []
    private(set) var transportState = PlaybackTransportState()
    private(set) var source: PlaybackSource = .single
    /// The playlist's episodes when playback started from it. A snapshot, so
    /// an episode that is marked played (and so leaves the playlist) still
    /// has a place to continue from.
    private var playlistOrder: [Episode] = []

    var isPlaying: Bool { transportState.isPlaying }
    var playbackRequested: Bool { transportState.playbackRequested }
    var playbackError: String? { transportState.error }
    var isBuffering: Bool { transportState.isBuffering }

    var rate: Double = 1 {
        didSet {
            guard !restoringPreferences, oldValue != rate else { return }
            Diagnostics.emit("settings.playback_rate", fields: ["old": "\(oldValue)", "new": "\(rate)"])
            UserDefaults.standard.set(rate, forKey: "defaultRate")
            if isPlaying { transport.setRate(Self.validRate(rate)) }
        }
    }
    /// The app's skip types, for shows and episodes without their own.
    var skipTypes: SkipTypes = .adsOnly {
        didSet {
            guard !restoringPreferences, oldValue != skipTypes else { return }
            Diagnostics.emit("settings.app_skip", fields: ["types": "\(skipTypes.rawValue)"])
            SkipTypes.setApp(skipTypes)
        }
    }

    /// Pauses at a moment, or when the episode ends instead of advancing.
    enum SleepTimer: Equatable, Sendable {
        case off
        case at(Date)
        case endOfEpisode
    }

    var sleepTimer: SleepTimer = .off {
        didSet { if oldValue != sleepTimer { scheduleSleepTimer() } }
    }

    private let transport: PlaybackTransporting
    private var restoringPreferences = false
    private var commandsAttached = false
    private let publisher: PlaybackPublishing
    private let positionPersistence: PlaybackPositionPersistence
    private let queueStore: PlaybackQueueStore
    private var eventGate = PlaybackEventGate()
    private var interruptionPolicy = PlaybackInterruptionPolicy()
    /// What the current episode skips, one span per chapter row as the list
    /// shows it (`EpisodeOutline.plan`), and the `SkipTypes` it was built for.
    /// Nil types: the loaded file is not the analyzed one, so nothing is.
    private var skipPlan: [PlaybackSegment] = []
    private var skipPlanTypes: Int?
    /// Sorted starts of the current episode's chapter rows (an ad break is
    /// one), for chapter stepping and Now Playing. Refreshed on load and
    /// when the episode's chapters change.
    private var chapterStarts: [Double] = []
    private var loadedAssetIdentity: String?
    private var publishedChapterIndex: Int?
    private var skipSuppressedUntil: Double = -1
    private var skipToastTask: Task<Void, Never>?
    private var sleepTask: Task<Void, Never>?
    private var isAdvancing = false
    var beforePlay: ((String, @escaping @MainActor () -> Void) -> Void)?
    var didCheckpoint: ((Episode) -> Void)? {
        didSet { positionPersistence.didCheckpoint = didCheckpoint }
    }
    private var handoffRequest: UUID?
    private var ownsPosition = false


    /// Feed duration is provisional. This value exists only after AVFoundation
    /// measures the selected asset and is the sole clamping/timestamp authority.
    private var assetDuration: Double?

    override init() {
        transport = AVPlayerTransport()
        publisher = SystemPlaybackPublisher()
        positionPersistence = PlaybackPositionPersistence()
        queueStore = PlaybackQueueStore()
        super.init()
        finishInitialization()
    }

    init(
        transport: PlaybackTransporting,
        publisher: PlaybackPublishing,
        positionPersistence: PlaybackPositionPersistence = PlaybackPositionPersistence(),
        queueStore: PlaybackQueueStore = PlaybackQueueStore()
    ) {
        self.transport = transport
        self.publisher = publisher
        self.positionPersistence = positionPersistence
        self.queueStore = queueStore
        super.init()
        finishInitialization()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    private func finishInitialization() {
        restoringPreferences = true
        let defaults = UserDefaults.standard
        rate = Self.validRate(defaults.object(forKey: "defaultRate") as? Double ?? 1)
        skipTypes = SkipTypes.app(defaults)
        restoringPreferences = false

        transport.eventHandler = { [weak self] event in self?.handle(event) }

        NotificationCenter.default.addObserver(
            self, selector: #selector(handleSegmentsChanged),
            name: .listenArcEpisodeSegmentsDidChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleChaptersChanged),
            name: .listenArcEpisodeChaptersDidChange, object: nil)
    }

    private func attachCommands() {
        guard !commandsAttached else { return }
        commandsAttached = true
        publisher.installRemoteCommands(PlaybackRemoteCommands(
            play: { [weak self] in self?.play() },
            pause: { [weak self] in self?.pause() },
            skipForward: { [weak self] in self?.skip(30) },
            skipBackward: { [weak self] in self?.skip(-15) },
            next: { [weak self] in self?.skipToNextInQueue() }))
    }

    @objc private nonisolated func handleSegmentsChanged(_ note: Notification) {
        guard let episodeID = note.object as? String else { return }
        Task { @MainActor [weak self] in
            guard let self, self.current?.episodeID == episodeID else { return }
            self.refreshSegments()
        }
    }

    @objc private nonisolated func handleChaptersChanged(_ note: Notification) {
        guard let episodeID = note.object as? String else { return }
        Task { @MainActor [weak self] in
            guard let self, self.current?.episodeID == episodeID else { return }
            self.refreshChapters()
            self.publishNowPlaying()
        }
    }

    /// SwiftUI supplies its model environment after constructing the player.
    func attach(modelContext: ModelContext) {
        attachCommands()
        positionPersistence.attach(modelContext: modelContext)
        queueStore.attach(modelContext: modelContext)
        updateNextTrackCommand()
    }

    #if DEBUG
    /// Shows an episode in the player without loading audio, just after its
    /// first ad with the skip toast up, for screenshots (`-debugScreen player`).
    func previewForScreenshot(_ episode: Episode) {
        current = episode
        loadedAssetIdentity = episode.currentAssetIdentity
        ownsPosition = false
        handoffRequest = nil
        duration = Self.validDuration(episode.duration)
        refreshSegments()
        refreshChapters()
        let ads = episode.activeAdSegments.sorted(by: { $0.start < $1.start })
        // The next ad from the saved position, so a part-played episode
        // shows its mid-roll rather than its pre-roll.
        if let ad = ads.first(where: { $0.end > episode.playPosition }) ?? ads.first {
            time = ad.end
            lastSkip = SkipEvent(from: ad.start, to: ad.end)
        } else {
            time = episode.duration * 0.3
        }
    }
    #endif

    /// `source` defaults to the queue for a queued episode and to the episode
    /// alone otherwise. `order` is the playlist's episodes, for `.playlist`.
    @discardableResult
    func load(_ episode: Episode, autoplay: Bool = true,
              from playbackSource: PlaybackSource? = nil, order: [Episode] = []) -> Bool {
        attachCommands()
        Diagnostics.emit("playback.load", outcome: "started", episode: episode.episodeID, fields: ["autoplay": "\(autoplay)", "saved_seconds": "\(episode.playPosition)"])
        let source = episode.verifiedLocalURL ?? URL(string: episode.enclosureURL)
        guard let url = source, Self.isPlayableURL(url) else { return false }

        persistPosition(force: true)
        transport.stop()
        skipToastTask?.cancel()
        publisher.clear()
        let generation = eventGate.advance()
        transportState.reset()
        interruptionPolicy.reset()
        lastSkip = nil
        heardSpans = []
        assetDuration = nil
        positionPersistence.resetInterval()

        current = episode
        self.source = playbackSource ?? (episode.addedToQueueAt != nil ? .queue : .single)
        if case .playlist = self.source {
            if !order.isEmpty { playlistOrder = order }
        } else {
            playlistOrder = []
        }
        // Not downloaded: play its download as it arrives, so the file that
        // gets analysed is exactly what is heard (see ProgressiveDownload).
        let progressive = url.isFileURL || !(transport is AVPlayerTransport) ? nil
            : ProgressiveDownloads.shared.begin(
                episodeID: episode.episodeID, legacyGUID: episode.guid, remoteURL: url)
        loadedAssetIdentity = url.isFileURL ? episode.currentAssetIdentity
            : progressive != nil ? Self.progressiveIdentity(episode.episodeID)
            : "remote:\(episode.enclosureURL)"
        ownsPosition = false
        handoffRequest = nil
        duration = Self.validDuration(episode.duration)
        time = PlaybackPositionPolicy.resumePosition(
            savedPosition: episode.playPosition,
            feedDuration: episode.duration,
            isPlayed: episode.isPlayed)
        skipSuppressedUntil = -1
        refreshSegments()
        refreshChapters()

        if let progressive {
            transport.load(progressive: progressive, initialTime: time, generation: generation)
        } else {
            transport.load(url: url, initialTime: time, generation: generation)
        }
        if autoplay { play() }
        publishNowPlaying()
        updateNextTrackCommand()
        return true
    }

    func stop() {
        handoffRequest = nil
        persistPosition(force: true)
        _ = eventGate.advance()
        transport.stop()
        transportState.reset()
        interruptionPolicy.reset()
        skipToastTask?.cancel()
        current = nil
        loadedAssetIdentity = nil
        lastSkip = nil
        heardSpans = []
        skipPlan = []
        chapterStarts = []
        publishedChapterIndex = nil
        assetDuration = nil
        time = 0
        duration = 0
        publisher.clear()
        publisher.setNextEnabled(false)
    }

    func reloadPreferencesAfterImport() {
        rate = Self.validRate(UserDefaults.standard.object(forKey: "defaultRate") as? Double ?? 1)
        restoringPreferences = true
        skipTypes = SkipTypes.app
        restoringPreferences = false
    }

    func play() {
        guard let episode = current else { return }
        if playbackRequested { return }
        // A finished episode sitting at its end never restarts by itself: a
        // play from headphones, the lock screen or CarPlay moves on instead.
        // Playing it again from a list loads it at the start, so that path
        // is unaffected.
        if episode.isCompleted, let measured = assetDuration, time >= measured - 1,
           !isAdvancing, advance(after: episode) { return }
        let request = UUID()
        handoffRequest = request
        let start: @MainActor () -> Void = { [weak self] in
            guard let self, self.handoffRequest == request, self.current?.episodeID == episode.episodeID else { return }
            self.handoffRequest = nil
            self.ownsPosition = true
            let duration = self.assetDuration ?? episode.duration
            if PlaybackPositionPolicy.restartsFromStart(
                position: self.time, duration: duration, isPlayed: episode.isPlayed) {
                self.time = 0
                self.transport.seek(to: 0)
            }
            // Playing before the completion point (after Mark Played, say)
            // reopens the episode; resuming in its last tenth keeps it played.
            let reopening = episode.isPlayed
                && !PlaybackQueuePolicy.shouldComplete(position: self.time, duration: duration)
            self.refreshSegments()
            let safeRate = Self.validRate(self.rate)
            if safeRate != self.rate { self.rate = safeRate }
            self.transportState.requestPlay()
            self.persistPosition(force: true, reopening: reopening)
            self.transport.play(rate: safeRate)
            self.publishNowPlaying()
        }
        if let beforePlay { beforePlay(episode.episodeID, start) } else { start() }
    }

    /// Updating paused transport must not emit a new local revision or start audio.
    func applyRemotePlayback(_ update: PlaybackHandoff) {
        guard current?.episodeID == update.episodeID, !playbackRequested, !isPlaying else { return }
        ownsPosition = false
        time = PlaybackPositionPolicy.validTime(update.position, measuredDuration: assetDuration)
        transport.seek(to: time)
        skipSuppressedUntil = time + 1
        publishNowPlaying()
    }

    func pause() {
        handoffRequest = nil
        Diagnostics.emit("user.pause", episode: current?.episodeID)
        transport.pause()
        transportState.requestPause()
        persistPosition(force: true)
        publishNowPlaying()
    }

    func toggle() { (playbackRequested || handoffRequest != nil) ? pause() : play() }

    /// Seeking never changes playback intent. This is especially important for
    /// lock-screen scrubbing while paused: AVPlayer must remain paused.
    func seek(to seconds: Double, suppressSkippingUntil suppressionBoundary: Double? = nil) {
        Diagnostics.emit("playback.seek", episode: current?.episodeID, fields: ["seconds": "\(seconds)"])
        guard current != nil, seconds.isFinite else { return }
        ownsPosition = true
        let clamped = PlaybackPositionPolicy.validTime(
            max(0, seconds), measuredDuration: assetDuration)
        // Seeking into a skipped row (tapping it in the list) plays it.
        let chosen = skipPlan.first { clamped >= $0.start && clamped < $0.end }
        skipSuppressedUntil = suppressionBoundary ?? chosen?.end ?? (clamped + 1)
        transport.seek(to: clamped)
        time = clamped
        persistPosition(force: true, reopening: true)
        publishNowPlaying()
    }

    func skip(_ delta: Double) { seek(to: time + delta) }

    /// Start of the next chapter. Nothing happens in the last one.
    func seekToNextChapter() {
        guard let target = ChapterNavigation.nextStart(after: time, in: chapterStarts)
        else { return }
        seek(to: target)
    }

    /// Restarts the current chapter, or steps back one near its start.
    func seekToPreviousChapter() {
        guard let target = ChapterNavigation.previousStart(before: time, in: chapterStarts)
        else { return }
        seek(to: target)
    }

    /// Plays a span this time even though its type is skipped.
    func hear(from start: Double, to end: Double) {
        guard current != nil, end > start else { return }
        heardSpans.append(start...end)
    }

    func undoLastSkip() {
        Diagnostics.emit("playback.undo_skip", episode: current?.episodeID)
        guard let event = lastSkip else { return }
        PlaybackStats.revert(skipped: event.to - event.from)
        ReviewPrompt.revertSkip()
        seek(to: event.from, suppressSkippingUntil: event.to)
        lastSkip = nil
    }

    private func scheduleSleepTimer() {
        sleepTask?.cancel()
        sleepTask = nil
        Diagnostics.emit("playback.sleep_timer", outcome: "started", episode: current?.episodeID,
                         fields: ["timer": "\(sleepTimer)"])
        guard case .at(let date) = sleepTimer else { return }
        sleepTask = Task { [weak self] in
            let delay = date.timeIntervalSinceNow
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            self?.checkSleepDeadline()
        }
    }

    /// Also checked on every playback position update, which keeps arriving
    /// while audio plays in the background, so the timer does not depend on a
    /// single scheduled wake-up.
    func checkSleepDeadline(now: Date = .now) {
        guard case .at(let date) = sleepTimer, now >= date else { return }
        sleepTimer = .off
        Diagnostics.emit("playback.sleep_timer", outcome: "succeeded", episode: current?.episodeID)
        pause()
    }

    func dismissSkipToast() { lastSkip = nil }

    func refreshSegments() {
        guard let episode = current else { return }
        // A completed progressive download is the episode's file: its
        // analysis applies to what is playing.
        let loaded = loadedAssetIdentity == Self.progressiveIdentity(episode.episodeID)
            && ProgressiveDownloads.shared.completedFiles[episode.episodeID] == episode.localFileName
            ? episode.currentAssetIdentity : loadedAssetIdentity
        skipPlanTypes = nil
        guard loaded == episode.currentAssetIdentity else {
            skipPlan = []
            return
        }
        refreshSkipPlan(for: episode)
    }

    /// Rebuilt when the ads, chapters or skip types change. Kept one span per
    /// row, unmerged, so "Don't skip this one" and tapping a row act on that
    /// row and not on its skipped neighbors.
    private func refreshSkipPlan(for episode: Episode) {
        skipPlanTypes = episode.skipTypes.rawValue
        skipPlan = EpisodeOutline.plan(
            episode, duration: assetDuration ?? Self.validDuration(episode.duration))
            .filter(\.skipped)
            .map { PlaybackSegment(start: $0.start, end: $0.end,
                                   kind: $0.kind == ChapterKind.ad.rawValue ? nil : $0.kind) }
    }

    /// What to skip now: the plan's spans, less those chosen to be heard,
    /// with back-to-back spans joined so they go in one jump.
    private func skipSegments(for episode: Episode) -> [PlaybackSegment] {
        if let built = skipPlanTypes, built != episode.skipTypes.rawValue { refreshSkipPlan(for: episode) }
        var spans = skipPlan
        if !heardSpans.isEmpty {
            spans.removeAll { EpisodeOutline.isHeard($0.start, $0.end, heardSpans) }
        }
        return PlaybackSkipPolicy.merged(spans)
    }

    private func refreshChapters() {
        let sorted = current?.chapters.sorted { $0.start < $1.start } ?? []
        chapterStarts = OutlineRow.rows(sorted, duration: .infinity).map(\.start)
        if let current, skipPlanTypes != nil { refreshSkipPlan(for: current) }
        publishedChapterIndex = ChapterNavigation.index(at: time, starts: chapterStarts)
    }

    private func handle(_ event: PlaybackTransportEvent) {
        switch event {
        case .position: break
        default: Diagnostics.emit("playback.observation", episode: current?.episodeID, fields: ["observation": "\(event)", "accepted": "\(eventGate.accepts(event.generation))"])
        }
        guard eventGate.accepts(event.generation) else { return }

        switch event {
        case let .state(_, observation):
            let wasPlaying = isPlaying
            transportState.observe(observation)
            publishNowPlaying()
            if isPlaying != wasPlaying {
                NotificationCenter.default.post(name: .listenArcPlaybackStateDidChange, object: nil)
            }
        case let .failure(_, message):
            transportState.fail(message)
            publishNowPlaying()
        case let .position(_, seconds):
            checkSleepDeadline()
            tick(seconds)
        case let .duration(_, seconds):
            if assetDuration == nil || abs((assetDuration ?? 0) - seconds) > 0.001 {
                adoptAssetDuration(seconds)
            }
        case .ended:
            finishAndAdvance()
        case .interruptionBegan:
            interruptionPolicy.began(playbackRequested: playbackRequested)
            pause()
        case let .interruptionEnded(_, shouldResume):
            if interruptionPolicy.ended(systemAllowsResume: shouldResume) { play() }
        case .oldOutputUnavailable:
            pause()
        }
    }

    private func adoptAssetDuration(_ seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        assetDuration = seconds
        duration = seconds
        if let episode = current {
            if abs(episode.duration - seconds) > 1 { episode.duration = seconds }
            episode.assetDurationMeasured = true
            let safeTime = PlaybackPositionPolicy.validTime(
                time, measuredDuration: seconds)
            if safeTime != time {
                time = safeTime
                transport.seek(to: safeTime)
            }
        }
        persistPosition(force: true)
        refreshSegments()
        publishNowPlaying()
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite, playbackRequested || isPlaying else { return }
        let safeTime = PlaybackPositionPolicy.validTime(
            seconds, measuredDuration: assetDuration)
        time = safeTime
        persistPosition()

        if isPlaying, let assetDuration,
           safeTime >= assetDuration - 0.25 {
            finishAndAdvance()
            return
        }

        // Now Playing carries the chapter number; publish only on a change.
        if !chapterStarts.isEmpty,
           ChapterNavigation.index(at: safeTime, starts: chapterStarts) != publishedChapterIndex {
            publishNowPlaying()
        }

        guard let episode = current,
              let segment = PlaybackSkipPolicy.segment(
                at: safeTime,
                segments: skipSegments(for: episode),
                suppressedUntil: skipSuppressedUntil) else { return }

        let target = segment.end
        let event = SkipEvent(from: safeTime, to: target, kind: segment.kind)
        PlaybackStats.record(skipped: target - safeTime)
        ReviewPrompt.recordSkip()
        Diagnostics.emit("playback.ad_skip", episode: current?.episodeID,
                         fields: ["from_seconds": "\(safeTime)", "to_seconds": "\(target)",
                                  "kind": SkipTypes.noun(segment.kind)])
        skipSuppressedUntil = target
        transport.seek(to: target)
        time = target
        persistPosition(force: true)
        if target >= (assetDuration ?? .infinity) - 0.5 {
            finishAndAdvance()
        } else {
            showSkipToast(event)
        }
    }

    private func finishAndAdvance() {
        Diagnostics.emit("playback.finish_advance", outcome: "started", episode: current?.episodeID)
        guard !isAdvancing, let finished = current else { return }
        isAdvancing = true
        defer { isAdvancing = false }

        // Read the order first: finishing removes this episode from the Queue,
        // and its place there decides what plays next.
        let upcoming = nextQueuedEpisodes(after: finished.episodeID)
        guard positionPersistence.finish(episode: finished, measuredDuration: assetDuration) else {
            transport.pause()
            transportState.fail("Playback progress could not be saved. Free some storage and try again.")
            publishNowPlaying()
            return
        }
        time = finished.playPosition

        if sleepTimer == .endOfEpisode {
            Diagnostics.emit("playback.sleep_timer", outcome: "succeeded", episode: finished.episodeID,
                             fields: ["timer": "endOfEpisode"])
            sleepTimer = .off
            pause()
            return
        }

        guard queueStore.isAttached else {
            stop()
            return
        }
        if case .single = source {
            stop()
            return
        }
        if case .playlist(let id, _) = source,
           PlaylistStore.shared.playlist(id)?.continuesAfterEpisode == false {
            stop()
            return
        }
        for next in upcoming {
            if load(next, autoplay: true, from: source, order: playlistOrder) { return }
        }
        stop()
    }

    /// Loads and plays the next episode of the current source.
    private func advance(after episode: Episode) -> Bool {
        isAdvancing = true
        defer { isAdvancing = false }
        for next in nextQueuedEpisodes(after: episode.episodeID) {
            if load(next, autoplay: true, from: source, order: playlistOrder) { return true }
        }
        return false
    }

    /// Next-track navigation does not mark the current episode completed.
    func skipToNextInQueue() {
        guard !isAdvancing, let current else { return }
        isAdvancing = true
        defer { isAdvancing = false }

        persistPosition(force: true)
        for next in nextQueuedEpisodes(after: current.episodeID) {
            if load(next, autoplay: true, from: source, order: playlistOrder) { return }
        }
    }

    /// What follows, by source: the rest of the Queue, the rest of the
    /// playlist as it was when playback started, or nothing.
    private func nextQueuedEpisodes(after episodeID: String?) -> [Episode] {
        switch source {
        case .queue:
            return queueStore.nextEpisodes(after: episodeID)
        case .playlist:
            let live = playlistOrder.filter { !$0.isDeleted && $0.modelContext != nil }
            let start = live.firstIndex { $0.episodeID == episodeID }.map { $0 + 1 } ?? live.count
            return live[start...].filter { $0.episodeID != episodeID && !$0.isCompleted }
        case .single:
            return []
        }
    }

    private func updateNextTrackCommand() {
        publisher.setNextEnabled(
            current != nil && !nextQueuedEpisodes(after: current?.episodeID).isEmpty)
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

    private func persistPosition(force: Bool = false, reopening: Bool = false) {
        guard let episode = current, ownsPosition else { return }
        positionPersistence.checkpoint(
            episode: episode,
            position: time,
            measuredDuration: assetDuration,
            force: force, reopening: reopening)
    }

    func persistPositionNow() { persistPosition(force: true) }

    private func publishNowPlaying() {
        guard let episode = current else { return }
        let elapsed = PlaybackPositionPolicy.validTime(
            time, measuredDuration: assetDuration)
        let chapter = ChapterNavigation.index(at: elapsed, starts: chapterStarts)
        publishedChapterIndex = chapter
        publisher.publish(PlaybackNowPlayingSnapshot(
            title: episode.title,
            artist: episode.podcast?.title ?? "",
            artworkURL: episode.podcast?.artworkURL,
            elapsed: elapsed,
            duration: assetDuration,
            rate: isPlaying ? Self.validRate(rate) : 0,
            chapterNumber: chapter,
            chapterCount: chapterStarts.isEmpty ? nil : chapterStarts.count))
    }

    private static func validRate(_ value: Double) -> Double {
        guard value.isFinite, value > 0, value <= 4 else { return 1 }
        return value
    }

    private static func validDuration(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        return value
    }

    private static func progressiveIdentity(_ episodeID: String) -> String { "progressive:\(episodeID)" }

    /// The download feeding playback failed: keep listening from the stream at
    /// the same position, without ad skipping (its ads may differ).
    func streamAfterProgressiveFailure(_ episodeID: String) {
        guard let episode = current, episode.episodeID == episodeID,
              loadedAssetIdentity == Self.progressiveIdentity(episodeID),
              let url = URL(string: episode.enclosureURL) else { return }
        let resume = transportState.playbackRequested
        let generation = eventGate.advance()
        transportState.reset()
        loadedAssetIdentity = "remote:\(episode.enclosureURL)"
        refreshSegments()
        Diagnostics.emit("playback.progressive_fallback", episode: episodeID)
        transport.load(url: url, initialTime: time, generation: generation)
        if resume { play() }
    }

    private static func isPlayableURL(_ url: URL) -> Bool {
        if url.isFileURL {
            return FileManager.default.fileExists(atPath: url.path)
        }
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }
}
