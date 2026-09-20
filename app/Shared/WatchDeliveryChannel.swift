#if canImport(WatchConnectivity)
import Foundation
import WatchConnectivity

@MainActor final class WatchDeliveryChannel {
    let store = WatchReconciliationStore()
    private var inFlight: Set<Int64> = []
    private var retry: Task<Void, Never>?
    var reportError: ((String) -> Void)?

    func enqueue(_ value: some Encodable, kind: String, key: String) -> Bool {
        do { try store.enqueue(value, kind: kind, key: key); flush(); return true }
        catch { reportError?(error.localizedDescription); return false }
    }

    func reconcile(peer: String? = nil) {
        do {
            try store.notePeer(peer)
            try store.enqueueAll(Array(PlaybackHandoffStore.shared.values.values))
            resume()
        } catch { reportError?(error.localizedDescription) }
    }

    func observePeer(_ peer: String?) {
        do { if try store.notePeer(peer) { reconcile() } }
        catch { reportError?(error.localizedDescription) }
    }

    func resume() {
        let session = WCSession.default
        inFlight = Set(session.outstandingUserInfoTransfers.flatMap {
            WatchDeliveryPacket.decode($0.userInfo)?.records.map(\.sequence) ?? []
        })
        flush()
    }

    func receive(_ packet: WatchDeliveryPacket, apply: (WatchDelivery) throws -> Bool) {
        do {
            if let ack = try store.receive(packet, apply: apply) { WCSession.default.transferUserInfo(ack.message) }
            inFlight.subtract(packet.acknowledged)
            flush()
        } catch { reportError?(error.localizedDescription) }
    }

    func flush() {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated, store.hasPeer else { return }
        // A bounded window leaves WCSession capacity for audio and other work.
        while inFlight.count < 128, let packet = store.packet(excluding: inFlight) {
            inFlight.formUnion(packet.records.map(\.sequence))
            WCSession.default.transferUserInfo(packet.message)
        }
        guard retry == nil, store.pendingCount > 0 else { return }
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled else { return }
            self.retry = nil
            self.resume()
        }
    }
}
#endif
