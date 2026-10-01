import Foundation

/// Last listening action, rather than furthest position: intentional rewinds and
/// replaying a completed episode must travel in both directions.
struct PlaybackHandoff: Codable, Equatable, Sendable {
    var episodeID: String
    var position: Double
    var played: Bool
    var assetIdentity: String?
    var updatedAt: Double
    var deviceID: String

    var isValid: Bool {
        !episodeID.isEmpty && !deviceID.isEmpty && position.isFinite && position >= 0
            && updatedAt.isFinite && updatedAt >= 0
    }

    func isNewer(than other: Self?) -> Bool {
        guard let other else { return true }
        if updatedAt != other.updatedAt { return updatedAt > other.updatedAt }
        return deviceID > other.deviceID
    }

    func matches(asset: String?) -> Bool {
        assetIdentity == nil || asset == nil || assetIdentity == asset
    }

    static let contextKey = "playbackV2"
    static let requestKey = "playbackHandoffRequest"

    static func decode(_ message: [String: Any]) -> [Self] {
        guard let data = message[contextKey] as? Data, data.count <= 60_000,
              let values = try? JSONDecoder().decode([Self].self, from: data),
              values.count <= 100 else { return [] }
        return values.filter(\.isValid)
    }
}

/// Durable before WCSession activation and while the other device is offline.
/// Application context coalesces updates instead of queuing minutes of old seeks.
@MainActor
final class PlaybackHandoffStore {
    static let shared = PlaybackHandoffStore()
    private let defaults: UserDefaults
    private let key = "playbackHandoffV2"
    private(set) var values: [String: PlaybackHandoff]
    private let deviceID: String

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let device = defaults.string(forKey: "playbackHandoffDeviceID") ?? UUID().uuidString
        deviceID = device
        defaults.set(device, forKey: "playbackHandoffDeviceID")
        values = defaults.data(forKey: key)
            .flatMap { try? JSONDecoder().decode([String: PlaybackHandoff].self, from: $0) } ?? [:]
        values = values.filter { $0.key == $0.value.episodeID && $0.value.isValid }
    }

    @discardableResult
    func record(id: String, position: Double, played: Bool, asset: String?, now: Date = .now) -> PlaybackHandoff? {
        guard !id.isEmpty, position.isFinite, position >= 0 else { return nil }
        let previous = values[id]
        if let previous, previous.deviceID == deviceID, previous.position == position,
           previous.played == played, previous.assetIdentity == asset { return nil }
        let value = PlaybackHandoff(episodeID: id, position: position, played: played,
            assetIdentity: asset, updatedAt: max(now.timeIntervalSince1970, (previous?.updatedAt ?? 0) + 0.001),
            deviceID: deviceID)
        guard value.isValid else { return nil }
        values[id] = value
        save()
        return value
    }

    func canAccept(_ value: PlaybackHandoff, asset: String?, activelyPlaying: Bool) -> Bool {
        value.isValid && !activelyPlaying && value.matches(asset: asset)
            && value.isNewer(than: values[value.episodeID])
    }

    @discardableResult
    func accept(_ value: PlaybackHandoff, asset: String?, activelyPlaying: Bool) -> Bool {
        guard canAccept(value, asset: asset, activelyPlaying: activelyPlaying) else { return false }
        values[value.episodeID] = value
        save()
        return true
    }

    var message: [String: Any] {
        // WCSession application context is bounded; each entry remains durable
        // locally and the newest listening actions get delivery priority.
        var latest = Array(values.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(100))
        while let data = try? JSONEncoder().encode(latest) {
            if data.count <= 40_000 { return [PlaybackHandoff.contextKey: data] }
            guard !latest.isEmpty else { break }
            latest.removeLast()
        }
        return [:]
    }

    private func save() {
        if let data = try? JSONEncoder().encode(values) { defaults.set(data, forKey: key) }
    }
}

/// A timeout and a late WCSession reply can race; playback may start only once.
@MainActor
/// Finished only on the main actor; it crosses WatchConnectivity's queue
/// unused, inside the handlers that hop back.
final class PlaybackHandoffRequest: @unchecked Sendable {
    private var completion: (() -> Void)?
    init(_ completion: @escaping () -> Void) { self.completion = completion }
    func finish() { let action = completion; completion = nil; action?() }
}

final class PlaybackHandoffReply: @unchecked Sendable {
    private let reply: ([String: Any]) -> Void
    init(_ reply: @escaping ([String: Any]) -> Void) { self.reply = reply }
    func send(_ value: [String: Any]) { reply(value) }
}
