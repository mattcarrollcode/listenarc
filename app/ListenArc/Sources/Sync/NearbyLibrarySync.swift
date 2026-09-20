import Foundation
import SwiftData
import Network
import Security
import LibraryTransferCore

struct LibraryPeer: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var secret: Data
    var deviceID: String?
    var name: String
    var expires: Date?
    var lastSync: Date?
    var invitedHere = false
    var invitation: String {
        "listenarc-pair://v1/\(id)#" + secret.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func invitation(_ text: String) throws -> Self {
        guard let url = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "listenarc-pair", url.host == "v1", let fragment = url.fragment,
              let id = UUID(uuidString: String(url.path.dropFirst())), fragment.count == 43,
              let data = Data(base64Encoded: fragment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="), data.count == 32 else {
            throw TransferError.invalid("Use the complete pairing code from the other device.")
        }
        return .init(id: id.uuidString, secret: data, name: "New device", expires: Date.now.addingTimeInterval(600))
    }
}

/// Secrets are device-only Keychain items, excluded from library archives and
/// iCloud backups. Removing a peer closes its listener and revokes its key.
enum LibraryPeerKeys {
    private static let service = "app.listenarc.library-peers.v1"
    @MainActor static func ensureInstallationIdentity(in context: ModelContext) throws {
        let query = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "installation"] as [CFString: Any]
        var lookup = query; lookup[kSecReturnData] = true; lookup[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TransferError.invalid("Unlock this device to open its sync identity (\(status)).") }
        let stored = (result as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        var marker = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LibraryInstallation")
        let matchesMarker = (try? Data(contentsOf: marker)) == Data(stored.utf8)
        let hasCounter = try context.fetch(FetchDescriptor<LibrarySyncReplica>(predicate: #Predicate { $0.key == stored })).first != nil
        let id: String
        if UUID(uuidString: stored) != nil, matchesMarker, hasCounter { id = stored }
        else {
            // A reinstall can leave Keychain intact while losing the database;
            // a device backup can restore an older counter. Neither may reuse
            // an author/counter pair. The marker is deliberately not backed up.
            id = UUID().uuidString
            let values = [kSecValueData: Data(id.utf8), kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as [CFString: Any]
            let saved: OSStatus
            if status == errSecItemNotFound { saved = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil) }
            else { saved = SecItemUpdate(query as CFDictionary, values as CFDictionary) }
            guard saved == errSecSuccess else { throw TransferError.invalid("Could not create this device’s sync identity (\(saved)).") }
            try save([])
        }
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(id.utf8).write(to: marker, options: .atomic)
        var resources = URLResourceValues(); resources.isExcludedFromBackup = true; try marker.setResourceValues(resources)
        // iOS device restores copy UserDefaults and the database. They must
        // never clone the author of a causal revision onto a second phone.
        UserDefaults.standard.set(id, forKey: "librarySyncInstallationID")
        UserDefaults.standard.set(id, forKey: "nearbyLibraryDeviceID")
    }
    static func load() throws -> [LibraryPeer] {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: "peers", kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne] as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else { throw TransferError.invalid("Unlock this device to access paired devices (\(status)).") }
        return try JSONDecoder().decode([LibraryPeer].self, from: data)
    }
    static func save(_ peers: [LibraryPeer]) throws {
        let query = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: "peers"] as [CFString: Any]
        let data = try TransferFiles.encoder().encode(peers)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var new = query; new[kSecValueData] = data; new[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(new as CFDictionary, nil)
            guard added == errSecSuccess else { throw TransferError.invalid("Could not save device pairing (\(added)).") }
        } else if status != errSecSuccess { throw TransferError.invalid("Could not update device pairing (\(status)).") }
    }
    static func newInvitation() throws -> LibraryPeer {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw TransferError.invalid("Could not create a pairing key.") }
        return .init(id: UUID().uuidString, secret: Data(bytes), name: "Waiting to pair", expires: Date.now.addingTimeInterval(600), invitedHere: true)
    }
}

/// The invitation supplies a full-entropy TLS PSK out of band. No secret or
/// library data appears in Bonjour. TLS 1.2 PSK is used through NWConnection;
/// it is intentionally not a short, guessable PIN or a custom cipher protocol.
@MainActor final class NearbyLibrarySync {
    static let serviceType = "_listenarc-sync._tcp"
    private let session: LibrarySyncSession
    private var listeners: [String: NWListener] = [:]
    private var browser: NWBrowser?
    private var endpoints: [String: NWEndpoint] = [:]
    private var connections: [String: LibraryPeerConnection] = [:]
    private var jobs: [String: Task<Void, Never>] = [:]
    private var joining = Set<String>()
    private(set) var peers: [LibraryPeer] = []
    var isBusy: Bool { !jobs.isEmpty }
    private var active = false
    private let deviceID: String
    var deviceName: String
    var allowsCellular = false
    var updated: (() -> Void)?
    var failed: ((Error) -> Void)?
    var completed: (() -> Void)?
    init(session: LibrarySyncSession, deviceName: String) {
        self.session = session; self.deviceName = deviceName
        let key = "nearbyLibraryDeviceID"
        deviceID = UserDefaults.standard.string(forKey: key) ?? UUID().uuidString
        UserDefaults.standard.set(deviceID, forKey: key)
    }

    func start() throws {
        guard !active else { return }
        peers = try LibraryPeerKeys.load().filter { $0.expires.map { $0 > .now } ?? true }
        try LibraryPeerKeys.save(peers)
        active = true
        for peer in peers {
            if peer.deviceID == nil, !peer.invitedHere { joining.insert(peer.id) }
            else { try listen(peer) }
        }
        let parameters = NWParameters.tcp; parameters.includePeerToPeer = true
        if !allowsCellular { parameters.prohibitedInterfaceTypes = [.cellular] }
        let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = results.map(\.endpoint)
            Task { @MainActor in
                guard let self, self.active else { return }
                self.endpoints = Dictionary(found.compactMap { endpoint in
                    if case .service(let name, _, _, _) = endpoint, name.count == 53,
                       !name.hasSuffix(String(self.deviceID.prefix(16))) { return (String(name.prefix(36)), endpoint) }; return nil
                }, uniquingKeysWith: { first, _ in first })
                self.synchronize()
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { Task { @MainActor in self?.failed?(error) } }
        }
        self.browser = browser; browser.start(queue: .global(qos: .utility)); updated?()
    }
    func stop() {
        active = false; browser?.cancel(); browser = nil; endpoints = [:]
        for listener in listeners.values { listener.cancel() }; listeners = [:]
        for job in jobs.values { job.cancel() }; jobs = [:]
        for connection in connections.values { connection.cancel() }; connections = [:]
    }
    func invite() throws -> LibraryPeer {
        guard active else { throw TransferError.invalid("Enable nearby sync first.") }
        guard peers.count < 16 else { throw TransferError.invalid("Remove an old paired device before adding another.") }
        let peer = try LibraryPeerKeys.newInvitation()
        peers.append(peer); try LibraryPeerKeys.save(peers); try listen(peer); updated?()
        return peer
    }
    func join(_ code: String) throws {
        guard active else { throw TransferError.invalid("Enable nearby sync first.") }
        let peer = try LibraryPeer.invitation(code)
        guard !peers.contains(where: { $0.id == peer.id }), peers.count < 16 else { throw TransferError.invalid("That device is already paired, or the paired-device limit was reached.") }
        peers.append(peer); joining.insert(peer.id)
        try LibraryPeerKeys.save(peers)
        // The joining side does not advertise the invitation until it has
        // connected once. This avoids simultaneously connecting to ourselves.
        synchronize(); updated?()
    }
    func forget(_ id: String) throws {
        jobs.removeValue(forKey: id)?.cancel(); connections.removeValue(forKey: id)?.cancel()
        listeners.removeValue(forKey: id)?.cancel(); joining.remove(id)
        peers.removeAll { $0.id == id }; try LibraryPeerKeys.save(peers); updated?()
    }
    func synchronize() {
        guard active else { return }
        for peer in peers {
            if let expiry = peer.expires, expiry < .now { try? forget(peer.id); continue }
            guard jobs[peer.id] == nil, let endpoint = endpoints[peer.id] else { continue }
            // After pairing, one deterministic device initiates each session.
            guard joining.contains(peer.id) || peer.deviceID.map({ deviceID < $0 }) == true else { continue }
            let connection = LibraryPeerConnection(NWConnection(to: endpoint, using: Self.parameters(peer, allowsCellular: allowsCellular)))
            run(connection, peer: peer, initiator: true)
        }
    }
    private func listen(_ peer: LibraryPeer) throws {
        guard listeners[peer.id] == nil else { return }
        let listener = try NWListener(using: Self.parameters(peer, allowsCellular: allowsCellular))
        listener.service = .init(name: peer.id + "_" + String(deviceID.prefix(16)), type: Self.serviceType)
        listener.newConnectionHandler = { [weak self] raw in
            Task { @MainActor in
                guard let self, self.active, self.jobs[peer.id] == nil,
                      let current = self.peers.first(where: { $0.id == peer.id }), current.expires.map({ $0 > .now }) ?? true else { raw.cancel(); return }
                self.run(LibraryPeerConnection(raw), peer: current, initiator: false)
            }
        }
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state { Task { @MainActor in self?.failed?(error) } }
        }
        listeners[peer.id] = listener; listener.start(queue: .global(qos: .utility))
    }
    static func parameters(_ peer: LibraryPeer, allowsCellular: Bool) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let key = peer.secret.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(peer.id.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, key as __DispatchData, identity as __DispatchData)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: TLS_PSK_WITH_AES_128_GCM_SHA256)!)
        let parameters = NWParameters(tls: tls, tcp: .init()); parameters.includePeerToPeer = true
        if !allowsCellular { parameters.prohibitedInterfaceTypes = [.cellular] }
        return parameters
    }
    private func run(_ connection: LibraryPeerConnection, peer: LibraryPeer, initiator: Bool) {
        connections[peer.id] = connection
        jobs[peer.id] = Task { [weak self] in
            guard let self else { return }
            defer { connection.cancel(); connections[peer.id] = nil; jobs[peer.id] = nil; updated?() }
            do {
                try await connection.start()
                try await connection.send(.init(kind: "hello", deviceID: deviceID, name: deviceName))
                let hello = try await connection.packet()
                guard hello.kind == "hello", let remoteID = hello.deviceID, UUID(uuidString: remoteID) != nil, remoteID != deviceID,
                      peer.deviceID == nil || peer.deviceID == remoteID,
                      peer.expires.map({ $0 > .now }) ?? true,
                      let index = peers.firstIndex(where: { $0.id == peer.id }) else { throw TransferError.invalid("The paired device identity changed. Pair it again.") }
                peers[index].deviceID = remoteID; peers[index].name = String((hello.name ?? "Device").prefix(80)); peers[index].expires = nil
                try LibraryPeerKeys.save(peers); joining.remove(peer.id); try listen(peers[index]); updated?()
                if initiator {
                    try await pull(connection)
                    try await connection.send(.init(kind: "turn"))
                    try await serve(connection, terminator: "done")
                } else {
                    try await serve(connection, terminator: "turn")
                    try await pull(connection)
                    try await connection.send(.init(kind: "done"))
                }
                if let index = peers.firstIndex(where: { $0.id == peer.id }) { peers[index].lastSync = .now; try LibraryPeerKeys.save(peers) }
                completed?()
            } catch is CancellationError { }
            catch { if active { failed?(error) } }
        }
    }
    func pull(_ connection: LibraryPeerConnection) async throws {
        var cursor = ""
        while true {
            try Task.checkCancellation()
            try await connection.send(.init(kind: "inventory", cursor: cursor))
            let reply = try await connection.packet()
            guard reply.kind == "inventory", let items = reply.inventory, items.count <= 64,
                  items.map(\.key) == items.map(\.key).sorted(), Set(items.map(\.key)).count == items.count,
                  items.allSatisfy({ $0.key > cursor }) else { throw TransferError.invalid("invalid nearby inventory page") }
            if items.isEmpty { break }
            for item in items {
                if try session.differs(item) {
                    try await connection.send(.init(kind: "field", key: item.key))
                    let response = try await connection.packet()
                    guard response.kind == "field" else { throw TransferError.invalid("invalid nearby field response") }
                    if let payload = response.payload {
                        try payload.validate()
                        if let content = payload.content { try await fetch(content, over: connection) }
                        let received = try await session.receive(payload, key: item.key)
                        try await connection.send(.init(kind: "ack", inventory: [.init(key: received.key, revision: received.revision)]))
                    }
                }
            }
            cursor = items.last!.key
        }
        try await session.metadataReceived?()
        for content in try session.contents() { try await fetch(content, over: connection, optional: true) }
    }
    private func fetch(_ content: LibrarySyncContent, over connection: LibraryPeerConnection, optional: Bool = false) async throws {
        for chunk in try await session.files.missing(content) {
            try await connection.send(.init(kind: "chunk", chunk: chunk))
            let data = try await connection.chunk()
            if data == nil, optional { continue }
            guard let data else { throw TransferError.invalid("The other device no longer has a required library chunk.") }
            try await session.files.accept(data, chunk: chunk); session.transferred?(Int64(data.count))
        }
    }
    func serve(_ connection: LibraryPeerConnection, terminator: String) async throws {
        while true {
            try Task.checkCancellation()
            let packet = try await connection.packet()
            if packet.kind == terminator { return }
            switch packet.kind {
            case "inventory":
                guard let cursor = packet.cursor, cursor.isEmpty || LibraryManifest.validDigest(cursor) else { throw TransferError.invalid("invalid cursor") }
                try await connection.send(.init(kind: "inventory", inventory: session.inventory(after: cursor)))
            case "field":
                guard let key = packet.key, LibraryManifest.validDigest(key) else { throw TransferError.invalid("invalid record request") }
                try await connection.send(.init(kind: "field", payload: session.payload(key)))
            case "chunk":
                guard let chunk = packet.chunk, LibraryManifest.validDigest(chunk.sha256), (1...TransferFiles.chunkSize).contains(chunk.byteCount) else { throw TransferError.invalid("invalid chunk request") }
                if try await session.files.contains(chunk) {
                    try await connection.sendChunk(session.files.read(chunk)); session.transferred?(Int64(chunk.byteCount))
                } else { try await connection.send(.init(kind: "missing")) }
            case "ack":
                guard let item = packet.inventory?.first, packet.inventory?.count == 1 else { throw TransferError.invalid("invalid receipt") }
                try session.acknowledge(item)
            default: throw TransferError.invalid("unsupported nearby sync message")
            }
        }
    }
}

struct LibraryPeerPacket: Codable, Sendable {
    var version = 1
    var kind: String
    var deviceID: String?
    var name: String?
    var cursor: String?
    var key: String?
    var inventory: [LibrarySyncInventory]?
    var payload: LibrarySyncPayload?
    var chunk: AudioChunk?
}

/// One sequential reader and writer per connection, with bounded frames,
/// cancellation and inactivity deadlines. No entire-library buffer is held.
actor LibraryPeerConnection {
    nonisolated let connection: NWConnection
    private let timeoutSeconds: Int
    private var readyTask: Task<Void, Error>?
    init(_ connection: NWConnection, timeoutSeconds: Int = 60) { self.connection = connection; self.timeoutSeconds = timeoutSeconds }
    nonisolated func cancel() { connection.cancel() }
    func start() async throws {
        if let readyTask { return try await readyTask.value }
        let readyTask = Task { try await waitForReady() }
        self.readyTask = readyTask
        try await withTaskCancellationHandler { try await readyTask.value } onCancel: { self.cancel() }
    }
    private func waitForReady() async throws {
        try await timed {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let ready = PeerReady(continuation)
                self.connection.stateUpdateHandler = { state in
                    switch state { case .ready: ready.finish(.success(())); case .failed(let error): ready.finish(.failure(error)); case .cancelled: ready.finish(.failure(CancellationError())); default: break }
                }
                self.connection.start(queue: .global(qos: .utility))
            }
        }
    }
    func send(_ packet: LibraryPeerPacket) async throws {
        let data = try TransferFiles.encoder().encode(packet)
        guard data.count <= 512 * 1024 else { throw TransferError.invalid("nearby control packet too large") }
        try await frame(Data([0]) + data)
    }
    func sendChunk(_ data: Data) async throws { try await frame(Data([1]) + data) }
    func packet() async throws -> LibraryPeerPacket {
        let data = try await receiveFrame()
        guard data.first == 0, data.count <= 512 * 1024 + 1 else { throw TransferError.invalid("expected nearby control packet") }
        let packet = try JSONDecoder().decode(LibraryPeerPacket.self, from: data.dropFirst())
        guard packet.version == 1 else { throw TransferError.invalid("Update ListenArc on both devices to sync.") }
        return packet
    }
    func chunk() async throws -> Data? {
        let data = try await receiveFrame()
        if data.first == 1 { return Data(data.dropFirst()) }
        guard data.first == 0, data.count <= 512 * 1024 + 1,
              try JSONDecoder().decode(LibraryPeerPacket.self, from: data.dropFirst()).kind == "missing" else { throw TransferError.invalid("invalid nearby chunk response") }
        return nil
    }
    private func frame(_ data: Data) async throws {
        guard (1...TransferFiles.chunkSize + 1).contains(data.count) else { throw TransferError.invalid("invalid nearby frame size") }
        var length = UInt32(data.count).bigEndian
        let bytes = withUnsafeBytes(of: &length) { Data($0) } + data
        try await timed {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.connection.send(content: bytes, completion: .contentProcessed { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                })
            }
        }
    }
    private func receiveFrame() async throws -> Data {
        let header = try await read(4)
        let count = header.reduce(0) { ($0 << 8) | Int($1) }
        guard (1...TransferFiles.chunkSize + 1).contains(count) else { throw TransferError.invalid("invalid nearby frame length") }
        return try await read(count)
    }
    private func read(_ count: Int) async throws -> Data {
        var result = Data()
        while result.count < count {
            let remaining = count - result.count
            let bytes: Data = try await timed {
                try await withCheckedThrowingContinuation { continuation in
                    self.connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, complete, error in
                        if let error { continuation.resume(throwing: error) }
                        else if let data, !data.isEmpty { continuation.resume(returning: data) }
                        else { continuation.resume(throwing: complete ? TransferError.invalid("The other device disconnected.") : TransferError.invalid("Empty nearby response.")) }
                    }
                }
            }
            result.append(bytes)
        }
        return result
    }
    private func timed<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let timeout = DispatchWorkItem { [connection] in connection.cancel() }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(timeoutSeconds), execute: timeout)
        defer { timeout.cancel() }
        return try await withTaskCancellationHandler(operation: operation, onCancel: { self.cancel() })
    }
}

private final class PeerReady: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }
    func finish(_ result: Result<Void, Error>) {
        lock.lock(); let callback = continuation; continuation = nil; lock.unlock()
        callback?.resume(with: result)
    }
}
