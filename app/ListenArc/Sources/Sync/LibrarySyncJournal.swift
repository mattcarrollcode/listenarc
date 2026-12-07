import Foundation
import SwiftData
import LibraryTransferCore

/// All app saves pass this boundary with autosave disabled. Library state,
/// register revisions, aliases, and pending delivery commit in one SQLite
/// transaction. Transports are deliberately separate from this local journal.
@MainActor enum LibrarySyncJournal {
    static var applyingRemote = false
    static var didCommit: (() -> Void)?
    static var lookup: SaveLookup?
    private static var deferredGeneration: UInt64 = 0
    final class Staged {
        var portableChanges = false
        var undo: [() -> Void] = []
        func rollback() { for action in undo.reversed() { action() }; undo.removeAll() }
    }

    static func isSupported(_ context: ModelContext) -> Bool {
        context.container.schema.entities.contains { $0.name == "LibrarySyncField" }
    }

    static func stage(_ context: ModelContext, defaults: UserDefaults = .standard,
                      seeding: [any PersistentModel] = [], playbackOnly: Episode? = nil) throws -> Staged {
        let staged = Staged()
        guard isSupported(context), !applyingRemote else { return staged }
        let pending = context.insertedModelsArray + context.changedModelsArray
        let insertedIDs = Set(context.insertedModelsArray.map(\.persistentModelID))
        let previousLookup = lookup
        lookup = SaveLookup(context: context, pending: pending)
        defer { lookup = previousLookup }
        do {
            let deviceKey = "librarySyncInstallationID"
            let author = defaults.string(forKey: deviceKey) ?? UUID().uuidString
            if defaults.string(forKey: deviceKey) == nil { defaults.set(author, forKey: deviceKey) }
            let replica: LibrarySyncReplica
            if let stored = try context.fetch(FetchDescriptor<LibrarySyncReplica>(predicate: #Predicate { $0.key == author })).first {
                replica = stored
                let counter = stored.counter, bootstrapped = stored.bootstrapped
                staged.undo.append { stored.counter = counter; stored.bootstrapped = bootstrapped }
            } else {
                replica = LibrarySyncReplica(key: author); context.insert(replica)
                staged.undo.append { context.delete(replica) }
            }
            // Never scan the whole library in a playback checkpoint. Legacy
            // rows are seeded separately in small batches that yield to UI.
            var changed = pending + seeding
            // Artifact child changes must capture one coherent prepared result.
            for model in changed + context.deletedModelsArray {
                if let ad = model as? AdSegment, let parent = ad.episode { changed.append(parent) }
                if let chapter = model as? Chapter, let parent = chapter.episode { changed.append(parent) }
            }
            changed.sort { order($0) < order($1) }
            let deleted = context.deletedModelsArray
            let deletedIDs = Set(deleted.map(\.persistentModelID))
            // First-time feed imports can contain thousands of episodes. Their
            // library rows are already durable; seed new wire records in the
            // yielding bootstrap, rather than expanding the whole feed here.
            let deferNewRecords = seeding.isEmpty && changed.count > 16
            var deferred = false
            var seen = Set<PersistentIdentifier>()
            for model in changed where !deletedIDs.contains(model.persistentModelID) && seen.insert(model.persistentModelID).inserted {
                guard let projection = try projection(model, playbackOnly: playbackOnly) else { continue }
                var canonical = try LibrarySyncStore.canonical(projection.entityKey, in: context)
                let newToJournal = try Self.fields(canonical, in: context).isEmpty
                if deferNewRecords, newToJournal,
                   try LibrarySyncStore.projection(projection.entityKey, in: context) == nil {
                    deferred = true
                    continue
                }
                var identityChanged = false
                if insertedIDs.contains(model.persistentModelID) || newToJournal,
                   canonical == projection.entityKey,
                   let known = try LibrarySyncStore.existingIdentity(for: model, in: context), known != canonical {
                    let link = LibrarySyncLink(key: canonical, canonical: known); context.insert(link); lookup?.remember(link, key: link.key)
                    staged.undo.append { context.delete(link) }; canonical = known
                    identityChanged = true
                }
                var values = projection.values
                try membership(model, entity: canonical, values: &values, in: context)
                if let episode = model as? Episode {
                    try stageQueue(episode, entity: canonical, values: &values, in: context)
                }
                try update(canonical, values: values, complete: true, in: context, replica: replica, staged: staged,
                           projectionKey: projection.entityKey, forceIdentity: identityChanged)
                for alias in projection.aliases {
                    let digest = TransferFiles.digest(Data(alias.utf8))
                    let key = TransferFiles.digest(Data("\(digest):\(projection.entityKey)".utf8))
                    if try Self.find(key, request: FetchDescriptor<LibrarySyncAlias>(predicate: #Predicate { $0.key == key }), in: context) == nil {
                        let row = LibrarySyncAlias(key: key, alias: digest, entityKey: projection.entityKey); context.insert(row); lookup?.remember(row, key: row.key)
                        staged.undo.append { context.delete(row) }
                    }
                }
            }
            for model in deleted {
                guard let entityKey = entityKey(model) else { continue }
                try update(LibrarySyncStore.canonical(entityKey, in: context), values: ["membership": nil], in: context, replica: replica, staged: staged)
            }
            if deferred {
                replica.bootstrapped = false
                staged.portableChanges = true
                deferredGeneration &+= 1
            }
            // Preferences are allowlisted; local hardware choices and retry
            // gates never become shared state.
            let preferences = LibraryTransferStore.preferences(defaults)
            var values: [String: Data?] = [:]
            for key in PortablePreferences.boolKeys { values[key] = .some(try encode(preferences.booleans[key])) }
            for key in PortablePreferences.stringKeys { values[key] = .some(try encode(preferences.strings[key])) }
            for key in PortablePreferences.numberKeys { values[key] = .some(try encode(preferences.numbers[key])) }
            let persisted = Bundle.main.bundleIdentifier.flatMap { defaults.persistentDomain(forName: $0) } ?? [:]
            let initialDefaults = Set(values.keys.filter { persisted[$0] == nil })
            try update("preferences", values: values, in: context, replica: replica, staged: staged, projectionKey: "preferences", initialDefaults: initialDefaults)
            // Preserve a replaceable baseline for recovery. A future transport
            // must not sum baselines from independently restored installations.
            for (id, component) in PlaybackStats.syncComponents(defaults: defaults) {
                try update("statistics", values: [id: try encode(component)], in: context, replica: replica, staged: staged, projectionKey: "statistics:\(id)")
            }
            return staged
        } catch { staged.rollback(); throw error }
    }

    static func bootstrap(_ context: ModelContext) async throws {
        repeat {
            let generation = deferredGeneration
            try await bootstrapPass(context)
            if generation == deferredGeneration { return }
            try await Task.sleep(for: .milliseconds(1))
        } while true
    }

    private static func bootstrapPass(_ context: ModelContext) async throws {
        guard isSupported(context) else { return }
        try Persistence.saveRequired(context, operation: "Initialize shared library journal")
        guard let author = UserDefaults.standard.string(forKey: "librarySyncInstallationID"),
              let replica = try context.fetch(FetchDescriptor<LibrarySyncReplica>(predicate: #Predicate { $0.key == author })).first,
              try !replica.bootstrapped || LibrarySyncStore.localData("journal-v3", in: context) == nil else { return }
        let generation = deferredGeneration
        // Assign optional child IDs in bounded batches before keyset paging.
        try await assignIDs(context, descriptor: FetchDescriptor<Podcast>(predicate: #Predicate { $0.stableID == nil }), key: \.stableID)
        try await assignIDs(context, descriptor: FetchDescriptor<Episode>(predicate: #Predicate { $0.internalID == nil }), key: \.internalID)
        try await assignIDs(context, descriptor: FetchDescriptor<AdSegment>(predicate: #Predicate { $0.transferID == nil }), key: \.transferID)
        try await assignIDs(context, descriptor: FetchDescriptor<Chapter>(predicate: #Predicate { $0.transferID == nil }), key: \.transferID)
        try await assignIDs(context, descriptor: FetchDescriptor<Annotation>(predicate: #Predicate { $0.transferID == nil }), key: \.transferID)
        try await seed(context, key: \Podcast.stableID) { cursor in
            FetchDescriptor<Podcast>(predicate: #Predicate { ($0.stableID ?? "") > cursor }, sortBy: [SortDescriptor(\.stableID, comparator: .lexical)])
        }
        try await seed(context, key: \Episode.internalID) { cursor in
            FetchDescriptor<Episode>(predicate: #Predicate { ($0.internalID ?? "") > cursor }, sortBy: [SortDescriptor(\.internalID, comparator: .lexical)])
        }
        try await seed(context, key: \AdSegment.transferID) { cursor in
            FetchDescriptor<AdSegment>(predicate: #Predicate { ($0.transferID ?? "") > cursor }, sortBy: [SortDescriptor(\.transferID, comparator: .lexical)])
        }
        try await seed(context, key: \Chapter.transferID) { cursor in
            FetchDescriptor<Chapter>(predicate: #Predicate { ($0.transferID ?? "") > cursor }, sortBy: [SortDescriptor(\.transferID, comparator: .lexical)])
        }
        try await seed(context, key: \Annotation.transferID) { cursor in
            FetchDescriptor<Annotation>(predicate: #Predicate { ($0.transferID ?? "") > cursor }, sortBy: [SortDescriptor(\.transferID, comparator: .lexical)])
        }
        try Persistence.transaction(context, operation: "Finish shared library baseline") {
            replica.bootstrapped = generation == deferredGeneration
            try LibrarySyncStore.setLocalData(Data([1]), key: "journal-v3", in: context)
        }
    }

    private static func assignIDs<Model: PersistentModel>(_ context: ModelContext, descriptor: FetchDescriptor<Model>,
                                                           key: ReferenceWritableKeyPath<Model, String?>) async throws {
        var descriptor = descriptor; descriptor.fetchLimit = 16
        while true {
            try Task.checkCancellation()
            let rows = try context.fetch(descriptor)
            if rows.isEmpty { return }
            try Persistence.transaction(context, operation: "Assign artifact identities") {
                for row in rows { row[keyPath: key] = UUID().uuidString }
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private static func seed<Model: PersistentModel>(_ context: ModelContext, key: KeyPath<Model, String?>,
        descriptor: (String) -> FetchDescriptor<Model>) async throws {
        var cursor = ""
        while true {
            try Task.checkCancellation()
            var request = descriptor(cursor); request.fetchLimit = 1
            let rows = try context.fetch(request)
            guard let last = rows.last?[keyPath: key], last > cursor else { return }
            try Persistence.saveRequired(context, operation: "Seed shared library state", journalModels: rows)
            cursor = last
            // Leave frame time for gestures/layout between new wire records.
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func acknowledge(_ receipts: [String: String], in context: ModelContext) throws {
        try Persistence.transaction(context, operation: "Acknowledge shared library changes") {
            for (key, revision) in receipts {
                if let row = try context.fetch(FetchDescriptor<LibrarySyncOutbox>(predicate: #Predicate { $0.key == key })).first,
                   row.revision == revision { context.delete(row) }
            }
        }
    }

    static func update(_ entityKey: String, values: [String: Data?], complete: Bool = false, in context: ModelContext,
                       replica: LibrarySyncReplica, staged: Staged, projectionKey: String? = nil, forceIdentity: Bool = false,
                       initialDefaults: Set<String> = []) throws {
        let rows = try Self.fields(entityKey, in: context)
        var existing = Dictionary(uniqueKeysWithValues: rows.map { ($0.field, $0) })
        var proposed = values
        let baseline = try projectionKey.flatMap { try LibrarySyncStore.projection($0, in: context) }
        if complete {
            for field in existing.keys where !proposed.keys.contains(field) && field != "audio" { proposed[field] = .some(nil) }
        }
        for (field, value) in proposed.sorted(by: { $0.key < $1.key }) {
            let publishesIdentity = forceIdentity && field == "membership"
            if !publishesIdentity, let baseline, baseline.keys.contains(field), (baseline[field] ?? nil) == value { continue }
            var register = try existing[field].map { try JSONDecoder().decode(ReplicaRegister.self, from: $0.registerJSON) } ?? ReplicaRegister()
            if !publishesIdentity, let selected = register.selected, selected.value == value { continue }
            var intentTime = Date.now
            if register.heads.isEmpty, initialDefaults.contains(field) { intentTime = Date(timeIntervalSince1970: 0) }
            if field == "progress", let value,
               let progress = try JSONSerialization.jsonObject(with: value) as? [String: Any] {
                if register.heads.isEmpty, (progress["playPosition"] as? Double ?? 0) == 0,
                   progress["isPlayed"] as? Bool != true, progress["playedAt"] is NSNull {
                    intentTime = Date(timeIntervalSince1970: 0)
                } else if let previous = baseline?[field] ?? nil,
                          var old = try JSONSerialization.jsonObject(with: previous) as? [String: Any] {
                    var current = progress; current.removeValue(forKey: "assetIdentity"); old.removeValue(forKey: "assetIdentity")
                    if NSDictionary(dictionary: current).isEqual(to: old) {
                        // Hashing an unchanged play position is not a new
                        // listening action. Preserve its original priority and
                        // do not collapse pending/concurrent remote decisions.
                        guard register.heads.count == 1, let selected = register.selected, selected.value == previous else { continue }
                        intentTime = Date(timeIntervalSince1970: Double(selected.logicalMilliseconds) / 1000)
                    }
                }
            }
            guard replica.counter >= 0, replica.counter < Int64.max - 1 else { throw TransferError.invalid("replica counter exhausted") }
            replica.counter += 1
            let revision = try register.write(value, author: replica.key, counter: UInt64(replica.counter), now: intentTime)
            staged.portableChanges = true
            let data = try encode(register)
            let key = TransferFiles.digest(Data("\(entityKey)\u{1f}\(field)".utf8))
            if let row = existing[field] {
                let before = row.registerJSON; staged.undo.append { row.registerJSON = before }; row.registerJSON = data
            } else {
                let row = LibrarySyncField(key: key, entityKey: entityKey, field: field, registerJSON: data)
                context.insert(row); existing[field] = row; staged.undo.append { context.delete(row) }
            }
            if let row = existing[field] { try lookup?.rememberField(row) }
            if let pending = try Self.find(key, request: FetchDescriptor<LibrarySyncOutbox>(predicate: #Predicate { $0.key == key }), in: context) {
                let oldRevision = pending.revision, date = pending.changedAt
                staged.undo.append { pending.revision = oldRevision; pending.changedAt = date }
                pending.revision = revision.id; pending.changedAt = .now
            } else {
                let pending = LibrarySyncOutbox(key: key, revision: revision.id)
                context.insert(pending); lookup?.remember(pending, key: pending.key); staged.undo.append { context.delete(pending) }
            }
        }
        if let projectionKey {
            try LibrarySyncStore.setProjection(proposed, key: projectionKey, in: context, staged: staged)
        }
    }

    private struct Projection {
        var entityKey: String
        var values: [String: Data?]
        var aliases: [String]
    }
    static func entityKey(_ model: any PersistentModel) -> String? {
        switch model {
        case let value as Podcast: return "podcast:\(value.podcastID)"
        case let value as Episode: return "episode:\(value.episodeID)"
        case let value as AdSegment: return value.transferID.map { "ad:\($0)" }
        case let value as Chapter: return value.transferID.map { "chapter:\($0)" }
        case let value as Annotation: return value.transferID.map { "annotation:\($0)" }
        default: return nil
        }
    }

    private static func projection(_ model: any PersistentModel, playbackOnly: Episode? = nil) throws -> Projection? {
        // Only PlaybackPositionPersistence supplies this hint, after the
        // transaction has saved unrelated edits. Reuse the durable prepared
        // payload instead of remapping/base64-encoding it on every checkpoint.
        // Unseeded episodes still take the complete path.
        if let episode = model as? Episode, episode === playbackOnly,
           let context = episode.modelContext,
           let baseline = try LibrarySyncStore.projection("episode:\(episode.episodeID)", in: context) {
            var values = baseline
            var progress: [String: Any] = ["playPosition": episode.playPosition,
                                           "isPlayed": episode.isPlayed,
                                           "playedAt": NSNull()]
            if let date = episode.playedAt {
                progress["playedAt"] = try JSONSerialization.jsonObject(with: encode(date), options: .fragmentsAllowed)
            }
            progress["assetIdentity"] = episode.logicalAssetIdentity ?? episode.currentAssetIdentity
            values["progress"] = .some(try JSONSerialization.data(withJSONObject: progress, options: [.sortedKeys]))
            values["addedToQueueAt"] = .some(try episode.addedToQueueAt.map { try encode($0) })
            return Projection(entityKey: "episode:\(episode.episodeID)", values: values, aliases: [])
        }
        var aliases: [String] = []
        var object: [String: Any]
        var parent: String?
        switch model {
        case let value as Podcast:
            value.ensureStableID()
            object = try dictionary(PortablePodcast(value)); aliases = ["feed:\(value.feedURL)"]
            for key in ["feedETag", "feedLastModified", "lastRefreshedAt"] { object.removeValue(forKey: key) }
        case let value as Episode:
            value.ensureIdentity()
            for ad in value.adSegments {
                if ad.transferID == nil { ad.transferID = UUID().uuidString }
                if ad.assetIdentity == nil { ad.assetIdentity = value.logicalAssetIdentity ?? value.currentAssetIdentity }
            }
            for chapter in value.chapters where chapter.transferID == nil { chapter.transferID = UUID().uuidString }
            object = try dictionary(PortableEpisode(value, includingChildren: false))
            let deleted = Set(value.modelContext?.deletedModelsArray.map(\.persistentModelID) ?? [])
            var prepared: [String: Any] = [:]
            for key in preparedKeys { prepared[key] = object.removeValue(forKey: key) ?? NSNull() }
            // A regenerated detection/chapter set is selected atomically with
            // its transcript and exact audio provenance. User edits also have
            // independent records below so regeneration cannot erase them.
            prepared["adSegments"] = try value.adSegments.filter { $0.source != .user && !deleted.contains($0.persistentModelID) }.map { segment in
                var portable = PortableAdSegment(segment); portable.overrideRaw = 0
                return try dictionary(portable)
            }
            prepared["chapters"] = try value.chapters.filter { !deleted.contains($0.persistentModelID) }.map { try dictionary(PortableChapter($0)) }
            object["prepared"] = prepared
            aliases = value.publisherIdentity.map { ["publisher:\($0)"] } ?? []
            // These describe only local availability/execution. Retention must
            // not emit a transcript/analysis deletion on another device.
            for key in ["localFileName", "processingRaw", "lastFailedAt", "preparationFailureCount", "preparationGeneration",
                        "preparationRetryNotBefore", "analysisRetryAfter", "analysisRetryCount", "chapterRetryAfter", "chapterFailureCount",
                        "adSegments", "chapters", "annotations"] { object.removeValue(forKey: key) }
            group(["playPosition", "isPlayed", "playedAt"], as: "progress", in: &object)
            if var progress = object["progress"] as? [String: Any] {
                progress["assetIdentity"] = value.logicalAssetIdentity ?? value.currentAssetIdentity
                object["progress"] = progress
            }
        case let value as AdSegment:
            if value.transferID == nil { value.transferID = UUID().uuidString }
            if value.assetIdentity == nil { value.assetIdentity = value.episode?.currentAssetIdentity }
            object = try dictionary(PortableAdSegment(value)); parent = value.episode?.episodeID
            group(["start", "end"], as: "bounds", in: &object)
        case is Chapter:
            return nil // Captured in the parent's coherent prepared register.
        case let value as Annotation:
            if value.transferID == nil { value.transferID = UUID().uuidString }
            object = try dictionary(PortableAnnotation(value)); parent = value.episode?.episodeID
            group(["start", "end", "previousStart", "previousEnd"], as: "bounds", in: &object)
        default: return nil
        }
        guard let entityKey = entityKey(model) else { return nil }
        if let parent { object["episodeID"] = parent }
        object["membership"] = true
        var values: [String: Data?] = [:]
        for (key, value) in object {
            values[key] = .some(try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys]))
        }
        return Projection(entityKey: entityKey, values: values, aliases: aliases)
    }

    static let preparedKeys = ["audioSHA256", "assetDurationMeasured", "downloadedEnclosureURL",
        "transcriptJSON", "transcriptRevision", "transcriptCompleteThrough", "transcriptTimebaseVersion", "transcriptCheckpointAsset",
        "transcriptAssetDuration",
        "analysisRevision", "analysisTranscriptRevision", "analysisPolicyVersion", "analysisModelVersion", "analysisAssetIdentity",
        "analysisBuildIdentity", "analysisReleaseIdentity", "analysisGeneratedAt", "analysisDegradation",
        "chapterInputRevision", "chapterLedgerJSON", "chapterAttemptRevision", "chapterOutcome", "publisherChaptersJSON",
        "structureJSON"]

    static func captureProjection(_ model: any PersistentModel, in context: ModelContext) throws {
        guard let projection = try projection(model) else { return }
        var values = projection.values
        try membership(model, entity: LibrarySyncStore.canonical(projection.entityKey, in: context), values: &values, in: context, adopting: true)
        if let episode = model as? Episode { try stageQueue(episode, entity: LibrarySyncStore.canonical(projection.entityKey, in: context), values: &values, in: context) }
        try LibrarySyncStore.setProjection(values, key: projection.entityKey, in: context)
    }

    private static func order(_ model: any PersistentModel) -> Int {
        switch model { case is Podcast: return 0; case is Episode: return 1; default: return 2 }
    }

    private static func membership(_ model: any PersistentModel, entity: String, values: inout [String: Data?], in context: ModelContext, adopting: Bool = false) throws {
        let register = try LibrarySyncStore.register(entity: entity, field: "membership", in: context)
        let baseline = try entityKey(model).flatMap { try LibrarySyncStore.projection($0, in: context) }
        let previous = baseline?["membership"] ?? nil
        let existing = previous.flatMap { prior in !adopting || register?.heads.contains(where: { $0.value == prior }) == true ? prior : nil }
            ?? register?.selected?.value
        values["membership"] = .some(try existing ?? encode(UUID().uuidString))
        let parent: String?
        switch model {
        case let episode as Episode: parent = episode.podcast.map { "podcast:\($0.podcastID)" }
        case let segment as AdSegment: parent = segment.episode.map { "episode:\($0.episodeID)" }
        case let annotation as Annotation: parent = annotation.episode.map { "episode:\($0.episodeID)" }
        default: parent = nil
        }
        if let parent, let membership = try LibrarySyncStore.register(entity: parent, field: "membership", in: context) {
            let previous = baseline?["parentMembership"] ?? nil
            let epoch = previous.flatMap { prior in !adopting || membership.heads.contains(where: { $0.value == prior }) ? prior : nil } ?? membership.selected?.value
            values["parentMembership"] = .some(epoch)
        }
    }

    private static func stageQueue(_ episode: Episode, entity: String, values: inout [String: Data?], in context: ModelContext) throws {
        let baseline = try LibrarySyncStore.projection("episode:\(episode.episodeID)", in: context)
        let before = baseline?["addedToQueueAt"] ?? nil
        let current = values["addedToQueueAt"] ?? nil
        let membership = try LibrarySyncStore.register(entity: entity, field: "queueMembership", in: context)
        if let current, let date = episode.addedToQueueAt {
            let priorGeneration = try (baseline?["queueMembership"] ?? nil).map { try JSONDecoder().decode(String.self, from: $0) }
            let existing = try priorGeneration ?? membership?.selected?.value.map { try JSONDecoder().decode(String.self, from: $0) }
            let generation = before == nil || existing == nil ? UUID().uuidString : existing!
            values["queueMembership"] = .some(try encode(generation))
            values["queuePosition"] = .some(try encode(LibraryQueuePosition(generation: generation, time: date.timeIntervalSince1970)))
            if before == current, let baseline {
                if let previous = baseline["queueMembership"] { values["queueMembership"] = .some(previous) }
                if let previous = baseline["queuePosition"] { values["queuePosition"] = .some(previous) }
            }
        } else {
            values["queueMembership"] = .some(nil); values["queuePosition"] = .some(nil)
        }
    }

    private static func group(_ keys: [String], as name: String, in object: inout [String: Any]) {
        var grouped: [String: Any] = [:]
        for key in keys { grouped[key] = object.removeValue(forKey: key) ?? NSNull() }
        object[name] = grouped
    }
    private static func dictionary(_ value: some Encodable) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: encode(value)) as? [String: Any] ?? [:]
    }
    private static func encode(_ value: some Encodable) throws -> Data { try TransferFiles.encoder().encode(value) }
}

extension LibrarySyncJournal {
    /// SwiftData merges the entire pending object graph into every fetch by
    /// default. Expanding a feed into thousands of field/outbox rows while
    /// issuing per-field fetches made an ordinary save quadratic and blocked
    /// the main thread until the iOS watchdog killed the app. This save-scoped
    /// index overlays pending rows on persisted-only lookups instead.
    final class SaveLookup {
        let context: ModelContext
        private var rows: [ObjectIdentifier: [String: any PersistentModel]] = [:]
        private var missing: [ObjectIdentifier: Set<String>] = [:]
        private var pendingFields: [String: [String: LibrarySyncField]] = [:]
        private var entityFields: [String: [LibrarySyncField]] = [:]
        private var identityIndex: [String: [String: [String: LibrarySyncField]]] = [:]
        private var indexedValues: [String: String] = [:]
        private let deleted: Set<PersistentIdentifier>
        private var projections: [String: [String: Data?]] = [:]

        func projection(_ key: String) throws -> [String: Data?]? {
            if let values = projections[key] { return values }
            guard let row = try find(key, request: FetchDescriptor<LibrarySyncProjection>(predicate: #Predicate { $0.key == key })) else { return nil }
            let values = try JSONDecoder().decode([String: Data?].self, from: row.valuesJSON)
            projections[key] = values
            return values
        }
        func rememberProjection(_ values: [String: Data?], key: String) { projections[key] = values }

        init(context: ModelContext, pending: [any PersistentModel]) {
            self.context = context
            deleted = Set(context.deletedModelsArray.map(\.persistentModelID))
            for model in pending where !deleted.contains(model.persistentModelID) {
                switch model {
                case let row as LibrarySyncField:
                    remember(row, key: row.key)
                    pendingFields[row.entityKey, default: [:]][row.key] = row
                case let row as LibrarySyncOutbox: remember(row, key: row.key)
                case let row as LibrarySyncProjection: remember(row, key: row.key)
                case let row as LibrarySyncAlias: remember(row, key: row.key)
                case let row as LibrarySyncLink: remember(row, key: row.key)
                default: break
                }
            }
        }
        func remember<Model: PersistentModel>(_ row: Model, key: String) {
            let type = ObjectIdentifier(Model.self)
            rows[type, default: [:]][key] = row
            missing[type]?.remove(key)
        }
        func find<Model: PersistentModel>(_ key: String, request: FetchDescriptor<Model>) throws -> Model? {
            let type = ObjectIdentifier(Model.self)
            if let row = rows[type]?[key] as? Model { return row }
            if missing[type]?.contains(key) == true { return nil }
            var request = request; request.includePendingChanges = false
            let row = try context.fetch(request).first { !deleted.contains($0.persistentModelID) }
            if let row { remember(row, key: key) }
            else { missing[type, default: []].insert(key) }
            return row
        }
        func fields(_ entity: String) throws -> [LibrarySyncField] {
            if let rows = entityFields[entity] { return rows }
            var request = FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.entityKey == entity })
            request.includePendingChanges = false
            var result = Dictionary(try context.fetch(request).filter { !deleted.contains($0.persistentModelID) }.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
            result.merge(pendingFields[entity] ?? [:], uniquingKeysWith: { _, pending in pending })
            let values = Array(result.values)
            entityFields[entity] = values
            for row in values { remember(row, key: row.key) }
            return values
        }
        func rememberField(_ row: LibrarySyncField) throws {
            remember(row, key: row.key)
            pendingFields[row.entityKey, default: [:]][row.key] = row
            if entityFields[row.entityKey] != nil,
               entityFields[row.entityKey]?.contains(where: { $0.key == row.key }) == false {
                entityFields[row.entityKey]?.append(row)
            }
            if identityIndex[row.field] != nil { try indexIdentity(row) }
        }
        private func indexIdentity(_ row: LibrarySyncField) throws {
            if let old = indexedValues.removeValue(forKey: row.key) { identityIndex[row.field]?[old]?.removeValue(forKey: row.key) }
            let register = try JSONDecoder().decode(ReplicaRegister.self, from: row.registerJSON)
            guard let data = register.selected?.value,
                  let value = try? JSONDecoder().decode(String.self, from: data) else { return }
            identityIndex[row.field, default: [:]][value, default: [:]][row.key] = row
            indexedValues[row.key] = value
        }
        func identityRows(field: String, value: String) throws -> [LibrarySyncField] {
            if identityIndex[field] == nil {
                identityIndex[field] = [:]
                var request = FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.field == field })
                request.includePendingChanges = false
                var candidates = Dictionary(try context.fetch(request).filter { !deleted.contains($0.persistentModelID) }.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
                for rows in pendingFields.values { for row in rows.values where row.field == field { candidates[row.key] = row } }
                for row in candidates.values { try indexIdentity(row) }
            }
            return Array(identityIndex[field]?[value]?.values ?? Dictionary<String, LibrarySyncField>().values)
        }
    }

    static func find<Model: PersistentModel>(_ key: String, request: FetchDescriptor<Model>, in context: ModelContext) throws -> Model? {
        if let lookup, lookup.context === context { return try lookup.find(key, request: request) }
        return try context.fetch(request).first
    }
    static func fields(_ entity: String, in context: ModelContext) throws -> [LibrarySyncField] {
        if let lookup, lookup.context === context { return try lookup.fields(entity) }
        return try context.fetch(FetchDescriptor<LibrarySyncField>(predicate: #Predicate { $0.entityKey == entity }))
    }
}
