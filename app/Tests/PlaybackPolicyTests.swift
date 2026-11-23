import SwiftData
import XCTest
@testable import ListenArc

@MainActor
final class PlaybackPolicyTests: XCTestCase {
    private final class FakeTransport: PlaybackTransporting {
        struct Load: Equatable {
            let url: URL
            let initialTime: Double
            let generation: Int
        }

        var eventHandler: ((PlaybackTransportEvent) -> Void)?
        var loads: [Load] = []
        var playRates: [Double] = []
        var setRates: [Double] = []
        var pauseCount = 0
        var seeks: [Double] = []
        var stopCount = 0

        func load(url: URL, initialTime: Double, generation: Int) {
            loads.append(Load(url: url, initialTime: initialTime, generation: generation))
        }
        func play(rate: Double) { playRates.append(rate) }
        func setRate(_ rate: Double) { setRates.append(rate) }
        func pause() { pauseCount += 1 }
        func seek(to seconds: Double) { seeks.append(seconds) }
        func stop() { stopCount += 1 }
        func emit(_ event: PlaybackTransportEvent) { eventHandler?(event) }
    }

    private final class FakePublisher: PlaybackPublishing {
        var commands: PlaybackRemoteCommands?
        var installationCount = 0
        var snapshots: [PlaybackNowPlayingSnapshot] = []
        var clearCount = 0
        var nextEnabled: [Bool] = []

        func installRemoteCommands(_ commands: PlaybackRemoteCommands) {
            installationCount += 1
            self.commands = commands
        }
        func publish(_ snapshot: PlaybackNowPlayingSnapshot) { snapshots.append(snapshot) }
        func clear() { clearCount += 1 }
        func setNextEnabled(_ enabled: Bool) { nextEnabled.append(enabled) }
    }

    func testRemoteCommandsAttachOnceAndNotDuringInitialization() throws {
        let publisher = FakePublisher()
        let player = PlayerService(transport: FakeTransport(), publisher: publisher)
        XCTAssertEqual(publisher.installationCount, 0)
        let episode = Episode(guid: "fixture", title: "Fixture", pubDate: .now, duration: 60,
                              enclosureURL: "https://example.invalid/audio.mp3")
        _ = player.load(episode, autoplay: false)
        _ = player.load(episode, autoplay: false)
        XCTAssertEqual(publisher.installationCount, 1)
    }

    private func episode(
        _ id: String, duration: Double = 100, position: Double = 0
    ) -> Episode {
        let episode = Episode(
            guid: id, title: id, pubDate: .now, duration: duration,
            enclosureURL: "https://example.com/\(id).mp3")
        episode.internalID = id
        episode.playPosition = position
        return episode
    }

    func testRemoteResumeMovesPausedTransportWithoutEchoOrAutoplay() {
        let (player, transport, _) = makePlayer()
        let item = episode("handoff", duration: 900, position: 40)
        player.load(item, autoplay: false)
        var checkpoints = 0
        player.didCheckpoint = { _ in checkpoints += 1 }
        let update = PlaybackHandoff(episodeID: item.episodeID, position: 260, played: false,
            updatedAt: 100, deviceID: "watch")
        item.playPosition = update.position
        player.applyRemotePlayback(update)
        XCTAssertEqual(player.time, 260)
        XCTAssertEqual(transport.seeks.last, 260)
        XCTAssertTrue(transport.playRates.isEmpty)
        transport.emit(.position(generation: transport.loads.last!.generation, seconds: 40))
        player.persistPositionNow()
        XCTAssertEqual(item.playPosition, 260)
        XCTAssertEqual(checkpoints, 0)
        player.play()
        XCTAssertEqual(player.time, 260)
        XCTAssertEqual(transport.playRates.count, 1)
        XCTAssertEqual(checkpoints, 1)
    }

    func testCancelledHandoffCannotStartPlaybackFromLateReply() {
        let (player, transport, _) = makePlayer()
        var completion: (() -> Void)?
        player.beforePlay = { _, callback in completion = callback }
        player.load(episode("handoff"))
        XCTAssertTrue(transport.playRates.isEmpty)
        player.pause()
        completion?()
        XCTAssertTrue(transport.playRates.isEmpty)
        XCTAssertFalse(player.playbackRequested)
    }

    private func makePlayer() -> (PlayerService, FakeTransport, FakePublisher) {
        let transport = FakeTransport()
        let publisher = FakePublisher()
        return (
            PlayerService(transport: transport, publisher: publisher),
            transport, publisher)
    }

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: Schema([
                Podcast.self, Episode.self, AdSegment.self,
                Chapter.self, Annotation.self
            ]),
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }

    func testLoadFailureIsRecoverableAndRetryClearsError() {
        let (player, transport, _) = makePlayer()
        XCTAssertTrue(player.load(episode("failure")))
        let generation = transport.loads[0].generation
        XCTAssertTrue(player.playbackRequested)
        XCTAssertTrue(player.isBuffering)

        transport.emit(.failure(generation: generation, message: "network unavailable"))
        XCTAssertEqual(player.playbackError, "network unavailable")
        XCTAssertFalse(player.playbackRequested)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isBuffering)

        player.play()
        XCTAssertNil(player.playbackError)
        XCTAssertTrue(player.playbackRequested)
        XCTAssertTrue(player.isBuffering)
        XCTAssertEqual(transport.playRates.count, 2)
    }

    func testBufferingRecoversWithoutBecomingAnIntentionalPause() {
        let (player, transport, publisher) = makePlayer()
        player.load(episode("buffering"))
        let generation = transport.loads[0].generation

        transport.emit(.state(generation: generation, .waiting))
        XCTAssertTrue(player.playbackRequested)
        XCTAssertTrue(player.isBuffering)
        XCTAssertFalse(player.isPlaying)

        transport.emit(.state(generation: generation, .playing))
        XCTAssertTrue(player.playbackRequested)
        XCTAssertFalse(player.isBuffering)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(publisher.snapshots.last?.rate, player.rate)
    }

    func testInterruptionDuringBufferingResumesOnlyWhenSystemPermits() {
        let (player, transport, _) = makePlayer()
        player.load(episode("interruption"))
        let generation = transport.loads[0].generation
        transport.emit(.state(generation: generation, .waiting))

        transport.emit(.interruptionBegan(generation: generation))
        XCTAssertFalse(player.playbackRequested)
        XCTAssertFalse(player.isBuffering)
        XCTAssertEqual(transport.pauseCount, 1)

        transport.emit(.interruptionEnded(generation: generation, shouldResume: true))
        XCTAssertTrue(player.playbackRequested)
        XCTAssertTrue(player.isBuffering)
        XCTAssertEqual(transport.playRates.count, 2)

        transport.emit(.interruptionBegan(generation: generation))
        transport.emit(.interruptionEnded(generation: generation, shouldResume: false))
        XCTAssertFalse(player.playbackRequested)
        XCTAssertEqual(transport.playRates.count, 2)
    }

    func testOldOutputRouteChangePausesPlayback() {
        let (player, transport, _) = makePlayer()
        player.load(episode("route"))
        let generation = transport.loads[0].generation
        transport.emit(.state(generation: generation, .playing))
        XCTAssertTrue(player.isPlaying)

        transport.emit(.oldOutputUnavailable(generation: generation))
        XCTAssertFalse(player.playbackRequested)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(transport.pauseCount, 1)
    }

    func testSeekWhilePausedPreservesIntentAndUsesMeasuredDuration() {
        let (player, transport, publisher) = makePlayer()
        let item = episode("seek", duration: 20)
        player.load(item, autoplay: false)
        let generation = transport.loads[0].generation
        transport.emit(.duration(generation: generation, seconds: 120))

        player.seek(to: 70)
        XCTAssertEqual(player.time, 70)
        XCTAssertEqual(item.playPosition, 70)
        XCTAssertEqual(item.duration, 120)
        XCTAssertTrue(item.assetDurationMeasured == true)
        XCTAssertEqual(transport.seeks.last, 70)
        XCTAssertTrue(transport.playRates.isEmpty)
        XCTAssertFalse(player.playbackRequested)
        XCTAssertEqual(publisher.snapshots.last?.rate, 0)
    }

    func testEndOfItemCompletesAndAdvancesQueue() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let current = episode("current", duration: 80)
        let next = episode("next")
        current.addedToQueueAt = Date(timeIntervalSince1970: 1)
        next.addedToQueueAt = Date(timeIntervalSince1970: 2)
        context.insert(current)
        context.insert(next)
        try context.save()

        let (player, transport, _) = makePlayer()
        player.attach(modelContext: context)
        player.load(current)
        let generation = transport.loads[0].generation
        transport.emit(.duration(generation: generation, seconds: 93))
        transport.emit(.ended(generation: generation))

        XCTAssertTrue(current.isPlayed)
        XCTAssertNotNil(current.playedAt)
        XCTAssertEqual(current.playPosition, 93)
        XCTAssertNil(current.addedToQueueAt)
        XCTAssertTrue(player.current === next)
        XCTAssertEqual(transport.loads.count, 2)
        XCTAssertEqual(transport.playRates.count, 2)
    }

    func testPlaylistContinuesThroughItsOrderEvenAfterTheFinishedEpisodeLeavesIt() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let items = ["a", "b", "c"].map { episode($0, duration: 93) }
        items.forEach(context.insert)
        try context.save()
        let (player, transport, _) = makePlayer()
        player.attach(modelContext: context)

        player.load(items[1], from: .playlist(id: "p", name: "P"), order: items)
        let generation = transport.loads[0].generation
        transport.emit(.duration(generation: generation, seconds: 93))
        transport.emit(.ended(generation: generation))

        XCTAssertTrue(items[1].isPlayed)
        XCTAssertTrue(player.current === items[2])
        XCTAssertEqual(player.source, .playlist(id: "p", name: "P"))
    }

    func testOneEpisodeOnItsOwnStopsWhenItEnds() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let alone = episode("alone", duration: 93)
        let queued = episode("queued")
        queued.addedToQueueAt = .now
        [alone, queued].forEach(context.insert)
        try context.save()
        let (player, transport, _) = makePlayer()
        player.attach(modelContext: context)

        player.load(alone)
        XCTAssertEqual(player.source, .single)
        transport.emit(.ended(generation: transport.loads[0].generation))
        XCTAssertNil(player.current)
        XCTAssertEqual(transport.loads.count, 1)
    }

    func testPlayAtTheEndOfAFinishedEpisodeMovesOnInsteadOfRestarting() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let first = episode("first", duration: 93)
        let second = episode("second")
        first.addedToQueueAt = Date(timeIntervalSince1970: 1)
        second.addedToQueueAt = Date(timeIntervalSince1970: 2)
        [first, second].forEach(context.insert)
        try context.save()
        let (player, transport, _) = makePlayer()
        player.attach(modelContext: context)

        player.load(first)
        let generation = transport.loads[0].generation
        transport.emit(.duration(generation: generation, seconds: 93))
        transport.emit(.state(generation: generation, .playing))
        transport.emit(.position(generation: generation, seconds: 92.4))
        // The end was missed: playback stopped at the end, already marked played.
        player.pause()
        first.isPlayed = true

        player.play()
        XCTAssertTrue(player.current === second)
        XCTAssertFalse(transport.seeks.contains(0), "the finished episode must not restart")
    }

    func testResumingInTheLastTenthKeepsThePositionAndRestartsOnlyAtTheEnd() {
        let (player, transport, _) = makePlayer()
        let item = episode("late", duration: 100)
        player.load(item)
        let generation = transport.loads[0].generation
        transport.emit(.duration(generation: generation, seconds: 100))
        transport.emit(.state(generation: generation, .playing))
        transport.emit(.position(generation: generation, seconds: 92))
        player.pause()
        XCTAssertTrue(item.isPlayed, "marked played at 90%")

        player.play()
        XCTAssertEqual(player.time, 92)
        XCTAssertFalse(transport.seeks.contains(0), "a resume at 92% must not restart")
        XCTAssertTrue(item.isPlayed)

        player.pause()
        player.seek(to: 96)
        item.isPlayed = true
        player.play()
        XCTAssertEqual(player.time, 0, "at the very end, play starts over")
        XCTAssertFalse(item.isPlayed)
    }

    func testStaleCallbacksAfterEpisodeSwitchAreIgnored() {
        let (player, transport, _) = makePlayer()
        let first = episode("first")
        let second = episode("second", position: 12)
        player.load(first)
        let oldGeneration = transport.loads[0].generation
        player.load(second, autoplay: false)
        let currentGeneration = transport.loads[1].generation

        transport.emit(.failure(generation: oldGeneration, message: "stale failure"))
        transport.emit(.duration(generation: oldGeneration, seconds: 999))
        transport.emit(.position(generation: oldGeneration, seconds: 88))
        transport.emit(.ended(generation: oldGeneration))
        transport.emit(.interruptionBegan(generation: oldGeneration))

        XCTAssertTrue(player.current === second)
        XCTAssertEqual(player.time, 12)
        XCTAssertEqual(player.duration, 100)
        XCTAssertNil(player.playbackError)
        XCTAssertFalse(first.isPlayed)
        XCTAssertFalse(second.isPlayed)

        transport.emit(.duration(generation: currentGeneration, seconds: 140))
        XCTAssertEqual(player.duration, 140)
    }

    func testAnEpisodeSetNotToSkipAdsPlaysThroughThem() {
        let (player, transport, _) = makePlayer()
        let item = episode("no-skip", duration: 100, position: 20)
        let segment = AdSegment(start: 25, end: 40)
        segment.episode = item
        item.adSegments.append(segment)
        item.skipsAds = false
        player.load(item)
        let generation = transport.loads[0].generation
        transport.emit(.duration(generation: generation, seconds: 100))
        transport.emit(.state(generation: generation, .playing))
        transport.emit(.position(generation: generation, seconds: 30))

        XCTAssertFalse(transport.seeks.contains(40))
        XCTAssertNil(player.lastSkip)
    }

    func testSkippingRemainsUndoablePastFeedDuration() {
        let (player, transport, _) = makePlayer()
        let item = episode("skip", duration: 60, position: 80)
        let segment = AdSegment(start: 75, end: 90)
        segment.episode = item
        item.adSegments.append(segment)
        player.load(item)
        let generation = transport.loads[0].generation
        XCTAssertEqual(transport.loads[0].initialTime, 80)
        transport.emit(.duration(generation: generation, seconds: 100))
        transport.emit(.state(generation: generation, .playing))
        transport.emit(.position(generation: generation, seconds: 80))

        XCTAssertEqual(transport.seeks.last, 90)
        XCTAssertEqual(player.lastSkip?.from, 80)
        player.undoLastSkip()
        XCTAssertEqual(transport.seeks.last, 80)
        XCTAssertNil(player.lastSkip)

        transport.emit(.position(generation: generation, seconds: 80))
        XCTAssertEqual(transport.seeks.filter { $0 == 90 }.count, 1)
    }

    func testUpNextContinuesBelowThePlayingEpisodeWithoutWrapping() {
        let queue = ["a", "b", "c", "d"].map { episode($0) }
        queue[3].isPlayed = true
        let ids = { (id: String?) in PlaybackQueuePolicy.eligible(queue, after: id).map(\.episodeID) }
        XCTAssertEqual(ids("b"), ["c"])
        XCTAssertEqual(ids("c"), [])
        XCTAssertEqual(ids("elsewhere"), ["a", "b", "c"])
    }

    func testSleepTimerPausesPlayback() async throws {
        let (player, transport, _) = makePlayer()
        let item = episode("sleep", duration: 900)
        player.load(item, autoplay: true)
        transport.emit(.state(generation: transport.loads.last!.generation, .playing))
        player.sleepTimer = .at(.now.addingTimeInterval(0.2))
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertGreaterThan(transport.pauseCount, 0, "the timer paused playback")
        XCTAssertEqual(player.sleepTimer, .off)
    }

    func testTransportReducerAndCompletionRejectInvalidInputs() {
        var state = PlaybackTransportState()
        state.requestPlay()
        state.observe(.waiting)
        state.requestPause()
        state.observe(.playing)
        XCTAssertFalse(state.playbackRequested)
        XCTAssertFalse(state.isBuffering)
        XCTAssertFalse(state.isPlaying)

        XCTAssertFalse(PlaybackQueuePolicy.shouldComplete(position: .nan, duration: 10))
        XCTAssertFalse(PlaybackQueuePolicy.shouldComplete(position: 10, duration: 0))
        XCTAssertFalse(PlaybackQueuePolicy.shouldComplete(position: 8.9, duration: 10))
        XCTAssertTrue(PlaybackQueuePolicy.shouldComplete(position: 9, duration: 10))
    }
}
