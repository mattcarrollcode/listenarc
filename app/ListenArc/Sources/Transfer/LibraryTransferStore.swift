import Foundation
import SwiftData
import LibraryTransferCore

/// A durable receipt makes repeated imports idempotent and makes preference
/// application recoverable if the process exits immediately after the DB commit.
@Model final class LibraryTransferReceipt {
    @Attribute(.unique) var snapshotID: String
    var importedAt: Date
    var preferencesJSON: Data?
    var preferencesApplied: Bool
    var manifestSHA256: String?
    init(snapshotID: String, preferencesJSON: Data?, manifestSHA256: String? = nil) {
        self.snapshotID = snapshotID; importedAt = .now
        self.preferencesJSON = preferencesJSON; preferencesApplied = false
        self.manifestSHA256 = manifestSHA256
    }
}

@Model final class LibraryIdentity {
    @Attribute(.unique) var key: String
    var libraryID: String
    init() { key = "library"; libraryID = UUID().uuidString }
}

@MainActor enum LibraryTransferStore {
    struct Snapshot: Sendable {
        var manifest: LibraryManifest
        var sources: [String: URL]
        var directory: URL
    }
    enum ConflictPolicy: String, CaseIterable, Identifiable {
        case keepExisting, useBackup
        var id: String { rawValue }
        var title: String { self == .keepExisting ? "Keep this device’s episodes" : "Use backup’s episodes" }
    }
    struct ImportSummary {
        var podcastsAdded = 0
        var episodesAdded = 0
        var episodesReplaced = 0
        var episodesKept = 0
        var alreadyImported = false
        var message: String {
            if alreadyImported { return "This backup has already been imported. Nothing was changed." }
            return "Added \(podcastsAdded) shows and \(episodesAdded) episodes. Restored \(episodesReplaced) existing episodes; kept \(episodesKept) unchanged."
        }
    }

    static func identity(in context: ModelContext) throws -> UUID {
        if let identity = try context.fetch(FetchDescriptor<LibraryIdentity>()).first,
           let id = UUID(uuidString: identity.libraryID) { return id }
        let identity = LibraryIdentity(); context.insert(identity)
        try Persistence.saveRequired(context, operation: "Create library identity")
        return UUID(uuidString: identity.libraryID)!
    }

    /// This synchronous main-actor section snapshots models and hard-links audio
    /// before another mutation can run. Audio writes elsewhere use atomic rename.
    static func snapshot(context: ModelContext, defaults: UserDefaults = .standard) throws -> Snapshot {
        let directory = try workspace("Export")
        do {
            let libraryID = try identity(in: context)
            let podcasts = try context.fetch(FetchDescriptor<Podcast>())
            let episodes = try context.fetch(FetchDescriptor<Episode>())
            for podcast in podcasts { podcast.ensureStableID() }
            for episode in episodes {
                episode.ensureIdentity()
                for ad in episode.adSegments where ad.transferID == nil { ad.transferID = UUID().uuidString }
                for chapter in episode.chapters where chapter.transferID == nil { chapter.transferID = UUID().uuidString }
                for annotation in episode.annotations where annotation.transferID == nil { annotation.transferID = UUID().uuidString }
            }
            try Persistence.saveRequired(context, operation: "Checkpoint library for backup")
            var sources: [String: URL] = [:]
            for episode in episodes where episode.localFileName != nil {
                guard let source = episode.verifiedLocalURL else { throw TransferError.missingAudio }
                try TransferFiles.regularFile(source)
                let target = directory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.linkItem(at: source, to: target)
                sources[episode.episodeID] = target
            }
            return Snapshot(manifest: LibraryManifest(libraryID: libraryID,
                podcasts: podcasts.map(PortablePodcast.init), episodes: episodes.map(PortableEpisode.init),
                preferences: preferences(defaults)), sources: sources, directory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static func workspace(_ kind: String, sessionID: String = UUID().uuidString) throws -> URL {
        let directory = URL.applicationSupportDirectory.appending(path: "LibraryTransfer/\(kind)/\(sessionID)")
        #if os(iOS)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                              attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        #else
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #endif
        var protected = directory
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try protected.setResourceValues(values)
        return directory
    }

    static let storage = TransferStorage(root: URL.applicationSupportDirectory.appending(path: "LibraryTransfer"))

    struct SavedBackup: Identifiable {
        var url: URL
        var createdAt: Date
        var isRecovery: Bool
        var bytes: Int64
        var id: URL { url }
    }

    static func savedBackups() -> [SavedBackup] {
        var result: [SavedBackup] = []
        for kind in ["Backups", "Recovery"] {
            let root = URL.applicationSupportDirectory.appending(path: "LibraryTransfer/\(kind)")
            for directory in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? [] {
                guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { continue }
                let file = directory.appendingPathComponent(kind == "Backups" ? "ListenArc.listenarcbackup" : "Before-import.listenarcbackup")
                guard let values = try? file.resourceValues(forKeys: [.creationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                result.append(SavedBackup(url: file, createdAt: values.creationDate ?? .distantPast,
                    isRecovery: kind == "Recovery", bytes: Int64(values.fileSize ?? 0)))
            }
        }
        return result.sorted { $0.createdAt > $1.createdAt }
    }

    static func preferences(_ defaults: UserDefaults) -> PortablePreferences {
        var result = PortablePreferences()
        for key in PortablePreferences.boolKeys {
            if let value = defaults.object(forKey: key) as? Bool { result.booleans[key] = value }
        }
        for key in PortablePreferences.stringKeys {
            if let value = defaults.string(forKey: key) { result.strings[key] = value }
        }
        for key in PortablePreferences.numberKeys {
            if let value = defaults.object(forKey: key) as? Double { result.numbers[key] = value }
        }
        result.skippedSecondsByDay = defaults.dictionary(forKey: PlaybackStats.key) as? [String: Double] ?? [:]
        result.statisticsComponents = PlaybackStats.syncComponents(defaults: defaults)
        result.watchDeclinedEpisodeIDs = defaults.stringArray(forKey: "watchDeclinedEpisodeIDs") ?? []
        return result
    }

    static func replayPreferences(context: ModelContext, defaults: UserDefaults = .standard) throws {
        let receipts = try context.fetch(FetchDescriptor<LibraryTransferReceipt>(
            predicate: #Predicate { !$0.preferencesApplied }, sortBy: [SortDescriptor(\.importedAt)]))
        for receipt in receipts {
            if let data = receipt.preferencesJSON {
                let value = try JSONDecoder().decode(PortablePreferences.self, from: data)
                try value.validate()
                for (key, value) in value.booleans { defaults.set(value, forKey: key) }
                for (key, value) in value.strings { defaults.set(value, forKey: key) }
                for (key, value) in value.numbers { defaults.set(value, forKey: key) }
                // Restore a baseline, never sum totals from repeated archives.
                defaults.set(value.skippedSecondsByDay, forKey: PlaybackStats.key)
                var components = value.statisticsComponents
                if components == nil {
                    var baseline = LibraryStatisticsComponent(); baseline.positive = value.skippedSecondsByDay
                    components = ["baseline-archive-\(receipt.snapshotID)": baseline]
                }
                defaults.set(try TransferFiles.encoder().encode(components ?? [:]), forKey: PlaybackStats.componentsKey)
                defaults.set(value.watchDeclinedEpisodeIDs, forKey: "watchDeclinedEpisodeIDs")
            }
            receipt.preferencesApplied = true
            try Persistence.saveRequired(context, operation: "Apply restored settings")
        }
    }

    static func conflictCount(_ manifest: LibraryManifest, context: ModelContext) throws -> Int {
        let podcasts = try context.fetch(FetchDescriptor<Podcast>())
        let feeds = try uniqueIndex(podcasts, by: \.feedURL)
        let podcastIDs = try uniqueIndex(podcasts, by: \.podcastID)
        var mapping: [String: Podcast] = [:]
        for source in manifest.podcasts {
            if let id = source.stableID {
                let byID = podcastIDs[id], byFeed = feeds[source.feedURL]
                guard byID == nil || byFeed == nil || byID === byFeed else {
                    throw TransferError.invalid("conflicting feed aliases")
                }
                if let existing = byID ?? byFeed { mapping[id] = existing }
            }
        }
        let episodes = try context.fetch(FetchDescriptor<Episode>())
        let episodeIDs = try uniqueIndex(episodes, by: \.episodeID)
        let publisherIDs = try uniqueIndex(episodes.filter { $0.podcast != nil }, by: {
            Episode.publisherKey(podcastID: $0.podcast?.podcastID ?? "", guid: $0.guid)
        })
        return try manifest.episodes.filter { source in
            let byID = source.internalID.flatMap { episodeIDs[$0] }
            let byPublisher = source.podcastID.flatMap { mapping[$0] }.flatMap {
                publisherIDs[Episode.publisherKey(podcastID: $0.podcastID, guid: source.guid)]
            }
            guard byID == nil || byPublisher == nil || byID === byPublisher else {
                throw TransferError.invalid("conflicting episode aliases")
            }
            return byID != nil || byPublisher != nil
        }.count
    }

    /// No awaits: model graph + receipt commit atomically. Audio has already been
    /// assembled under new random filenames, so failed saves cannot overwrite a
    /// file referenced by the previous library. Call only after workers drain.
    static func apply(_ manifest: LibraryManifest, audioFiles: [String: String], context: ModelContext,
                      policy: ConflictPolicy, restorePreferences: Bool, manifestSHA256: String? = nil) throws -> ImportSummary {
        try manifest.validate()
        let snapshotID = manifest.snapshotID.uuidString
        let digest = try manifestSHA256 ?? TransferFiles.digest(TransferFiles.encoder().encode(manifest))
        if let prior = try context.fetch(FetchDescriptor<LibraryTransferReceipt>(predicate: #Predicate { $0.snapshotID == snapshotID })).first {
            guard prior.manifestSHA256 == nil || prior.manifestSHA256 == digest else {
                throw TransferError.invalid("snapshot identity reused with different contents")
            }
            return ImportSummary(alreadyImported: true)
        }
        // Establish a clean rollback boundary for unrelated UI edits first.
        try Persistence.saveRequired(context, operation: "Save library before import")
        var summary = ImportSummary()
        do {
            let podcasts = try context.fetch(FetchDescriptor<Podcast>())
            let episodes = try context.fetch(FetchDescriptor<Episode>())
            if podcasts.isEmpty && episodes.isEmpty {
                let identity = try context.fetch(FetchDescriptor<LibraryIdentity>()).first ?? LibraryIdentity()
                if identity.modelContext == nil { context.insert(identity) }
                identity.libraryID = manifest.libraryID.uuidString
            }
            var podcastsByID = try uniqueIndex(podcasts, by: \.podcastID)
            var podcastsByFeed = try uniqueIndex(podcasts, by: \.feedURL)
            var episodesByID = try uniqueIndex(episodes, by: \.episodeID)
            var episodesByPublisher: [String: Episode] = [:]
            for episode in episodes {
                if let parent = episode.podcast {
                    let key = Episode.publisherKey(podcastID: parent.podcastID, guid: episode.guid)
                    guard episodesByPublisher.updateValue(episode, forKey: key) == nil else {
                        throw TransferError.invalid("duplicate local publisher identity")
                    }
                }
            }
            var podcastMap: [String: Podcast] = [:]
            var episodeMap: [String: String] = [:]
            for source in manifest.podcasts {
                guard let id = source.stableID else { throw TransferError.invalid("missing podcast identity") }
                let byID = podcastsByID[id], byFeed = podcastsByFeed[source.feedURL]
                guard byID == nil || byFeed == nil || byID === byFeed else {
                    throw TransferError.invalid("conflicting feed aliases")
                }
                let existing = byID ?? byFeed
                let target = existing ?? Podcast(feedURL: source.feedURL, title: source.title)
                if existing == nil {
                    context.insert(target); source.apply(to: target); summary.podcastsAdded += 1
                } else if policy == .useBackup {
                    let localID = target.podcastID
                    // A URL collision with another local show must not invoke
                    // SwiftData's implicit unique-attribute upsert.
                    guard podcastsByFeed[source.feedURL].map({ $0 === target }) ?? true else {
                        throw TransferError.invalid("conflicting feed aliases")
                    }
                    podcastsByFeed.removeValue(forKey: target.feedURL)
                    source.apply(to: target); target.stableID = localID
                }
                podcastsByFeed[target.feedURL] = target
                podcastsByID[target.podcastID] = target
                podcastMap[id] = target
            }
            for source in manifest.episodes {
                guard let id = source.internalID else { throw TransferError.invalid("missing episode identity") }
                let parent = source.podcastID.flatMap { podcastMap[$0] }
                let publisherKey = parent.map { Episode.publisherKey(podcastID: $0.podcastID, guid: source.guid) }
                let byID = episodesByID[id]
                let byPublisher = publisherKey.flatMap { episodesByPublisher[$0] }
                guard byID == nil || byPublisher == nil || byID === byPublisher else {
                    throw TransferError.invalid("conflicting episode aliases")
                }
                let existing = byID ?? byPublisher
                if let existing, policy == .keepExisting {
                    episodeMap[id] = existing.episodeID; summary.episodesKept += 1; continue
                }
                let target = existing ?? Episode(guid: source.guid, title: source.title, pubDate: source.pubDate,
                                                duration: source.duration, enclosureURL: source.enclosureURL)
                let localID = existing?.episodeID ?? id
                // A restored GUID/parent can change this index. Leaving the old
                // key would make a later source row overwrite this episode again.
                if let existing, let oldParent = existing.podcast {
                    episodesByPublisher.removeValue(forKey: Episode.publisherKey(podcastID: oldParent.podcastID, guid: existing.guid))
                }
                if existing == nil { context.insert(target); summary.episodesAdded += 1 }
                else { summary.episodesReplaced += 1 }
                for ad in Array(target.adSegments) { context.delete(ad) }
                for chapter in Array(target.chapters) { context.delete(chapter) }
                // Preserve local ground truth absent from the backup, even when
                // the user chooses its playback/preparation state.
                let localAnnotations = target.annotations.map(PortableAnnotation.init)
                for annotation in Array(target.annotations) { context.delete(annotation) }
                source.apply(to: target)
                target.internalID = localID; target.podcast = parent
                target.publisherIdentity = parent.map { Episode.publisherKey(podcastID: $0.podcastID, guid: target.guid) }
                target.localFileName = audioFiles[id]
                if source.localFileName != nil, target.localFileName == nil { throw TransferError.missingAudio }
                target.preparationGeneration = UUID().uuidString
                target.preparationRetryNotBefore = nil
                target.lastFailedAt = nil; target.preparationFailureCount = nil
                target.chapterRetryAfter = nil; target.chapterFailureCount = nil
                target.analysisRetryAfter = target.analysisDegradation == "inference_failed" ? .now : nil
                target.analysisRetryCount = nil
                if target.localFileName == nil || target.processing != .ready || !target.artifactState.analysisIsCurrent {
                    target.processing = target.preparationRequestedAt != nil || target.addedToQueueAt != nil ? .paused : .none
                }
                for value in source.adSegments {
                    let model = AdSegment(start: value.start, end: value.end)
                    value.apply(to: model); model.episode = target; context.insert(model)
                }
                for value in source.chapters {
                    let model = Chapter(start: value.start, title: value.title)
                    value.apply(to: model); model.episode = target; context.insert(model)
                }
                let incomingIDs = Set(source.annotations.compactMap(\.transferID))
                for value in source.annotations + localAnnotations.filter({ $0.transferID == nil || !incomingIDs.contains($0.transferID!) }) {
                    let model = Annotation(start: value.start, end: value.end, kind: value.kind)
                    value.apply(to: model); model.episode = target; context.insert(model)
                }
                episodeMap[id] = localID
                episodesByID[localID] = target
                if let publisherKey { episodesByPublisher[publisherKey] = target }
            }
            var preferences = manifest.preferences
            preferences.watchDeclinedEpisodeIDs = preferences.watchDeclinedEpisodeIDs.compactMap { episodeMap[$0] }
            let encoded = restorePreferences ? try TransferFiles.encoder().encode(preferences) : nil
            context.insert(LibraryTransferReceipt(snapshotID: snapshotID, preferencesJSON: encoded, manifestSHA256: digest))
            try Persistence.saveRequired(context, operation: "Import complete library")
        } catch {
            context.rollback()
            throw error
        }
        // Preference replay is separately recoverable; a failure here must not
        // report that the committed database import was rolled back.
        try? replayPreferences(context: context)
        return summary
    }

    private static func uniqueIndex<Value>(_ values: [Value], by key: (Value) -> String) throws -> [String: Value] {
        var result: [String: Value] = [:]
        for value in values {
            guard result.updateValue(value, forKey: key(value)) == nil else {
                throw TransferError.invalid("duplicate local identity; the library must be repaired before import")
            }
        }
        return result
    }
}
