import Foundation
import CloudKit
import LibraryTransferCore

/// CKSyncEngine owns metadata change tokens, subscriptions and scheduling.
/// Immutable chunks use a separate zone, fetched only when referenced. This
/// keeps a metadata-only device from downloading every CKAsset in the account.
@MainActor final class CloudLibrarySync: CKSyncEngineDelegate {
    /// From Info.plist (ListenArcCloudContainer); see app/Config/ListenArc.xcconfig.
    static let containerIdentifier = Bundle.main.object(forInfoDictionaryKey: "ListenArcCloudContainer") as? String ?? ""
    static let metadataZone = CKRecordZone.ID(zoneName: "ListenArcLibrary-v1")
    static let contentZone = CKRecordZone.ID(zoneName: "ListenArcContent-v1")
    private let container = CKContainer(identifier: containerIdentifier)
    private var database: CKDatabase { container.privateCloudDatabase }
    private let session: LibrarySyncSession
    private var engine: CKSyncEngine?
    private var account = ""
    private var valid = true
    private var deliveryError: Error?
    var allowsCellular = false
    var networkAllowed: () -> Bool = { false }
    var failed: ((Error) -> Void)?
    var accountChanged: (() -> Void)?
    init(session: LibrarySyncSession) { self.session = session }

    private struct Envelope: Codable {
        var payload: LibrarySyncPayload
        var revision: String
    }
    private func scoped(_ key: String) -> String { "cloud:\(account):\(key)" }

    func start(acceptAccount: Bool) async throws {
        let previous = engine; engine = nil
        await previous?.cancelOperations(); valid = true
        guard try await container.accountStatus() == .available else { throw TransferError.invalid("Sign in to iCloud in Settings before enabling iCloud sync.") }
        let user = try await container.userRecordID()
        let identity = TransferFiles.digest(Data(user.recordName.utf8))
        if let previous = try session.data("cloud-approved-account"), previous != Data(identity.utf8), !acceptAccount {
            throw TransferError.invalid("The iCloud account changed. Enable iCloud sync again to choose whether to merge this library with the new account.")
        }
        account = identity
        if acceptAccount { try session.save(Data(identity.utf8), key: "cloud-approved-account") }
        let serialization = try session.data(scoped("engine")).map { try JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        var configuration = CKSyncEngine.Configuration(database: database, stateSerialization: serialization, delegate: self)
        configuration.automaticallySync = true
        configuration.subscriptionID = "ListenArcLibrary-v1"
        engine = CKSyncEngine(configuration)
        // Staged payloads are durable even if the process died before the
        // engine emitted its next serialization event.
        for (key, _) in try session.entries(prefix: scoped("out:")) {
            let name = String(key.suffix(64))
            guard LibraryManifest.validDigest(name) else { throw TransferError.invalid("damaged CloudKit outbox") }
            engine?.state.add(pendingRecordZoneChanges: [.saveRecord(.init(recordName: name, zoneID: Self.metadataZone))])
        }
        // Do not silently recreate a previously used, externally deleted zone.
        // That would upload an old device's library after a cloud reset.
        if try session.data(scoped("initialized")) == nil {
            let zones = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.metadataZone), CKRecordZone(zoneID: Self.contentZone)], deleting: [])
            for result in zones.saveResults.values { _ = try result.get() }
            try session.save(Data([1]), key: scoped("initialized"))
        }
    }

    func resetCheckpoint() throws {
        for (key, _) in try session.entries(prefix: scoped("")) where !key.hasPrefix(scoped("inbox:")) {
            try session.save(nil, key: key)
        }
    }

    func stop() async {
        valid = false
        let old = engine; engine = nil
        await old?.cancelOperations()
    }

    func synchronize() async throws {
        guard valid, let engine else { throw deliveryError ?? TransferError.invalid("Reconnect iCloud sync to retry this connection.") }
        guard networkAllowed() else { throw TransferError.invalid("Waiting for an allowed network.") }
        deliveryError = nil
        try await cancellable(engine) { try await engine.fetchChanges(.init(scope: .zoneIDs([Self.metadataZone]), operationGroup: self.group())) }
        try check()
        try await drainInbox()
        try await session.metadataReceived?()
        try await stageOutgoing()
        try await cancellable(engine) { try await engine.sendChanges(.init(scope: .zoneIDs([Self.metadataZone]), operationGroup: self.group())) }
        try check()
        // A server conflict is first durably received, then merged and retried.
        // Bound one pass; remaining work is retried by the coordinator.
        if try !session.entries(prefix: scoped("inbox:")).isEmpty {
            try await drainInbox(); try await stageOutgoing()
            try await cancellable(engine) { try await engine.sendChanges(.init(scope: .zoneIDs([Self.metadataZone]), operationGroup: self.group())) }
        }
        try check()
        for content in try session.contents() {
            for chunk in try await session.files.missing(content) {
                do { try await download(chunk) }
                catch let error as CKError where error.code == .unknownItem {
                    // The source may have shared metadata without downloads.
                    // Keep this manifest pending while other files make progress.
                    continue
                }
            }
        }
    }

    private func cancellable(_ engine: CKSyncEngine, _ operation: () async throws -> Void) async throws {
        try await withTaskCancellationHandler(operation: operation, onCancel: { Task { await engine.cancelOperations() } })
    }

    private func check() throws {
        try Task.checkCancellation()
        guard valid, networkAllowed() else { throw CancellationError() }
        if let deliveryError { throw deliveryError }
    }
    private func group() -> CKOperationGroup {
        let group = CKOperationGroup(); group.defaultConfiguration.allowsCellularAccess = allowsCellular
        return group
    }
    private func configured(_ operation: CKOperation) {
        operation.configuration.allowsCellularAccess = allowsCellular
        operation.configuration.timeoutIntervalForRequest = 60
        operation.configuration.timeoutIntervalForResource = 180
    }

    func nextFetchChangesOptions(_ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.FetchChangesOptions {
        .init(scope: .zoneIDs(valid && networkAllowed() ? [Self.metadataZone] : []), operationGroup: group())
    }
    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard valid, engine === syncEngine, networkAllowed() else { return nil }
        do {
            var records: [CKRecord] = []
            for change in syncEngine.state.pendingRecordZoneChanges where context.options.scope.contains(change) {
                guard case .saveRecord(let id) = change, id.zoneID == Self.metadataZone else { continue }
                guard let data = try session.data(scoped("out:\(id.recordName)")) else {
                    syncEngine.state.remove(pendingRecordZoneChanges: [change]); continue
                }
                let record: CKRecord
                if let system = try session.data(scoped("system:\(id.recordName)")) {
                    let decoder = try NSKeyedUnarchiver(forReadingFrom: system); decoder.requiresSecureCoding = true
                    guard let restored = CKRecord(coder: decoder), restored.recordID == id else { throw TransferError.invalid("damaged CloudKit record metadata") }
                    decoder.finishDecoding(); record = restored
                } else { record = CKRecord(recordType: "LASyncField", recordID: id) }
                record["payload"] = data as CKRecordValue
                records.append(record)
                if records.count == 20 { break }
            }
            return records.isEmpty ? nil : .init(recordsToSave: records, recordIDsToDelete: [], atomicByZone: false)
        } catch { fail(error); return nil }
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard valid, engine === syncEngine else { return }
        do {
            switch event {
            case .stateUpdate(let update):
                // An intake failure invalidates this engine before it can
                // persist an advanced token. The last durable token replays.
                try session.save(TransferFiles.encoder().encode(update.stateSerialization), key: scoped("engine"))
            case .accountChange(let change):
                switch change.changeType {
                case .signIn(let user) where TransferFiles.digest(Data(user.recordName.utf8)) == account: break
                default: valid = false; accountChanged?()
                }
            case .fetchedRecordZoneChanges(let changes):
                for modification in changes.modifications { try intake(modification.record) }
                if changes.deletions.contains(where: { $0.recordID.zoneID == Self.metadataZone }) {
                    throw TransferError.invalid("Shared iCloud records were removed outside ListenArc. Sync is paused to preserve the local library.")
                }
                if !changes.modifications.isEmpty { session.changed?() }
            case .sentRecordZoneChanges(let changes):
                for record in changes.savedRecords {
                    try saveSystem(record)
                    guard let bytes = record["payload"] as? Data else { continue }
                    let sent = try JSONDecoder().decode(Envelope.self, from: bytes)
                    try session.save(Data(sent.revision.utf8), key: scoped("ack:\(record.recordID.recordName)"))
                    try session.acknowledge(.init(key: record.recordID.recordName, revision: sent.revision))
                    if try session.data(scoped("out:\(record.recordID.recordName)")) == bytes {
                        try session.save(nil, key: scoped("out:\(record.recordID.recordName)"))
                    } else { syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(record.recordID)]) }
                }
                for failure in changes.failedRecordSaves {
                    if failure.error.code == .serverRecordChanged, let server = failure.error.serverRecord {
                        try intake(server)
                        syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(failure.record.recordID)])
                        session.changed?()
                    } else if failure.error.code == .unknownItem {
                        try session.save(nil, key: scoped("system:\(failure.record.recordID.recordName)"))
                        syncEngine.state.add(pendingRecordZoneChanges: [.saveRecord(failure.record.recordID)])
                    } else { deliveryError = failure.error; failed?(failure.error) }
                }
            case .didFetchRecordZoneChanges(let result):
                if let error = result.error { deliveryError = error; failed?(error) }
            case .fetchedDatabaseChanges(let changes):
                if changes.deletions.contains(where: { $0.zoneID == Self.metadataZone || $0.zoneID == Self.contentZone }) {
                    throw TransferError.invalid("The ListenArc iCloud library was removed. Reconnect iCloud from sync settings to upload this library again.")
                }
            case .sentDatabaseChanges(let changes):
                if let error = changes.failedZoneSaves.first?.error { deliveryError = error; failed?(error) }
            default: break
            }
        } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        valid = false; deliveryError = error; failed?(error)
        // Do not await cancellation inside an engine delegate callback.
        Task { await engine?.cancelOperations() }
    }
    private func saveSystem(_ record: CKRecord) throws {
        let coder = NSKeyedArchiver(requiringSecureCoding: true); record.encodeSystemFields(with: coder); coder.finishEncoding()
        try session.save(coder.encodedData, key: scoped("system:\(record.recordID.recordName)"))
    }
    private func intake(_ record: CKRecord) throws {
        guard record.recordID.zoneID == Self.metadataZone else { return }
        guard record.recordType == "LASyncField", LibraryManifest.validDigest(record.recordID.recordName),
              let data = record["payload"] as? Data, data.count <= 512 * 1024 else { throw TransferError.invalid("unknown CloudKit library record") }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        try envelope.payload.validate()
        guard LibraryManifest.validDigest(envelope.revision) else { throw TransferError.invalid("invalid CloudKit revision") }
        try session.save(data, key: scoped("inbox:\(record.recordID.recordName)"))
        try saveSystem(record)
    }
    private func drainInbox() async throws {
        for (key, bytes) in try session.entries(prefix: scoped("inbox:")) {
            try check()
            let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
            if let content = envelope.payload.content {
                for chunk in try await session.files.missing(content) { try await download(chunk) }
            }
            let recordKey = String(key.suffix(64))
            _ = try await session.receive(envelope.payload, key: recordKey, revision: envelope.revision)
            try session.save(Data(envelope.revision.utf8), key: scoped("ack:\(recordKey)"))
            // Another engine event can arrive while fetching chunks. Only
            // remove the exact inbox revision that this operation consumed.
            if try session.data(key) == bytes { try session.save(nil, key: key) }
        }
    }

    private func stageOutgoing() async throws {
        // Publish available downloads before their manifests. A retained
        // manifest may refer to a file only another device still possesses.
        for content in try session.contents() {
            for chunk in content.chunks { try await upload(chunk, ifAvailable: true) }
        }
        let fullScan = try session.data(scoped("baseline-staged")) == nil
        var cursor = ""
        while true {
            try check()
            let records = try fullScan ? LibrarySyncStore.records(in: session.context, after: cursor) : LibrarySyncStore.outgoing(in: session.context, after: cursor)
            guard !records.isEmpty else {
                if fullScan { try session.save(Data([1]), key: scoped("baseline-staged")) }
                return
            }
            for record in records {
                if try session.data(scoped("ack:\(record.key)")) == Data(record.revision.utf8) {
                    try session.acknowledge(.init(key: record.key, revision: record.revision)); continue
                }
                let payload = try await session.files.payload(TransferFiles.encoder().encode(record))
                for chunk in payload.content?.chunks ?? [] { try await upload(chunk) }
                let envelope = Envelope(payload: payload, revision: record.revision)
                try session.save(TransferFiles.encoder().encode(envelope), key: scoped("out:\(record.key)"))
                engine?.state.add(pendingRecordZoneChanges: [.saveRecord(.init(recordName: record.key, zoneID: Self.metadataZone))])
            }
            cursor = records.last!.key; await Task.yield()
        }
    }
    private func upload(_ chunk: AudioChunk, ifAvailable: Bool = false) async throws {
        try check()
        let receipt = scoped("chunk:\(chunk.sha256)")
        if try session.data(receipt) != nil { return }
        if ifAvailable, try await !session.files.contains(chunk) { return }
        // Verify immediately before handing the immutable file to CloudKit.
        _ = try await session.files.read(chunk)
        let record = CKRecord(recordType: "LASyncChunk", recordID: .init(recordName: chunk.sha256, zoneID: Self.contentZone))
        record["bytes"] = CKAsset(fileURL: try session.files.chunkURL(chunk.sha256))
        record["size"] = NSNumber(value: chunk.byteCount)
        let operation = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: [])
        operation.savePolicy = .allKeys; operation.isAtomic = true; configured(operation)
        let _: CKRecord = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = CloudRecordResult(continuation)
                operation.perRecordSaveBlock = { _, record in result.record(record) }
                operation.modifyRecordsResultBlock = { value in result.finish(value) }
                database.add(operation)
            }
        } onCancel: { operation.cancel() }
        try session.save(Data([1]), key: receipt); session.transferred?(Int64(chunk.byteCount))
    }
    private func download(_ chunk: AudioChunk) async throws {
        try check()
        let id = CKRecord.ID(recordName: chunk.sha256, zoneID: Self.contentZone)
        let operation = CKFetchRecordsOperation(recordIDs: [id]); configured(operation)
        let record: CKRecord = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result = CloudRecordResult(continuation)
                operation.perRecordResultBlock = { _, record in result.record(record) }
                operation.fetchRecordsResultBlock = { value in result.finish(value) }
                database.add(operation)
            }
        } onCancel: { operation.cancel() }
        guard record.recordType == "LASyncChunk", (record["size"] as? NSNumber)?.intValue == chunk.byteCount,
              let url = (record["bytes"] as? CKAsset)?.fileURL else { throw TransferError.invalid("invalid iCloud chunk") }
        let data = try TransferFiles.readChunk(at: url, expectedSize: chunk.byteCount)
        try await session.files.accept(data, chunk: chunk)
        session.transferred?(Int64(chunk.byteCount))
    }
}

/// CloudKit may call per-record and completion callbacks on different queues.
private final class CloudRecordResult: @unchecked Sendable {
    private let lock = NSLock()
    private let continuation: CheckedContinuation<CKRecord, Error>
    private var value: Result<CKRecord, Error>?
    init(_ continuation: CheckedContinuation<CKRecord, Error>) { self.continuation = continuation }
    func record(_ value: Result<CKRecord, Error>) { lock.lock(); self.value = value; lock.unlock() }
    func finish(_ result: Result<Void, Error>) {
        lock.lock(); let value = self.value; lock.unlock()
        switch result {
        case .failure(let error): continuation.resume(throwing: error)
        case .success: continuation.resume(with: value ?? .failure(TransferError.invalid("iCloud returned no chunk")))
        }
    }
}
