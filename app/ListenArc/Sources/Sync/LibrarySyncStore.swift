import Foundation
import SwiftData
import LibraryTransferCore

@MainActor enum LibrarySyncStore {
    static func canonical(_ key: String, in context: ModelContext) throws -> String {
        var value = key, seen = Set<String>()
        while seen.insert(value).inserted {
            let requested = value
            guard let link = try LibrarySyncJournal.find(requested, request: FetchDescriptor<LibrarySyncLink>(predicate: #Predicate { $0.key == requested }), in: context),
                  link.canonical != value else { return value }
            value = link.canonical
        }
        throw TransferError.invalid("cyclic library identity")
    }

    static func identities(_ key: String, in context: ModelContext) throws -> [String] {
        let root = try canonical(key, in: context)
        return Array(Set(try context.fetch(FetchDescriptor<LibrarySyncLink>(predicate: #Predicate { $0.canonical == root })).map(\.key) + [root])).sorted()
    }

    static func register(entity: String, field: String, in context: ModelContext) throws -> ReplicaRegister? {
        let key = LibrarySyncRecord.key(entity: try canonical(entity, in: context), field: field)
        return try LibrarySyncJournal.find(key, request: FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.key == key }), in: context).map {
            try JSONDecoder().decode(ReplicaRegister.self, from: $0.registerJSON)
        }
    }

    static func projection(_ key: String, in context: ModelContext) throws -> [String: Data?]? {
        if let lookup = LibrarySyncJournal.lookup, lookup.context === context { return try lookup.projection(key) }
        return try LibrarySyncJournal.find(key, request: FetchDescriptor<LibrarySyncProjection>(predicate: #Predicate { $0.key == key }), in: context).map {
            try JSONDecoder().decode([String: Data?].self, from: $0.valuesJSON)
        }
    }

    static func setProjection(_ values: [String: Data?], key: String, in context: ModelContext, staged: LibrarySyncJournal.Staged? = nil) throws {
        let data = try TransferFiles.encoder().encode(values)
        if let lookup = LibrarySyncJournal.lookup, lookup.context === context { lookup.rememberProjection(values, key: key) }
        if let row = try LibrarySyncJournal.find(key, request: FetchDescriptor<LibrarySyncProjection>(predicate: #Predicate { $0.key == key }), in: context) {
            if row.valuesJSON == data { return }
            let before = row.valuesJSON; staged?.undo.append { row.valuesJSON = before }; row.valuesJSON = data
        } else {
            let row = LibrarySyncProjection(key: key, valuesJSON: data); context.insert(row); LibrarySyncJournal.lookup?.remember(row, key: row.key)
            staged?.undo.append { context.delete(row) }
        }
    }

    static func localData(_ key: String, in context: ModelContext) throws -> Data? {
        try context.fetch(FetchDescriptor<LibrarySyncLocalState>(predicate: #Predicate { $0.key == key })).first?.data
    }

    static func setLocalData(_ data: Data?, key: String, in context: ModelContext) throws {
        let row = try context.fetch(FetchDescriptor<LibrarySyncLocalState>(predicate: #Predicate { $0.key == key })).first
        if let data {
            if let row { row.data = data } else { context.insert(LibrarySyncLocalState(key: key, data: data)) }
        } else if let row { context.delete(row) }
    }

    static func records(in context: ModelContext, after cursor: String = "", limit: Int = 64) throws -> [LibrarySyncRecord] {
        var request = FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.key > cursor }, sortBy: [SortDescriptor(\.key, comparator: .lexical)])
        request.fetchLimit = limit
        return try context.fetch(request).map { row in
            LibrarySyncRecord(entity: row.entityKey, field: row.field, identities: try identities(row.entityKey, in: context),
                              register: try JSONDecoder().decode(ReplicaRegister.self, from: row.registerJSON))
        }
    }

    static func record(_ key: String, in context: ModelContext) throws -> LibrarySyncRecord? {
        guard let row = try LibrarySyncJournal.find(key, request: FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.key == key }), in: context) else { return nil }
        return LibrarySyncRecord(entity: row.entityKey, field: row.field, identities: try identities(row.entityKey, in: context),
                                 register: try JSONDecoder().decode(ReplicaRegister.self, from: row.registerJSON))
    }

    static func outgoing(in context: ModelContext, after cursor: String = "", limit: Int = 64) throws -> [LibrarySyncRecord] {
        var request = FetchDescriptor<LibrarySyncOutbox>(predicate: #Predicate { $0.key > cursor }, sortBy: [SortDescriptor(\.key, comparator: .lexical)])
        request.fetchLimit = limit
        return try context.fetch(request).map {
            guard let record = try record($0.key, in: context) else { throw TransferError.invalid("a queued sync record is missing") }
            return record
        }
    }

    static func values(_ entity: String, in context: ModelContext) throws -> [String: Data?] {
        let canonical = try canonical(entity, in: context)
        var result: [String: Data?] = [:]
        for row in try LibrarySyncJournal.fields(canonical, in: context) {
            let register = try JSONDecoder().decode(ReplicaRegister.self, from: row.registerJSON)
            result[row.field] = .some(register.selected?.value)
        }
        return result
    }

    /// The incoming registers themselves are the crash-safe inbox. Application
    /// can wait for content; receipt follows this commit, never network arrival.
    static func receive(_ records: [LibrarySyncRecord], in context: ModelContext) throws {
        guard records.count <= 128 else { throw TransferError.invalid("sync batch too large") }
        for record in records { try record.validate() }
        try transaction(context, operation: "Receive library changes") {
            for record in records {
                var entity = try canonical(record.entity, in: context)
                for identity in record.identities { entity = try unify(entity, identity, in: context) }
                let key = LibrarySyncRecord.key(entity: entity, field: record.field)
                let row = try LibrarySyncJournal.find(key, request: FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.key == key }), in: context)
                var register = try row.map { try JSONDecoder().decode(ReplicaRegister.self, from: $0.registerJSON) } ?? ReplicaRegister()
                let before = register
                try register.merge(record.register)
                if before == register { continue }
                try put(register, entity: entity, field: record.field, in: context)
                try setLocalData(Data([1]), key: "pending:\(entity)", in: context)
            }
        }
    }

    @discardableResult static func unify(_ first: String, _ second: String, in context: ModelContext) throws -> String {
        let a = try canonical(first, in: context), b = try canonical(second, in: context)
        guard a != b else { return a }
        guard a.split(separator: ":", maxSplits: 1).first == b.split(separator: ":", maxSplits: 1).first else { throw TransferError.invalid("identity type mismatch") }
        let winner = min(a, b), loser = max(a, b)
        let links = try context.fetch(FetchDescriptor<LibrarySyncLink>(predicate: #Predicate { $0.canonical == loser }))
        for link in links { link.canonical = winner }
        if let link = try context.fetch(FetchDescriptor<LibrarySyncLink>(predicate: #Predicate { $0.key == loser })).first { link.canonical = winner }
        else { context.insert(LibrarySyncLink(key: loser, canonical: winner)) }
        for row in try context.fetch(FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.entityKey == loser })) {
            var merged = try register(entity: winner, field: row.field, in: context) ?? ReplicaRegister()
            try merged.merge(JSONDecoder().decode(ReplicaRegister.self, from: row.registerJSON))
            try put(merged, entity: winner, field: row.field, in: context)
            let oldKey = row.key
            for pending in try context.fetch(FetchDescriptor<LibrarySyncOutbox>(predicate: #Predicate { $0.key == oldKey })) { context.delete(pending) }
            context.delete(row)
        }
        try setLocalData(nil, key: "pending:\(loser)", in: context)
        try setLocalData(Data([1]), key: "pending:\(winner)", in: context)
        return winner
    }

    static func put(_ register: ReplicaRegister, entity: String, field: String, in context: ModelContext) throws {
        let key = LibrarySyncRecord.key(entity: entity, field: field)
        let data = try TransferFiles.encoder().encode(register)
        if let row = try LibrarySyncJournal.find(key, request: FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.key == key }), in: context) { row.registerJSON = data }
        else { context.insert(LibrarySyncField(key: key, entityKey: entity, field: field, registerJSON: data)) }
        try setLocalData(Set(register.heads.map(\.value)).count > 1 ? Data([1]) : nil, key: "conflict:\(key)", in: context)
        let revision = TransferFiles.digest(data)
        if let row = try context.fetch(FetchDescriptor<LibrarySyncOutbox>(predicate: #Predicate { $0.key == key })).first { row.revision = revision; row.changedAt = .now }
        else { context.insert(LibrarySyncOutbox(key: key, revision: revision)) }
    }

    static func acknowledge(_ sent: LibrarySyncRecord, in context: ModelContext) throws {
        guard try record(sent.key, in: context)?.revision == sent.revision else { return }
        try transaction(context, operation: "Acknowledge library delivery") {
            let key = sent.key
            for row in try context.fetch(FetchDescriptor<LibrarySyncOutbox>(predicate: #Predicate { $0.key == key })) { context.delete(row) }
        }
    }

    static func write(_ value: Data?, entity: String, field: String, in context: ModelContext) throws {
        try Persistence.transaction(context, operation: "Change shared library field") {
            let author = UserDefaults.standard.string(forKey: "librarySyncInstallationID") ?? UUID().uuidString
            UserDefaults.standard.set(author, forKey: "librarySyncInstallationID")
            let replica = try context.fetch(FetchDescriptor<LibrarySyncReplica>(predicate: #Predicate { $0.key == author })).first ?? LibrarySyncReplica(key: author)
            if replica.modelContext == nil { context.insert(replica) }
            guard replica.counter >= 0, replica.counter < Int64.max - 1 else { throw TransferError.invalid("replica counter exhausted") }
            replica.counter += 1
            let entity = try canonical(entity, in: context)
            var register = try register(entity: entity, field: field, in: context) ?? ReplicaRegister()
            try register.write(value, author: author, counter: UInt64(replica.counter))
            try put(register, entity: entity, field: field, in: context)
            try setLocalData(Data([1]), key: "pending:\(entity)", in: context)
        }
    }

    static func pending(in context: ModelContext) throws -> [String] {
        let prefix = "pending:"
        return try context.fetch(FetchDescriptor<LibrarySyncLocalState>(predicate: #Predicate { $0.key.starts(with: prefix) })).map { String($0.key.dropFirst(prefix.count)) }
    }

    static func transaction<Value>(_ context: ModelContext, operation: String, _ body: () throws -> Value) throws -> Value {
        if context.hasChanges { try Persistence.saveRequired(context, operation: "Checkpoint before \(operation)") }
        let old = LibrarySyncJournal.applyingRemote; LibrarySyncJournal.applyingRemote = true
        defer { LibrarySyncJournal.applyingRemote = old }
        do { let value = try body(); try Persistence.saveRequired(context, operation: operation); return value }
        catch { context.rollback(); throw error }
    }

    static func decode<T: Decodable>(_ field: String, from values: [String: Data?], as type: T.Type = T.self) throws -> T? {
        guard let data = values[field] ?? nil, data != Data("null".utf8) else { return nil }
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func audioContent(_ entity: String, in context: ModelContext) throws -> LibrarySyncContent? {
        let prepared = try register(entity: entity, field: "prepared", in: context)?.selected?.value
        let digest = try prepared.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["audioSHA256"] as? String
        guard let register = try register(entity: entity, field: "audio", in: context) else { return nil }
        let candidates = try register.heads.compactMap { head in try head.value.map { try JSONDecoder().decode(LibrarySyncContent.self, from: $0) } }
        let selected = try register.selected?.value.map { try JSONDecoder().decode(LibrarySyncContent.self, from: $0) }
        let content = digest.flatMap { expected in candidates.first { $0.sha256 == expected } } ?? (digest == nil ? selected : nil)
        try content?.validate(); return content
    }

    /// Resolve only current, exact publisher identities. Historical GUID reuse
    /// is retained for diagnostics, never guessed into an unrelated episode.
    static func existingIdentity(for model: any PersistentModel, in context: ModelContext) throws -> String? {
        let field: String, value: String
        if let podcast = model as? Podcast { field = "feedURL"; value = podcast.feedURL }
        else if let episode = model as? Episode { field = "guid"; value = episode.guid }
        else { return nil }
        let rows: [LibrarySyncField]
        if let lookup = LibrarySyncJournal.lookup { rows = try lookup.identityRows(field: field, value: value) }
        else { rows = try context.fetch(FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.field == field })) }
        var matches = Set<String>()
        for row in rows {
            guard let selected = try JSONDecoder().decode(ReplicaRegister.self, from: row.registerJSON).selected?.value,
                  (try? JSONDecoder().decode(String.self, from: selected)) == value else { continue }
            if let episode = model as? Episode {
                guard let parent = episode.podcast,
                      let remoteParent: String = try decode("podcastID", from: values(row.entityKey, in: context)),
                      try canonical("podcast:\(remoteParent)", in: context) == canonical("podcast:\(parent.podcastID)", in: context) else { continue }
            }
            matches.insert(try canonical(row.entityKey, in: context))
        }
        guard matches.count <= 1 else { throw TransferError.invalid("ambiguous current publisher identity") }
        return matches.first
    }
}
