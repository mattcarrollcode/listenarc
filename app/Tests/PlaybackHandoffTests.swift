import XCTest
#if canImport(ListenArc)
@testable import ListenArc
#else
@testable import ListenArcSharedHarness
#endif

@MainActor
final class PlaybackHandoffTests: XCTestCase {
    private func store(_ name: String = UUID().uuidString) -> (PlaybackHandoffStore, UserDefaults) {
        let defaults = UserDefaults(suiteName: "handoff-tests-" + name)!
        defaults.removePersistentDomain(forName: "handoff-tests-" + name)
        return (PlaybackHandoffStore(defaults: defaults), defaults)
    }

    func testPhoneWatchPhoneRewindCompletionAndOfflineReload() throws {
        let (phone, _) = store()
        let (watch, defaults) = store()
        let first = try XCTUnwrap(phone.record(id: "episode", position: 300, played: false, asset: "audio", now: Date(timeIntervalSince1970: 100)))
        XCTAssertTrue(watch.accept(first, asset: "audio", activelyPlaying: false))
        // Clock skew cannot make an action after a received revision older.
        let rewind = try XCTUnwrap(watch.record(id: "episode", position: 120, played: false, asset: "audio", now: Date(timeIntervalSince1970: 90)))
        XCTAssertGreaterThan(rewind.updatedAt, first.updatedAt)
        XCTAssertTrue(phone.accept(rewind, asset: "audio", activelyPlaying: false))
        XCTAssertFalse(phone.accept(first, asset: "audio", activelyPlaying: false))
        XCTAssertEqual(phone.values["episode"]?.position, 120)
        let completion = try XCTUnwrap(phone.record(id: "episode", position: 600, played: true, asset: "audio", now: Date(timeIntervalSince1970: 110)))
        XCTAssertTrue(watch.accept(completion, asset: "audio", activelyPlaying: false))
        XCTAssertFalse(watch.accept(rewind, asset: "audio", activelyPlaying: false))
        XCTAssertTrue(PlaybackHandoffStore(defaults: defaults).values["episode"]?.played == true)
        let replay = try XCTUnwrap(watch.record(id: "episode", position: 0, played: false, asset: "audio", now: Date(timeIntervalSince1970: 120)))
        XCTAssertTrue(phone.accept(replay, asset: "audio", activelyPlaying: false))
        XCTAssertFalse(phone.values["episode"]!.played)
    }

    func testRejectsDuplicateActivePlaybackWrongAudioAndInvalidValues() throws {
        let (sender, _) = store(); let (receiver, _) = store()
        let value = try XCTUnwrap(sender.record(id: "episode", position: 30, played: false, asset: "original"))
        XCTAssertFalse(receiver.accept(value, asset: "replacement", activelyPlaying: false))
        XCTAssertFalse(receiver.accept(value, asset: "original", activelyPlaying: true))
        XCTAssertTrue(receiver.accept(value, asset: "original", activelyPlaying: false))
        XCTAssertFalse(receiver.accept(value, asset: "original", activelyPlaying: false))
        XCTAssertNil(sender.record(id: "episode", position: .nan, played: false, asset: nil))
        var invalid = value; invalid.updatedAt = .infinity
        XCTAssertFalse(receiver.accept(invalid, asset: nil, activelyPlaying: false))
    }

    func testWirePayloadIsBoundedAndPropertyListCompatible() throws {
        let (store, _) = store()
        for index in 0..<130 { store.record(id: "episode-\(index)", position: Double(index), played: false, asset: nil) }
        let message = store.message
        XCTAssertTrue(PropertyListSerialization.propertyList(message, isValidFor: .binary))
        XCTAssertEqual(PlaybackHandoff.decode(message).count, 100)
        XCTAssertLessThanOrEqual((message[PlaybackHandoff.contextKey] as! Data).count, 60_000)
        XCTAssertTrue(PlaybackHandoff.decode([PlaybackHandoff.contextKey: Data("garbage".utf8)]).isEmpty)
    }

    func testTimeoutAndLateReplyCompleteOnlyOnce() {
        var starts = 0
        let request = PlaybackHandoffRequest { starts += 1 }
        request.finish(); request.finish()
        XCTAssertEqual(starts, 1)
    }
}
