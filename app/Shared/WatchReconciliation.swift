import Foundation

struct WatchFieldVersion: Codable, Equatable, Sendable {
    var author: String
    var sequence: Int64
    var isValid: Bool { UUID(uuidString: author) != nil && sequence > 0 }
    func isNewer(than other: Self?) -> Bool {
        guard let other, other.author == author else { return true }
        return sequence > other.sequence
    }
}

/// An explicit selection is a generation. Retrying its file transfer cannot
/// resurrect a copy deleted on Watch; selecting it again creates a new one.
struct WatchRemoval: Codable, Equatable, Sendable {
    var episodeID: String
    var assetIdentity: String?
    var selection: Double?
    func matches(_ episode: WatchEpisode) -> Bool {
        episodeID == episode.id && assetIdentity == episode.assetIdentity && selection == episode.selection
    }
}

struct WatchCopyReceipt: Codable, Equatable, Sendable {
    var episodeID: String
    var assetIdentity: String?
    var selection: Double?
    var managed: Bool
}

struct WatchLibraryPage: Codable, Sendable {
    var revision: Int64
    var index: Int
    var count: Int
    var copies: [WatchCopyReceipt]
}

struct WatchArtworkUpdate: Codable, Sendable {
    var copy: WatchRemoval
    var data: Data
}

struct WatchDelivery: Codable, Equatable, Sendable {
    var sequence: Int64
    var key: String
    var kind: String
    var payload: Data
}

struct WatchDeliveryPacket: Codable, Sendable {
    static let key = "watchReconciliationV3"
    static let peerKey = "watchInstallationV3"
    static let requestKey = "watchReconcileRequestV3"
    var version = 3
    var sender: String
    var recipient: String?
    var records: [WatchDelivery] = []
    var acknowledged: [Int64] = []
    var message: [String: Any] { [Self.key: (try? JSONEncoder().encode(self)) ?? Data()] }
    static func decode(_ message: [String: Any]) -> Self? {
        guard let data = message[key] as? Data, data.count <= 60_000,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              value.version == 3, UUID(uuidString: value.sender) != nil,
              value.records.count <= 32, value.acknowledged.count <= 32,
              value.records.allSatisfy({ $0.sequence > 0 && !$0.key.isEmpty && $0.key.utf8.count <= 2048 && $0.payload.count <= 40_000 }),
              Set(value.records.map(\.sequence)).count == value.records.count else { return nil }
        return value
    }
}

/// Application context is a fast hint, not a log. This bounded delivery window
/// drains the complete durable outbox, including episode 101 and beyond. An
/// acknowledgment is issued only after the caller has committed its state.
@MainActor final class WatchReconciliationStore {
    private struct State: Codable {
        var installation = UUID().uuidString
        var peer: String?
        var counter: Int64 = 0
        var pending: [String: WatchDelivery] = [:]
        var received: [String: Int64] = [:]
        var libraryRevision: Int64 = 0
        var libraryPages: [Int: WatchLibraryPage] = [:]
        var libraryPublished: Int64 = 0
    }
    private let url: URL
    private var state: State
    private(set) var error: String?
    var installationID: String { state.installation }
    var pendingCount: Int { state.pending.count }
    var hasPeer: Bool { state.peer != nil }
    var nextSequence: Int64 { state.counter + 1 }
    func acceptsFile(_ version: WatchFieldVersion?) -> Bool {
        guard let version else { return state.peer == nil }
        return version.isValid && (state.peer == nil || state.peer == version.author)
    }

    func reserveSequence() throws -> Int64 {
        guard state.counter < Int64.max - 1 else { throw CocoaError(.coderInvalidValue) }
        var next = state; next.counter += 1
        try commit(next)
        return next.counter
    }

    init(url: URL = URL.applicationSupportDirectory.appending(path: "WatchReconciliation/state.json")) {
        self.url = url
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                state = try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
            } else { state = State() }
        } catch { state = State(); self.error = error.localizedDescription }
    }

    @discardableResult func notePeer(_ peer: String?) throws -> Bool {
        guard let peer, UUID(uuidString: peer) != nil, peer != state.peer else { return false }
        var next = state; next.peer = peer; next.received = [:]
        next.libraryPages = [:]; next.libraryRevision = 0; next.libraryPublished = 0
        try commit(next)
        return true
    }

    func enqueue(_ value: some Encodable, kind: String, key: String) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let payload = try encoder.encode(value)
        try enqueueEncoded([(kind, key, payload)])
    }

    func enqueueAll(_ updates: [PlaybackHandoff]) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try enqueueEncoded(updates.filter(\.isValid).map { ("playback", "playback:\($0.episodeID)", try encoder.encode($0)) })
    }

    func enqueueLibrary(_ copies: [WatchCopyReceipt]) throws {
        let revision = nextSequence
        let count = max(1, (copies.count + 49) / 50)
        guard count <= 2000 else { throw CocoaError(.coderInvalidValue) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try enqueueEncoded(try (0..<count).map { index in
            let page = WatchLibraryPage(revision: revision, index: index, count: count,
                copies: Array(copies.dropFirst(index * 50).prefix(50)))
            return ("library", "library:\(index)", try encoder.encode(page))
        })
    }

    private func enqueueEncoded(_ entries: [(String, String, Data)]) throws {
        var next = state
        for (kind, key, payload) in entries {
            guard payload.count <= 40_000, !key.isEmpty, key.utf8.count <= 2048 else { throw CocoaError(.fileWriteInapplicableStringEncoding) }
            if let previous = next.pending[key], previous.kind == kind, previous.payload == payload { continue }
            guard next.counter < Int64.max - 1 else { throw CocoaError(.coderInvalidValue) }
            next.counter += 1
            next.pending[key] = WatchDelivery(sequence: next.counter, key: key, kind: kind, payload: payload)
        }
        try commit(next)
    }

    func receiveLibrary(_ page: WatchLibraryPage, apply: ([WatchCopyReceipt]) -> Bool) throws -> Bool {
        guard page.revision > 0, (1...2000).contains(page.count), (0..<page.count).contains(page.index),
              page.copies.count <= 50 else { return false }
        if page.revision <= state.libraryPublished || page.revision < state.libraryRevision { return true }
        var pages = page.revision == state.libraryRevision ? state.libraryPages : [:]
        guard pages.values.allSatisfy({ $0.count == page.count }) else { return false }
        pages[page.index] = page
        let complete = pages.count == page.count
        if complete {
            let copies = (0..<page.count).flatMap { pages[$0]?.copies ?? [] }
            guard Set(copies.map(\.episodeID)).count == copies.count else { return false }
            guard apply(copies) else { return false }
        }
        var next = state
        next.libraryRevision = page.revision
        next.libraryPages = complete ? [:] : pages
        if complete { next.libraryPublished = page.revision }
        try commit(next)
        return true
    }

    func packet(excluding inFlight: Set<Int64> = []) -> WatchDeliveryPacket? {
        var packet = WatchDeliveryPacket(sender: state.installation, recipient: state.peer)
        for record in state.pending.values.sorted(by: { $0.sequence < $1.sequence }) where !inFlight.contains(record.sequence) {
            var candidate = packet; candidate.records.append(record)
            guard candidate.records.count <= 32,
                  let data = try? JSONEncoder().encode(candidate), data.count <= 60_000 else { break }
            packet = candidate
        }
        return packet.records.isEmpty ? nil : packet
    }

    /// Returns acknowledgment for committed or superseded records. A failed
    /// apply remains pending at the sender. Duplicates never repeat a mutation.
    func receive(_ packet: WatchDeliveryPacket, apply: (WatchDelivery) throws -> Bool) throws -> WatchDeliveryPacket? {
        guard packet.recipient == nil || packet.recipient == state.installation,
              state.peer == nil || packet.sender == state.peer else { return nil }
        var highWater = state.received
        var received: [Int64] = []
        for record in packet.records.sorted(by: { $0.sequence < $1.sequence }) {
            if try record.sequence <= (highWater[record.key] ?? 0) || apply(record) {
                highWater[record.key] = max(highWater[record.key] ?? 0, record.sequence)
                received.append(record.sequence)
            }
        }
        // Applying an update can publish a library receipt and enqueue new
        // outbound work. Preserve those mutations made during the callback.
        var next = state
        let ack = Set(packet.acknowledged)
        next.pending = next.pending.filter { !ack.contains($0.value.sequence) }
        next.received.merge(highWater, uniquingKeysWith: max)
        try commit(next)
        guard !received.isEmpty else { return nil }
        return WatchDeliveryPacket(sender: state.installation, recipient: packet.sender, acknowledged: received)
    }

    private func commit(_ next: State) throws {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: url, options: .atomic)
            state = next; error = nil
        } catch { self.error = error.localizedDescription; throw error }
    }
}
