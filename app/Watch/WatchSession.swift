import Foundation
import os
import WatchConnectivity

/// The watch side of WatchConnectivity: takes delivered episodes and removals,
/// and reports the library and playback back to the iPhone.
final class WatchSession: NSObject, WCSessionDelegate, @unchecked Sendable {
    static let shared = WatchSession()
    private let pendingDeliveries = OSAllocatedUnfairLock(initialState: 0)
    @MainActor private var deliveryChannel: WatchDeliveryChannel?
    @MainActor private var publishedCopies: [WatchCopyReceipt]?
    @MainActor private var publishedDeletions: [String: WatchRemoval] = [:]
    @MainActor private var lastReconciliationRequest: String?
    @MainActor private var channel: WatchDeliveryChannel {
        if let deliveryChannel { return deliveryChannel }
        let channel = WatchDeliveryChannel()
        channel.reportError = { WatchLibrary.shared.reportStorageFailure($0) }
        deliveryChannel = channel
        return channel
    }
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
        let peer = session.receivedApplicationContext[WatchDeliveryPacket.peerKey] as? String
        Task { @MainActor in
            self.channel.reconcile(peer: peer)
            self.publishedCopies = nil; self.publishedDeletions = [:]
            self.recoverIncoming()
            WatchLibrary.shared.applyPlayback(updates)
            WatchLibrary.shared.publish()
        }
    }

    /// The delivered file is deleted when this returns, so it moves first.
    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let episode = WatchEpisode(metadata: file.metadata) else { return }
        guard let staged = try? WatchIncomingFiles.shared.stage(episode, from: file.fileURL) else { return }
        deliver { self.adopt(staged) }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let packet = WatchDeliveryPacket.decode(userInfo) {
            deliver { self.receive(packet) }
            return
        }
        if let ids = userInfo[WatchMessage.removeKey] as? [String] {
            deliver { WatchLibrary.shared.remove(Set(ids.filter { WatchLibrary.shared.episode($0)?.selection == nil })) }
        }
        if let artwork = userInfo[WatchMessage.artworkKey] as? [String: Data] {
            deliver { WatchLibrary.shared.updateArtwork(artwork.filter { WatchLibrary.shared.episode($0.key)?.selection == nil }) }
        }
        // Unbound legacy corrections cannot prove which recording they target.
        if let data = userInfo[WatchMessage.boundAdsKey] as? Data,
           let corrections = try? PropertyListDecoder().decode([WatchAdCorrection].self, from: data) {
            deliver { WatchLibrary.shared.updateAds(corrections.filter { WatchLibrary.shared.episode($0.episodeID)?.selection == nil }) }
        }
    }

    func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        let updates = PlaybackHandoff.decode(context)
        let peer = context[WatchDeliveryPacket.peerKey] as? String
        let request = context[WatchDeliveryPacket.requestKey] as? String
        deliver {
            self.channel.observePeer(peer)
            WatchLibrary.shared.applyPlayback(updates)
            if let request, request != self.lastReconciliationRequest {
                self.lastReconciliationRequest = request
                self.publishedCopies = nil; self.publishedDeletions = [:]
                self.channel.reconcile()
                WatchLibrary.shared.publish()
            }
        }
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
        // Called on WatchConnectivity's queue: keep the handlers nonisolated.
        session.sendMessage([PlaybackHandoff.requestKey: id], replyHandler: { @Sendable reply in
            let updates = PlaybackHandoff.decode(reply)
            Task { @MainActor in WatchLibrary.shared.applyPlayback(updates); request.finish() }
        }, errorHandler: { @Sendable _ in Task { @MainActor in request.finish() } })
    }

    @MainActor
    func publish(ids: [String], managed: [String]) {
        let copies = WatchLibrary.shared.episodes.map {
            WatchCopyReceipt(episodeID: $0.id, assetIdentity: $0.assetIdentity, selection: $0.selection, managed: $0.managed)
        }.sorted { $0.episodeID < $1.episodeID }
        if copies != publishedCopies {
            do { try channel.store.enqueueLibrary(copies); publishedCopies = copies }
            catch { WatchLibrary.shared.reportStorageFailure(error.localizedDescription) }
        }
        reportDeleted(Array(WatchLibrary.shared.deletions.keys))
        channel.flush()
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        var context = PlaybackHandoffStore.shared.message
        context[WatchDeliveryPacket.peerKey] = channel.store.installationID
        // V3 membership travels in acknowledged pages; retain the legacy hint
        // only while it leaves room under WCSession's application-context cap.
        if ((try? JSONEncoder().encode([ids, managed]).count) ?? Int.max) < 16_000 {
            context[WatchMessage.libraryKey] = ids; context[WatchMessage.managedKey] = managed
        }
        context[WatchMessage.publishedKey] = Date.now.timeIntervalSince1970
        try? WCSession.default.updateApplicationContext(context)
    }

    @MainActor
    func reportPlayback(id: String, position: Double, played: Bool) {
        let asset = WatchLibrary.shared.episode(id)?.assetIdentity
        guard let update = PlaybackHandoffStore.shared.record(id: id, position: position, played: played, asset: asset) else { return }
        _ = channel.enqueue(update, kind: "playback", key: "playback:\(id)")
        WatchLibrary.shared.publish()
        let session = WCSession.default
        if session.activationState == .activated, session.isReachable {
            session.sendMessage(PlaybackHandoffStore.shared.message, replyHandler: nil, errorHandler: nil)
        }
    }

    /// Episodes the person deleted here, so Up Next sync doesn't send them back.
    @MainActor
    func reportDeleted(_ ids: [String]) {
        for id in ids {
            guard let removal = WatchLibrary.shared.deletions[id], publishedDeletions[id] != removal else { continue }
            if channel.enqueue(removal, kind: "deleted", key: "deleted:\(id)") { publishedDeletions[id] = removal }
        }
    }

    @MainActor private func receive(_ packet: WatchDeliveryPacket) {
        channel.receive(packet) { record in
            let decoder = JSONDecoder()
            switch record.kind {
            case "playback": return WatchLibrary.shared.applyPlayback([try decoder.decode(PlaybackHandoff.self, from: record.payload)])
            case "remove": return WatchLibrary.shared.applyRemoval(try decoder.decode(WatchRemoval.self, from: record.payload))
            case "ads": return WatchLibrary.shared.updateAds([try decoder.decode(WatchAdCorrection.self, from: record.payload)],
                version: WatchFieldVersion(author: packet.sender, sequence: record.sequence))
            case "artwork":
                let update = try decoder.decode(WatchArtworkUpdate.self, from: record.payload)
                guard let episode = WatchLibrary.shared.episode(update.copy.episodeID), update.copy.matches(episode) else { return true }
                return WatchLibrary.shared.updateArtwork([episode.id: update.data], version: WatchFieldVersion(author: packet.sender, sequence: record.sequence))
            default: return false
            }
        }
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        deliver { self.channel.resume(); self.recoverIncoming() }
    }

    @MainActor private func adopt(_ delivery: WatchIncomingFiles.Delivery) {
        guard channel.store.acceptsFile(delivery.episode.metadataVersion) else {
            try? FileManager.default.removeItem(at: delivery.directory)
            return
        }
        if WatchLibrary.shared.add(delivery.episode, from: delivery.audio) {
            try? FileManager.default.removeItem(at: delivery.directory)
        }
    }

    @MainActor private func recoverIncoming() {
        for delivery in WatchIncomingFiles.shared.recover() { adopt(delivery) }
    }
}
