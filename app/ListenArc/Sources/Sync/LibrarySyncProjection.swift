import Foundation
import SwiftData
import LibraryTransferCore

extension LibrarySyncStore {
    /// The coordinator drains workers before this short transaction. Active
    /// playback is excluded and remains pending until its next idle window.
    @discardableResult static func materialize(in context: ModelContext, audioFiles: [String: String] = [:],
                                               requireAudio: Bool = true, protecting: Set<String> = [], limit: Int = 16, entities: [String]? = nil) throws -> Int {
        let order = ["podcast": 0, "episode": 1, "ad": 2, "annotation": 3]
        let pending = try (entities ?? self.pending(in: context)).sorted {
            let a = order[String($0.split(separator: ":").first ?? "")] ?? 4
            let b = order[String($1.split(separator: ":").first ?? "")] ?? 4
            return a == b ? $0 < $1 : a < b
        }
        var applied = 0
        try transaction(context, operation: "Apply shared library changes") {
            for key in pending {
                if applied >= limit { break }
                let entity = try canonical(key, in: context)
                let values = try values(entity, in: context)
                let done: Bool
                switch entity.split(separator: ":", maxSplits: 1).first {
                case "podcast": done = try applyPodcast(entity, values: values, protecting: protecting, in: context)
                case "episode": done = try applyEpisode(entity, values: values, audioFiles: audioFiles, requireAudio: requireAudio, protecting: protecting, in: context)
                case "ad": done = try applyAd(entity, values: values, protecting: protecting, in: context)
                case "annotation": done = try applyAnnotation(entity, values: values, protecting: protecting, in: context)
                case "preferences", "statistics", "statistics-baseline", "chapter": done = true
                default: throw TransferError.invalid("unknown shared record kind")
                }
                if done { try setLocalData(nil, key: "pending:\(key)", in: context); applied += 1 }
            }
            // UserDefaults is a replayable projection. Persist this flag in the
            // same transaction, then clear it only after mirroring succeeds.
            if pending.contains("preferences") || pending.contains("statistics") {
                try setLocalData(Data([1]), key: "preferences-needs-replay", in: context)
            }
        }
        try replaySharedPreferences(in: context)
        return applied
    }

    static func replaySharedPreferences(in context: ModelContext, defaults: UserDefaults = .standard) throws {
        guard try localData("preferences-needs-replay", in: context) != nil else { return }
        let preferences = try values("preferences", in: context)
        for key in PortablePreferences.boolKeys {
            if let value: Bool = try decode(key, from: preferences) { defaults.set(value, forKey: key) }
        }
        for key in PortablePreferences.stringKeys {
            if let value: String = try decode(key, from: preferences) { defaults.set(value, forKey: key) }
        }
        for key in PortablePreferences.numberKeys {
            if let value: Double = try decode(key, from: preferences), value.isFinite, (0.5...4).contains(value) { defaults.set(value, forKey: key) }
        }
        let fields = try values("statistics", in: context)
        var components: [String: LibraryStatisticsComponent] = [:]
        for key in fields.keys { if let value: LibraryStatisticsComponent = try decode(key, from: fields) { components[key] = value } }
        try PlaybackStats.applySyncComponents(components, defaults: defaults)
        try transaction(context, operation: "Checkpoint shared preferences") {
            try setProjection(preferences, key: "preferences", in: context)
            for (author, component) in PlaybackStats.syncComponents(defaults: defaults) {
                try setProjection([author: try TransferFiles.encoder().encode(component)], key: "statistics:\(author)", in: context)
            }
            try setLocalData(nil, key: "preferences-needs-replay", in: context)
        }
    }

    static func podcast(_ entity: String, in context: ModelContext) throws -> Podcast? {
        let ids = try identities(entity, in: context).map { String($0.dropFirst("podcast:".count)) }
        var result: Podcast?
        for id in ids {
            if let found = try context.fetch(FetchDescriptor<Podcast>(predicate: #Predicate { $0.stableID == id })).first {
                guard result == nil || result === found else { throw TransferError.invalid("ambiguous local podcast identity") }
                result = found
            }
        }
        return result
    }

    static func episode(_ entity: String, in context: ModelContext) throws -> Episode? {
        let ids = try identities(entity, in: context).map { String($0.dropFirst("episode:".count)) }
        var result: Episode?
        for id in ids {
            if let found = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.internalID == id })).first {
                guard result == nil || result === found else { throw TransferError.invalid("ambiguous local episode identity") }
                result = found
            }
        }
        return result
    }

    private static func applyPodcast(_ initial: String, values initialValues: [String: Data?], protecting: Set<String>, in context: ModelContext) throws -> Bool {
        guard initialValues.keys.contains("membership") else { return false }
        var entity = initial, values = initialValues
        var model = try podcast(entity, in: context)
        if let feed: String = try decode("feedURL", from: values) {
            let matching = try context.fetch(FetchDescriptor<Podcast>(predicate: #Predicate { $0.feedURL == feed })).first
            if let matching {
                guard model == nil || model === matching else { throw TransferError.invalid("conflicting podcast aliases") }
                entity = try unify(entity, "podcast:\(matching.podcastID)", in: context)
                values = try self.values(entity, in: context); model = matching
            }
        }
        if values["membership"] ?? nil == nil {
            if let model {
                guard !model.episodes.contains(where: { protecting.contains($0.episodeID) }) else { return false }
                context.delete(model)
            }
            return true
        }
        guard let feed: String = try decode("feedURL", from: values), !feed.isEmpty,
              let _: String = try decode("title", from: values), values.keys.contains("addedAt") else { return false }
        let target = model ?? Podcast(feedURL: feed, title: "")
        if model == nil { target.stableID = String(entity.dropFirst("podcast:".count)); context.insert(target) }
        var portable: PortablePodcast = try patched(PortablePodcast(target), values: values)
        portable.stableID = target.podcastID
        portable.lastRefreshedAt = target.lastRefreshedAt; portable.feedETag = target.feedETag; portable.feedLastModified = target.feedLastModified
        try LibraryManifest(libraryID: UUID(), podcasts: [portable], episodes: [], preferences: .init()).validate()
        portable.apply(to: target)
        try LibrarySyncJournal.captureProjection(target, in: context)
        return true
    }

    private static func applyEpisode(_ initial: String, values initialValues: [String: Data?], audioFiles: [String: String],
                                     requireAudio: Bool, protecting: Set<String>, in context: ModelContext) throws -> Bool {
        guard initialValues.keys.contains("membership") else { return false }
        var entity = initial, values = initialValues
        var model = try episode(entity, in: context)
        var parent: Podcast?
        if let parentID: String = try decode("podcastID", from: values) {
            let parentEntity = try canonical("podcast:\(parentID)", in: context)
            let parentValues = try self.values(parentEntity, in: context)
            if parentValues.keys.contains("membership"), parentValues["membership"] ?? nil == nil {
                if let model { guard !protecting.contains(model.episodeID) else { return false }; context.delete(model) }
                return true
            }
            guard let found = try podcast(parentEntity, in: context) else { return false }
            parent = found
            if try !parentMatches(values, parent: parentEntity, in: context) {
                if let model { guard !protecting.contains(model.episodeID) else { return false }; context.delete(model) }
                return true // Belongs to a retired parent membership.
            }
            if let guid: String = try decode("guid", from: values) {
                let matches = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.guid == guid })).filter { $0.podcast === found }
                guard matches.count <= 1 else { throw TransferError.invalid("ambiguous publisher GUID") }
                if let matching = matches.first {
                    guard model == nil || model === matching else { throw TransferError.invalid("conflicting episode aliases") }
                    entity = try unify(entity, "episode:\(matching.episodeID)", in: context)
                    values = try self.values(entity, in: context); model = matching
                }
            }
        }
        if let model, protecting.contains(model.episodeID) { return false }
        if values["membership"] ?? nil == nil { if let model { context.delete(model) }; return true }
        guard let guid: String = try decode("guid", from: values),
              let title: String = try decode("title", from: values),
              let date: Date = try decode("pubDate", from: values),
              let duration: Double = try decode("duration", from: values),
              let enclosure: String = try decode("enclosureURL", from: values) else { return false }
        let target = model ?? Episode(guid: guid, title: title, pubDate: date, duration: duration, enclosureURL: enclosure)
        var prepared: [String: Any] = try object(values["prepared"] ?? nil) ?? [:]
        let expectedDigest = prepared["audioSHA256"] as? String
        let audio = try audioContent(entity, in: context)
        let availableFile = audioFiles[entity] ?? audioFiles[initial]
        let needsAudio = requireAudio && audio != nil && availableFile == nil
            && !(target.audioSHA256 == audio?.sha256 && target.verifiedLocalURL != nil)
        // A device without a download can still receive the transcript and
        // logical provenance. Do not replace an existing download's coherent
        // prepared result until the matching replacement bytes are ready.
        let defersPrepared = expectedDigest != nil && target.localFileName != nil
            && target.audioSHA256 != expectedDigest && availableFile == nil
        if defersPrepared { prepared = [:] }
        if model == nil { target.internalID = String(entity.dropFirst("episode:".count)); context.insert(target) }
        var portable: PortableEpisode = try patched(PortableEpisode(target), values: values, extra: prepared)
        portable.internalID = target.episodeID; portable.podcastID = parent?.podcastID
        portable.publisherIdentity = parent.map { Episode.publisherKey(podcastID: $0.podcastID, guid: guid) }
        portable.localFileName = availableFile ?? target.localFileName
        if availableFile != nil { portable.audioSHA256 = audio?.sha256 }
        else if target.localFileName != nil { portable.audioSHA256 = target.audioSHA256 }
        portable.processingRaw = target.processingRaw
        portable.preparationGeneration = target.preparationGeneration
        if let epoch: String = try decode("queueMembership", from: values),
           let position: LibraryQueuePosition = try decode("queuePosition", from: values), position.generation == epoch, position.time.isFinite {
            portable.addedToQueueAt = Date(timeIntervalSince1970: position.time)
        } else if values.keys.contains("queueMembership") { portable.addedToQueueAt = nil }
        let progress = try object(values["progress"] ?? nil)
        let progressAsset = progress?["assetIdentity"] as? String
        let resultingAsset = portable.audioSHA256.map { "sha256:\($0)" } ?? target.currentAssetIdentity
        if progressAsset == nil || progressAsset != resultingAsset {
            portable.playPosition = target.playPosition; portable.isPlayed = target.isPlayed; portable.playedAt = target.playedAt
        }
        // Validation uses portable logical state; local filenames are not wire
        // authority and a pending asset never passes as an available download.
        var validation = portable; validation.localFileName = nil
        validation.annotations = []; validation.adSegments = portable.adSegments; validation.chapters = portable.chapters
        try LibraryManifest(libraryID: UUID(), podcasts: parent.map { [PortablePodcast($0)] } ?? [], episodes: [validation], preferences: .init()).validate()
        portable.apply(to: target); target.podcast = parent
        if !prepared.isEmpty { try replacePreparedChildren(portable, episode: target, in: context) }
        if target.artifactState.chaptersAreCurrent { target.processing = .ready }
        else if availableFile != nil || model == nil { target.processing = .none }
        try LibrarySyncJournal.captureProjection(target, in: context)
        return !needsAudio && !defersPrepared
    }

    private static func replacePreparedChildren(_ portable: PortableEpisode, episode: Episode, in context: ModelContext) throws {
        let incoming = Set(portable.adSegments.compactMap(\.transferID))
        for row in episode.adSegments where row.source != .user && row.override == .none && !incoming.contains(row.transferID ?? "") { context.delete(row) }
        for item in portable.adSegments {
            let existing = episode.adSegments.first { $0.transferID == item.transferID }
            if let existing, existing.override != .none { continue }
            let target = existing ?? AdSegment(start: item.start, end: item.end)
            if existing == nil { context.insert(target); target.episode = episode }
            item.apply(to: target); try LibrarySyncJournal.captureProjection(target, in: context)
        }
        let chapters = Set(portable.chapters.compactMap(\.transferID))
        for row in episode.chapters where !chapters.contains(row.transferID ?? "") { context.delete(row) }
        for item in portable.chapters {
            let existing = episode.chapters.first { $0.transferID == item.transferID }
            let target = existing ?? Chapter(start: item.start, title: item.title)
            if existing == nil { context.insert(target); target.episode = episode }
            item.apply(to: target)
        }
    }

    private static func applyAd(_ entity: String, values: [String: Data?], protecting: Set<String>, in context: ModelContext) throws -> Bool {
        let id = String(entity.dropFirst("ad:".count))
        let target = try context.fetch(FetchDescriptor<AdSegment>(predicate: #Predicate { $0.transferID == id })).first
        if let target, protecting.contains(target.episode?.episodeID ?? "") { return false }
        guard values.keys.contains("membership") else { return false }
        if values["membership"] ?? nil == nil { if let target { context.delete(target) }; return true }
        guard let parentID: String = try decode("episodeID", from: values) else { return false }
        if try retired("episode:\(parentID)", in: context) { if let target { context.delete(target) }; return true }
        guard let parent = try episode("episode:\(parentID)", in: context),
              !protecting.contains(parent.episodeID), values.keys.contains("bounds") else { return false }
        if try !parentMatches(values, parent: "episode:\(parentID)", in: context) { return true }
        let base = target ?? AdSegment(start: 0, end: 1)
        var portable: PortableAdSegment = try patched(PortableAdSegment(base), values: values)
        portable.transferID = id
        guard portable.start.isFinite, portable.end.isFinite, portable.start >= 0, portable.end > portable.start,
              (0...2).contains(portable.sourceRaw), (0...2).contains(portable.overrideRaw) else { throw TransferError.invalid("invalid synchronized ad") }
        // Pure generated rows are selected by the prepared group, never by an
        // independently arriving stale detection run.
        if portable.sourceRaw != SegmentSource.user.rawValue && portable.overrideRaw == 0 { return true }
        if target == nil { context.insert(base); base.episode = parent }
        portable.apply(to: base); try LibrarySyncJournal.captureProjection(base, in: context)
        try LibrarySyncJournal.captureProjection(parent, in: context)
        return true
    }

    private static func applyAnnotation(_ entity: String, values: [String: Data?], protecting: Set<String>, in context: ModelContext) throws -> Bool {
        let id = String(entity.dropFirst("annotation:".count))
        let target = try context.fetch(FetchDescriptor<Annotation>(predicate: #Predicate { $0.transferID == id })).first
        if let target, protecting.contains(target.episode?.episodeID ?? "") { return false }
        guard values.keys.contains("membership") else { return false }
        if values["membership"] ?? nil == nil { if let target { context.delete(target) }; return true }
        guard let parentID: String = try decode("episodeID", from: values) else { return false }
        if try retired("episode:\(parentID)", in: context) { if let target { context.delete(target) }; return true }
        guard let parent = try episode("episode:\(parentID)", in: context),
              !protecting.contains(parent.episodeID), values.keys.contains("bounds") else { return false }
        if try !parentMatches(values, parent: "episode:\(parentID)", in: context) { return true }
        let base = target ?? Annotation(start: 0, end: 1, kind: "missed_ad")
        var portable: PortableAnnotation = try patched(PortableAnnotation(base), values: values)
        portable.transferID = id
        guard portable.start.isFinite, portable.end.isFinite, portable.start >= 0, portable.end > portable.start else { throw TransferError.invalid("invalid synchronized correction") }
        if target == nil { context.insert(base); base.episode = parent }
        portable.apply(to: base); try LibrarySyncJournal.captureProjection(base, in: context)
        return true
    }

    private static func parentMatches(_ values: [String: Data?], parent: String, in context: ModelContext) throws -> Bool {
        guard let expected = values["parentMembership"] ?? nil else { return true }
        guard let register = try register(entity: parent, field: "membership", in: context), register.selected?.value != nil else { return false }
        return register.heads.contains { $0.value == expected }
    }

    static func retired(_ entity: String, in context: ModelContext) throws -> Bool {
        let values = try values(entity, in: context)
        if values.keys.contains("membership"), values["membership"] ?? nil == nil { return true }
        if entity.hasPrefix("episode:"), let parent: String = try decode("podcastID", from: values) {
            return try retired("podcast:\(parent)", in: context) || !parentMatches(values, parent: "podcast:\(parent)", in: context)
        }
        return false
    }

    private static func patched<T: Codable>(_ base: T, values: [String: Data?], extra: [String: Any] = [:]) throws -> T {
        var object = try JSONSerialization.jsonObject(with: TransferFiles.encoder().encode(base)) as? [String: Any] ?? [:]
        let excluded: Set<String> = ["membership", "parentMembership", "queueMembership", "queuePosition", "audio", "prepared", "stableID", "internalID", "publisherIdentity", "episodeID"]
        for (key, data) in values where !excluded.contains(key) {
            let value = try data.map { try JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) } ?? NSNull()
            if ["progress", "bounds"].contains(key), let group = value as? [String: Any] { object.merge(group) { _, new in new } }
            else { object[key] = value }
        }
        object.merge(extra) { _, new in new }
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: object, options: .sortedKeys))
    }

    private static func object(_ data: Data?) throws -> [String: Any]? {
        guard let data else { return nil }
        return try JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
