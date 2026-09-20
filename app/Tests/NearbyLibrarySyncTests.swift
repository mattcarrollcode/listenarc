import Foundation
import SwiftData
import Network
import XCTest
import LibraryTransferCore
#if canImport(ListenArc)
@testable import ListenArc
#else
@testable import ListenArcTransferHarness
#endif

@MainActor final class NearbyLibrarySyncTests: XCTestCase {
    private func container() throws -> ModelContainer {
        let schema = LibrarySchema.current
        let result = try ModelContainer(for: schema, configurations: ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        result.mainContext.autosaveEnabled = false; return result
    }
    func testPairingCodeRoundTripRejectsTruncationAndUnexpectedSchemes() throws {
        let peer = try LibraryPeerKeys.newInvitation()
        let decoded = try LibraryPeer.invitation(peer.invitation)
        XCTAssertEqual(decoded.id, peer.id); XCTAssertEqual(decoded.secret, peer.secret)
        XCTAssertEqual(decoded.secret.count, 32)
        XCTAssertThrowsError(try LibraryPeer.invitation(String(peer.invitation.dropLast())))
        XCTAssertThrowsError(try LibraryPeer.invitation(peer.invitation.replacingOccurrences(of: "listenarc-pair:", with: "https:")))
    }

    func testTLSRoundTripExchangesLibraryAndResumesOnlyMissingAudio() async throws {
        let source = try container(), target = try container()
        let author = UserDefaults.standard.string(forKey: "librarySyncInstallationID")
        defer { UserDefaults.standard.set(author, forKey: "librarySyncInstallationID") }
        UserDefaults.standard.set(UUID().uuidString, forKey: "librarySyncInstallationID")
        let podcast = Podcast(feedURL: "https://example.com/live", title: "Live test")
        let episode = Episode(guid: "episode", title: "Prepared episode", pubDate: .now, duration: 300, enclosureURL: "https://example.com/live.mp3")
        source.mainContext.insert(podcast); source.mainContext.insert(episode); episode.podcast = podcast; episode.playPosition = 55
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sender = LibrarySyncSession(context: source.mainContext, files: .init(root: root.appendingPathComponent("sender")))
        let receiver = LibrarySyncSession(context: target.mainContext, files: .init(root: root.appendingPathComponent("receiver")))
        let data = Data(repeating: 17, count: TransferFiles.chunkSize) + Data(repeating: 19, count: 1001)
        let audio = root.appendingPathComponent("source.mp3"); try data.write(to: audio)
        let manifest = try await sender.files.prepare(audio, fileExtension: "mp3")
        episode.audioSHA256 = manifest.sha256
        episode.transcriptJSON = Data(repeating: 32, count: 300_000) // Exercises chunked metadata too.
        episode.transcriptCheckpointAsset = "sha256:\(manifest.sha256)"
        let ad = AdSegment(start: 20, end: 35); ad.override = .notAnAd
        let chapter = Chapter(start: 0, title: "Publisher chapter", source: .publisher)
        let annotation = Annotation(start: 50, end: 60, kind: "missed_ad")
        annotation.capturedAssetIdentity = "sha256:\(manifest.sha256)"
        source.mainContext.insert(ad); source.mainContext.insert(chapter); source.mainContext.insert(annotation)
        ad.episode = episode; chapter.episode = episode; annotation.episode = episode
        try Persistence.saveRequired(source.mainContext, operation: "Seed nearby fixture")
        try LibrarySyncStore.write(TransferFiles.encoder().encode(manifest), entity: "episode:\(episode.episodeID)", field: "audio", in: source.mainContext)
        try await receiver.files.accept(sender.files.read(manifest.chunks[0]), chunk: manifest.chunks[0])
        var transferred: Int64 = 0
        receiver.transferred = { transferred += $0 }

        let invitation = try LibraryPeerKeys.newInvitation()
        let pair = try await connections(invitation)
        defer { pair.0.cancel(); pair.1.cancel(); pair.2.cancel() }
        async let serverReady: Void = pair.0.start()
        async let clientReady: Void = pair.1.start()
        _ = try await (serverReady, clientReady)
        let host = NearbyLibrarySync(session: sender, deviceName: "Source")
        let client = NearbyLibrarySync(session: receiver, deviceName: "Target")
        let service = Task { try await host.serve(pair.0, terminator: "done") }
        do {
            try await client.pull(pair.1)
            try await pair.1.send(.init(kind: "done"))
            try await service.value
        } catch { pair.0.cancel(); pair.1.cancel(); service.cancel(); _ = try? await service.value; throw error }
        XCTAssertLessThan(transferred, Int64(data.count), "The already received 4 MiB audio chunk must not be fetched again")
        let remaining = try await receiver.files.missing(manifest)
        XCTAssertTrue(remaining.isEmpty)
        _ = try LibrarySyncStore.materialize(in: target.mainContext, requireAudio: false)
        let copied = try XCTUnwrap(target.mainContext.fetch(FetchDescriptor<Episode>()).first)
        XCTAssertEqual(copied.title, episode.title); XCTAssertEqual(copied.playPosition, 55)
        XCTAssertEqual(copied.transcriptJSON, episode.transcriptJSON)
        XCTAssertEqual(copied.adSegments.first?.override, .notAnAd)
        XCTAssertEqual(copied.chapters.first?.title, "Publisher chapter")
        XCTAssertEqual(copied.annotations.first?.capturedAssetIdentity, "sha256:\(manifest.sha256)")
        let output = root.appendingPathComponent("received.mp3")
        try await receiver.files.assemble(manifest, to: output)
        XCTAssertEqual(try Data(contentsOf: output), data)
    }

    func testWrongPairingKeyCannotEstablishTLS() async throws {
        let invitation = try LibraryPeerKeys.newInvitation()
        let pair = try await connections(invitation, wrongKey: true)
        defer { pair.0.cancel(); pair.1.cancel(); pair.2.cancel() }
        let server = Task { try await pair.0.start() }
        do { try await pair.1.start(); XCTFail("A different PSK must not authenticate") }
        catch { }
        pair.0.cancel(); _ = try? await server.value
    }

    private func connections(_ invitation: LibraryPeer, wrongKey: Bool = false) async throws -> (LibraryPeerConnection, LibraryPeerConnection, NWListener) {
        let listener = try NWListener(using: NearbyLibrarySync.parameters(invitation, allowsCellular: false), on: .any)
        let incoming = TestConnectionMailbox()
        let deadline = DispatchWorkItem { listener.cancel(); Task { await incoming.fail() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(5), execute: deadline)
        defer { deadline.cancel() }
        listener.newConnectionHandler = { connection in Task { await incoming.put(connection) } }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let ready = TestListenerReady(continuation)
            listener.stateUpdateHandler = { state in
                switch state { case .ready: ready.finish(.success(())); case .failed(let error): ready.finish(.failure(error)); case .cancelled: ready.finish(.failure(CancellationError())); default: break }
            }
            listener.start(queue: .global(qos: .utility))
        }
        guard let port = listener.port else { listener.cancel(); throw TransferError.invalid("No test listener port") }
        var clientPeer = invitation
        if wrongKey { clientPeer.secret = Data(repeating: 1, count: 32) }
        let raw = NWConnection(host: "127.0.0.1", port: port, using: NearbyLibrarySync.parameters(clientPeer, allowsCellular: false))
        // Start the TCP handshake so the listener can hand off the server
        // connection. The channel installs its state handler before starting.
        let client = LibraryPeerConnection(raw, timeoutSeconds: wrongKey ? 3 : 15)
        let starting = Task { try await client.start() }
        let accepted = try await incoming.get()
        // start() is idempotent at the channel boundary; retain this attempt.
        _ = starting
        return (LibraryPeerConnection(accepted, timeoutSeconds: wrongKey ? 3 : 15), client, listener)
    }
}

private actor TestConnectionMailbox {
    var value: Result<NWConnection, Error>?
    var continuation: CheckedContinuation<NWConnection, Error>?
    func put(_ connection: NWConnection) { finish(.success(connection)) }
    func fail() { finish(.failure(TransferError.invalid("Local test connection timed out"))) }
    private func finish(_ result: Result<NWConnection, Error>) { if let continuation { self.continuation = nil; continuation.resume(with: result) } else { value = result } }
    func get() async throws -> NWConnection {
        if let value { self.value = nil; return try value.get() }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }
}
private final class TestListenerReady: @unchecked Sendable {
    let lock = NSLock()
    var continuation: CheckedContinuation<Void, Error>?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func finish(_ result: Result<Void, Error>) {
        lock.lock(); let value = continuation; continuation = nil; lock.unlock(); value?.resume(with: result)
    }
}
