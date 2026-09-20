import Foundation
import XCTest
#if canImport(ListenArc)
@testable import ListenArc
#else
@testable import ListenArcSharedHarness
#endif

@MainActor final class WatchReconciliationTests: XCTestCase {
    private func fixture(_ body: (URL, WatchReconciliationStore, WatchReconciliationStore) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = WatchReconciliationStore(url: root.appendingPathComponent("a/state.json"))
        let b = WatchReconciliationStore(url: root.appendingPathComponent("b/state.json"))
        try a.notePeer(b.installationID); try b.notePeer(a.installationID)
        try body(root, a, b)
    }

    func testCompletePlaybackReconciliationSurvivesRestartAndDrainsPastOneHundred() throws {
        try fixture { root, a, b in
            let updates = (0..<257).map { index in
                PlaybackHandoff(episodeID: "episode-\(index)", position: Double(index), played: false,
                    assetIdentity: "sha256:audio-\(index)", updatedAt: Double(index), deviceID: "phone")
            }
            try a.enqueueAll(updates)
            let restarted = WatchReconciliationStore(url: root.appendingPathComponent("a/state.json"))
            XCTAssertEqual(restarted.installationID, a.installationID)
            var received = Set<String>()
            while let packet = restarted.packet() {
                XCTAssertNotNil(WatchDeliveryPacket.decode(packet.message))
                let ack = try XCTUnwrap(b.receive(packet) { record in
                    received.insert(try JSONDecoder().decode(PlaybackHandoff.self, from: record.payload).episodeID)
                    return true
                })
                _ = try restarted.receive(ack) { _ in XCTFail("ack contains no mutation"); return false }
            }
            XCTAssertEqual(received.count, 257)
            XCTAssertEqual(restarted.pendingCount, 0)
        }
    }

    func testFailedApplyAndOldAcknowledgmentCannotEraseNewerPendingValue() throws {
        try fixture { _, a, b in
            try a.enqueue("old", kind: "fixture", key: "field")
            let old = try XCTUnwrap(a.packet())
            XCTAssertNil(try b.receive(old) { _ in false })
            XCTAssertEqual(a.pendingCount, 1)
            let ack = try XCTUnwrap(b.receive(old) { _ in true })
            try a.enqueue("new", kind: "fixture", key: "field")
            _ = try a.receive(ack) { _ in false }
            XCTAssertEqual(a.pendingCount, 1)
            let next = try XCTUnwrap(a.packet())
            var applied = 0
            _ = try b.receive(next) { _ in applied += 1; return true }
            _ = try b.receive(old) { _ in applied += 1; return true }
            XCTAssertEqual(applied, 1, "A delayed revision must not overwrite the newer value")
        }
    }

    func testIndexWriteFailureDoesNotAcknowledgeAndReentrantEnqueueSurvives() throws {
        try fixture { root, a, b in
            try a.enqueue("incoming", kind: "fixture", key: "field")
            let packet = try XCTUnwrap(a.packet())
            let index = root.appendingPathComponent("b/state.json")
            try FileManager.default.removeItem(at: index)
            try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
            XCTAssertThrowsError(try b.receive(packet) { _ in true })
            try FileManager.default.removeItem(at: index)
            XCTAssertNotNil(try b.receive(packet) { _ in
                try b.enqueue("reply", kind: "fixture", key: "outbound")
                return true
            })
            XCTAssertEqual(b.pendingCount, 1)
        }
    }

    func testLibraryPagesReconcileOnlyWhenCompleteAcrossRestart() throws {
        try fixture { root, a, b in
            let copies = (0..<137).map { WatchCopyReceipt(episodeID: "episode-\($0)", assetIdentity: "audio", selection: 1, managed: true) }
            try a.enqueueLibrary(copies)
            let records = try XCTUnwrap(a.packet()).records.reversed()
            var applied: [WatchCopyReceipt] = []
            var receiver = b
            for (offset, record) in records.enumerated() {
                let page = try JSONDecoder().decode(WatchLibraryPage.self, from: record.payload)
                XCTAssertTrue(try receiver.receiveLibrary(page) { applied = $0; return true })
                if offset < 2 { XCTAssertTrue(applied.isEmpty) }
                receiver = WatchReconciliationStore(url: root.appendingPathComponent("b/state.json"))
            }
            XCTAssertEqual(applied, copies)
        }
    }

    func testCompleteLibraryRetriesWhenItsConsumerIsUnavailable() throws {
        try fixture { root, a, b in
            let copies = (0..<51).map { WatchCopyReceipt(episodeID: "episode-\($0)", assetIdentity: "audio", selection: 1, managed: true) }
            try a.enqueueLibrary(copies)
            let records = try XCTUnwrap(a.packet()).records
            let first = try JSONDecoder().decode(WatchLibraryPage.self, from: records[0].payload)
            let last = try JSONDecoder().decode(WatchLibraryPage.self, from: records[1].payload)
            XCTAssertTrue(try b.receiveLibrary(first) { _ in XCTFail("incomplete snapshot"); return false })
            XCTAssertFalse(try b.receiveLibrary(last) { _ in false })
            let restarted = WatchReconciliationStore(url: root.appendingPathComponent("b/state.json"))
            var applied: [WatchCopyReceipt] = []
            XCTAssertTrue(try restarted.receiveLibrary(last) { applied = $0; return true })
            XCTAssertEqual(applied, copies)
        }
    }

    func testOldInstallationCannotSendUpdatesAfterPeerReplacement() throws {
        try fixture { root, a, b in
            try a.enqueue("old", kind: "fixture", key: "field")
            let old = try XCTUnwrap(a.packet())
            let replacement = WatchReconciliationStore(url: root.appendingPathComponent("new/state.json"))
            try b.notePeer(replacement.installationID)
            XCTAssertNil(try b.receive(old) { _ in XCTFail("old installation must be ignored"); return true })
        }
    }

    func testStagedDeliveryKeepsMetadataAcrossRelaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let episode = WatchEpisode(id: "episode", title: "Episode", show: "Show", duration: 100, published: .now,
            ads: [], chapters: [], position: 0, played: false, managed: true, fileName: "audio.mp3", assetIdentity: "exact", selection: 42)
        let source = root.appendingPathComponent("delivery")
        try Data("audio".utf8).write(to: source)
        let staging = WatchIncomingFiles(root: root.appendingPathComponent("Incoming"))
        _ = try staging.stage(episode, from: source)
        let recovered = try XCTUnwrap(WatchIncomingFiles(root: staging.root).recover().first)
        XCTAssertEqual(recovered.episode, episode)
        XCTAssertEqual(try Data(contentsOf: recovered.audio), Data("audio".utf8))
    }

    func testOutgoingPinSurvivesReplacementAndCleanupProtectsActiveTransfers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("library.mp3")
        try Data("original".utf8).write(to: source)
        let files = WatchTransferFiles(root: root.appendingPathComponent("outgoing"))
        let pinned = try files.pin(source)
        try Data("replacement".utf8).write(to: source, options: .atomic)
        XCTAssertEqual(try Data(contentsOf: pinned), Data("original".utf8))
        let old = Date(timeIntervalSinceNow: -172_800)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: pinned.deletingLastPathComponent().path)
        files.cleanup(keeping: [pinned])
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinned.path))
        files.release(source)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        files.cleanup(keeping: [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinned.path))
        XCTAssertEqual(try Data(contentsOf: source), Data("replacement".utf8))
    }
}
