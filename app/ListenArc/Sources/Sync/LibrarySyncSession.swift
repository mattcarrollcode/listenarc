import Foundation
import SwiftData
import LibraryTransferCore

/// Transport-facing boundary. Only committed registers and verified chunks
/// cross this interface; SwiftData models never escape the main actor.
@MainActor final class LibrarySyncSession {
    let context: ModelContext
    let files: LibrarySyncFiles
    var includesAudio = true
    var changed: (() -> Void)?
    var transferred: ((Int64) -> Void)?
    var metadataReceived: (() async throws -> Void)?
    init(context: ModelContext, files: LibrarySyncFiles) { self.context = context; self.files = files }

    func inventory(after cursor: String) async throws -> [LibrarySyncInventory] {
        try await LibrarySyncJournal.bootstrap(context)
        return try LibrarySyncStore.records(in: context, after: cursor).map { .init(key: $0.key, revision: $0.revision) }
    }
    func differs(_ item: LibrarySyncInventory) throws -> Bool {
        guard LibraryManifest.validDigest(item.key), LibraryManifest.validDigest(item.revision) else { throw TransferError.invalid("invalid sync inventory") }
        return try LibrarySyncStore.record(item.key, in: context)?.revision != item.revision
    }
    func payload(_ key: String) async throws -> LibrarySyncPayload? {
        guard let record = try LibrarySyncStore.record(key, in: context) else { return nil }
        return try await files.payload(TransferFiles.encoder().encode(record))
    }
    @discardableResult func receive(_ payload: LibrarySyncPayload, key: String, revision: String? = nil) async throws -> LibrarySyncRecord {
        let record = try JSONDecoder().decode(LibrarySyncRecord.self, from: await files.resolve(payload))
        guard record.key == key else { throw TransferError.invalid("sync record identity differs") }
        guard revision == nil || record.revision == revision else { throw TransferError.invalid("sync payload revision differs") }
        try await LibrarySyncJournal.bootstrap(context)
        try LibrarySyncStore.receive([record], in: context)
        changed?(); return record
    }
    func contents() throws -> [LibrarySyncContent] {
        guard includesAudio else { return [] }
        var result: [String: LibrarySyncContent] = [:]
        let field = "audio"
        for row in try context.fetch(FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.field == field })) {
            if try LibrarySyncStore.retired(row.entityKey, in: context) { continue }
            // Retain concurrent versions until a user resolves the associated
            // prepared result. A transfer must not strand the losing version.
            let register = try JSONDecoder().decode(ReplicaRegister.self, from: row.registerJSON)
            for head in register.heads {
                guard let data = head.value else { continue }
                let content = try JSONDecoder().decode(LibrarySyncContent.self, from: data)
                try content.validate(); result[content.sha256] = content
            }
        }
        return result.values.sorted { $0.sha256 < $1.sha256 }
    }
    func acknowledge(_ item: LibrarySyncInventory) throws {
        if let record = try LibrarySyncStore.record(item.key, in: context), record.revision == item.revision {
            try LibrarySyncStore.acknowledge(record, in: context)
        }
    }
    func data(_ key: String) throws -> Data? { try LibrarySyncStore.localData(key, in: context) }
    func save(_ data: Data?, key: String) throws {
        try LibrarySyncStore.transaction(context, operation: "Checkpoint sync transport") {
            try LibrarySyncStore.setLocalData(data, key: key, in: context)
        }
    }
    func entries(prefix: String) throws -> [(String, Data)] {
        try context.fetch(FetchDescriptor<LibrarySyncLocalState>(predicate: #Predicate { $0.key.starts(with: prefix) })).map { ($0.key, $0.data) }
    }
}
