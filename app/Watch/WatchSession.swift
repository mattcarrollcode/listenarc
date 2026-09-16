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
        Task { @MainActor in WatchLibrary.shared.publish() }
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

    @MainActor
    func publish(ids: [String], managed: [String]) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        try? WCSession.default.updateApplicationContext([
            WatchMessage.libraryKey: ids, WatchMessage.managedKey: managed,
            WatchMessage.publishedKey: Date.now.timeIntervalSince1970])
    }

    @MainActor
    func reportPlayback(id: String, position: Double, played: Bool) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        WCSession.default.transferUserInfo(
            [WatchMessage.playbackKey: [id: ["position": position, "played": played]]])
    }

    /// Episodes the person deleted here, so Up Next sync doesn't send them back.
    @MainActor
    func reportDeleted(_ ids: [String]) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        WCSession.default.transferUserInfo([WatchMessage.deletedKey: ids])
    }
}
