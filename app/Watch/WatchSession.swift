import Foundation
import os
import WatchConnectivity

/// The watch side of WatchConnectivity: takes delivered episodes and removals,
/// and reports the library and playback back to the iPhone.
final class WatchSession: NSObject, WCSessionDelegate, @unchecked Sendable {
    static let shared = WatchSession()
    private let pendingDeliveries = OSAllocatedUnfairLock(initialState: 0)
    var hasPendingDeliveries: Bool { pendingDeliveries.withLock { $0 > 0 } }

    private func deliver(_ operation: @escaping @MainActor @Sendable () -> Void) {
        pendingDeliveries.withLock { $0 += 1 }
        Task { @MainActor in
            defer { pendingDeliveries.withLock { $0 -= 1 } }
            operation()
        }
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func session(_ session: WCSession,
                 activationDidCompleteWith activationState: WCSessionActivationState,
                 error: Error?) {
        let updates = PlaybackHandoff.decode(session.receivedApplicationContext)
        Task { @MainActor in
            WatchLibrary.shared.applyPlayback(updates)
            WatchLibrary.shared.publish()
        }
    }

    /// The delivered file is deleted when this returns, so it moves first.
    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let episode = WatchEpisode(metadata: file.metadata) else { return }
        let incoming = URL.documentsDirectory.appending(path: "Incoming", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        let staged = incoming.appending(path: "\(UUID().uuidString)-\(episode.fileName)")
        guard (try? FileManager.default.moveItem(at: file.fileURL, to: staged)) != nil else { return }
        deliver { WatchLibrary.shared.add(episode, from: staged) }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let ids = userInfo[WatchMessage.removeKey] as? [String] {
            deliver { WatchLibrary.shared.remove(Set(ids)) }
        }
        if let artwork = userInfo[WatchMessage.artworkKey] as? [String: Data] {
            deliver { WatchLibrary.shared.updateArtwork(artwork) }
        }
        if let corrections = userInfo[WatchMessage.adsKey] as? [String: [Double]] {
            deliver { WatchLibrary.shared.updateAds(corrections) }
        }
    }

    func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        let updates = PlaybackHandoff.decode(context)
        deliver { WatchLibrary.shared.applyPlayback(updates) }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let updates = PlaybackHandoff.decode(message)
        deliver { WatchLibrary.shared.applyPlayback(updates) }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        let id = message[PlaybackHandoff.requestKey] as? String
        let reply = PlaybackHandoffReply(replyHandler)
        deliver {
            if let id, WatchPlayer.shared.current?.id == id { WatchPlayer.shared.pause() }
            let values = id.flatMap { PlaybackHandoffStore.shared.values[$0] }.map { [$0] } ?? []
            reply.send([PlaybackHandoff.contextKey: (try? JSONEncoder().encode(values)) ?? Data()])
        }
    }

    @MainActor
    func requestHandoff(_ id: String, completion: @escaping @MainActor () -> Void) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { completion(); return }
        let request = PlaybackHandoffRequest(completion)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            request.finish()
        }
        session.sendMessage([PlaybackHandoff.requestKey: id], replyHandler: { reply in
            let updates = PlaybackHandoff.decode(reply)
            Task { @MainActor in WatchLibrary.shared.applyPlayback(updates); request.finish() }
        }, errorHandler: { _ in Task { @MainActor in request.finish() } })
    }

    @MainActor
    func publish(ids: [String], managed: [String]) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        var context = PlaybackHandoffStore.shared.message
        context.merge([
            WatchMessage.libraryKey: ids, WatchMessage.managedKey: managed,
            WatchMessage.publishedKey: Date.now.timeIntervalSince1970]) { _, new in new }
        try? WCSession.default.updateApplicationContext(context)
    }

    @MainActor
    func reportPlayback(id: String, position: Double, played: Bool) {
        let asset = WatchLibrary.shared.episode(id)?.assetIdentity
        guard PlaybackHandoffStore.shared.record(id: id, position: position, played: played, asset: asset) != nil else { return }
        WatchLibrary.shared.publish()
        let session = WCSession.default
        if session.activationState == .activated, session.isReachable {
            session.sendMessage(PlaybackHandoffStore.shared.message, replyHandler: nil, errorHandler: nil)
        }
    }

    /// Episodes the person deleted here, so Up Next sync doesn't send them back.
    @MainActor
    func reportDeleted(_ ids: [String]) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        WCSession.default.transferUserInfo([WatchMessage.deletedKey: ids])
    }
}
