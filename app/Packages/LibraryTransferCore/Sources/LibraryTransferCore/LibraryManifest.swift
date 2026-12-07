import Foundation
import CryptoKit

extension PortableEpisode {
    public mutating func bindAudioDigest(_ digest: String, previousIdentity: String) throws {
        guard LibraryManifest.validDigest(digest) else { throw TransferError.invalid("invalid audio digest") }
        audioSHA256 = digest
        let identity = "sha256:\(digest)"
        let previousAnalysis = analysisAssetIdentity
        if analysisAssetIdentity == previousIdentity { analysisAssetIdentity = identity }
        if transcriptCheckpointAsset == previousIdentity { transcriptCheckpointAsset = identity }
        for index in adSegments.indices where adSegments[index].assetIdentity == previousIdentity
            || (adSegments[index].assetIdentity == nil && (previousAnalysis == nil || previousAnalysis == previousIdentity)) {
            adSegments[index].assetIdentity = identity
        }
        for index in annotations.indices where annotations[index].capturedAssetIdentity == previousIdentity {
            annotations[index].capturedAssetIdentity = identity
        }
        if let data = chapterLedgerJSON,
           var ledger = try JSONSerialization.jsonObject(with: data) as? [String: Any],
           ledger["inputKey"] as? String == previousIdentity {
            ledger["inputKey"] = identity
            chapterLedgerJSON = try JSONSerialization.data(withJSONObject: ledger, options: [.sortedKeys])
        }
    }
}

public enum TransferError: Error, LocalizedError, Equatable {
    case invalid(String)
    case unsupportedVersion(Int)
    case missingAudio
    case wrongKeyOrDamagedArchive
    case insufficientSpace

    public var errorDescription: String? {
        switch self {
        case .invalid(let reason): return "The backup could not be verified: \(reason)."
        case .unsupportedVersion(let version): return "This backup uses format \(version). Update ListenArc before importing it."
        case .missingAudio: return "A downloaded audio file is missing or changed. No complete backup was created."
        case .wrongKeyOrDamagedArchive: return "The recovery key is incorrect or the backup is damaged."
        case .insufficientSpace: return "There is not enough free space to stage this transfer."
        }
    }
}

public struct PortablePreferences: Codable, Equatable, Sendable {
    public var booleans: [String: Bool] = [:]
    public var strings: [String: String] = [:]
    public var numbers: [String: Double] = [:]
    public var skippedSecondsByDay: [String: Double] = [:]
    public var statisticsComponents: [String: LibraryStatisticsComponent]?
    public var watchDeclinedEpisodeIDs: [String] = []
    public init() {}
    public static let boolKeys: Set<String> = [
        "autoPrepareQueuedEpisodes", "prepareOnlyWhileCharging", "addToQueueTop",
        "skipAds", "skipModelBlocks", "transcriptChapterIndexExpanded", "hasSeenWelcome"
    ]
    /// `selectedTab` (and `skipModelBlocks` above) are no longer written but
    /// stay allowed so older archives still validate. Playlists travel as JSON
    /// text, the app's skip types as their bit set in text.
    public static let stringKeys: Set<String> = [
        "playedRetention", "selectedTab", "playlists.v1", "pinnedPlaylist", "skipTypes"]
    public static let numberKeys: Set<String> = ["defaultRate"]
    public func validate() throws {
        guard Set(booleans.keys).isSubset(of: Self.boolKeys),
              Set(strings.keys).isSubset(of: Self.stringKeys),
              Set(numbers.keys).isSubset(of: Self.numberKeys),
              numbers.values.allSatisfy({ $0.isFinite && $0 >= 0.5 && $0 <= 4 }),
              skippedSecondsByDay.count <= 366,
              skippedSecondsByDay.values.allSatisfy({ $0.isFinite && $0 >= 0 }),
              watchDeclinedEpisodeIDs.count <= 100_000 else {
            throw TransferError.invalid("invalid preferences")
        }
        guard (statisticsComponents?.count ?? 0) <= 128 else { throw TransferError.invalid("too many statistics authors") }
        for component in statisticsComponents?.values ?? [:].values {
            var checked = LibraryStatisticsComponent(); try checked.merge(component)
        }
    }
}

public struct AudioChunk: Codable, Equatable, Hashable, Sendable {
    public var sha256: String
    public var byteCount: Int
    public init(sha256: String, byteCount: Int) { self.sha256 = sha256; self.byteCount = byteCount }
}

public struct PortableAudio: Codable, Equatable, Sendable {
    public var episodeID: String
    public var sha256: String
    public var byteCount: Int64
    public var fileExtension: String
    public var chunks: [AudioChunk]
    public init(episodeID: String, sha256: String, byteCount: Int64, fileExtension: String, chunks: [AudioChunk]) {
        self.episodeID = episodeID; self.sha256 = sha256; self.byteCount = byteCount
        self.fileExtension = fileExtension; self.chunks = chunks
    }
    public var fileName: String { "\(sha256).\(fileExtension)" }
}

public struct LibraryManifest: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public var version = currentVersion
    public var snapshotID: UUID
    public var libraryID: UUID
    public var createdAt: Date
    public var podcasts: [PortablePodcast]
    public var episodes: [PortableEpisode]
    public var preferences: PortablePreferences
    public var audio: [PortableAudio] = []
    public var watchReconciled = false

    public init(libraryID: UUID, podcasts: [PortablePodcast], episodes: [PortableEpisode], preferences: PortablePreferences) {
        snapshotID = UUID(); self.libraryID = libraryID; createdAt = .now
        self.podcasts = podcasts; self.episodes = episodes; self.preferences = preferences
    }
    public var audioBytes: Int64 { audio.reduce(0) { $0 + $1.byteCount } }
    public var uniqueChunks: [AudioChunk] {
        var seen = Set<String>()
        return audio.flatMap(\.chunks).filter { seen.insert($0.sha256).inserted }
    }
    public static func validDigest(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    public func validate() throws {
        guard version == Self.currentVersion else { throw TransferError.unsupportedVersion(version) }
        guard podcasts.count <= 20_000, episodes.count <= 100_000, audio.count <= episodes.count else {
            throw TransferError.invalid("library exceeds supported record count")
        }
        let podcastIDs = podcasts.compactMap(\.stableID)
        let episodeIDs = episodes.compactMap(\.internalID)
        guard podcastIDs.count == podcasts.count, episodeIDs.count == episodes.count,
              Set(podcastIDs).count == podcastIDs.count, Set(episodeIDs).count == episodeIDs.count,
              Set(podcasts.map(\.feedURL)).count == podcasts.count,
              (podcastIDs + episodeIDs).allSatisfy({ !$0.isEmpty && $0.utf8.count <= 1024 }) else {
            throw TransferError.invalid("duplicate or missing identity")
        }
        let parents = Set(podcastIDs)
        var publisherKeys = Set<String>()
        for podcast in podcasts {
            guard !podcast.feedURL.isEmpty,
                  podcast.playbackRate.map({ $0.isFinite && $0 >= 0.5 && $0 <= 4 }) ?? true,
                  podcast.autoPrepareEpisodeCount.map({ $0 >= 0 && $0 <= 100_000 }) ?? true else {
                throw TransferError.invalid("invalid podcast")
            }
        }
        var childIDs = Set<String>()
        for episode in episodes {
            guard episode.podcastID.map({ parents.contains($0) }) ?? true,
                  episode.duration.isFinite, episode.duration >= 0,
                  episode.playPosition.isFinite, episode.playPosition >= 0,
                  (0...7).contains(episode.processingRaw),
                  episode.transcriptCompleteThrough.map({ $0.isFinite && $0 >= 0 }) ?? true,
                  episode.audioSHA256.map(Self.validDigest) ?? true,
                  episode.adSegments.count <= 100_000, episode.chapters.count <= 100_000,
                  episode.annotations.count <= 100_000 else {
                throw TransferError.invalid("invalid episode or relationship")
            }
            if let parent = episode.podcastID {
                guard publisherKeys.insert(parent + "\u{1f}" + episode.guid).inserted else {
                    throw TransferError.invalid("duplicate publisher identity")
                }
            }
            for ad in episode.adSegments {
                guard validRange(ad.start, ad.end), (0...2).contains(ad.sourceRaw), (0...2).contains(ad.overrideRaw) else {
                    throw TransferError.invalid("invalid ad timing")
                }
            }
            for chapter in episode.chapters {
                guard chapter.start.isFinite, chapter.start >= 0, (0...2).contains(chapter.sourceRaw ?? 0) else {
                    throw TransferError.invalid("invalid chapter")
                }
            }
            for annotation in episode.annotations {
                guard validRange(annotation.start, annotation.end) else { throw TransferError.invalid("invalid correction") }
            }
            for id in episode.adSegments.map(\.transferID) + episode.chapters.map(\.transferID) + episode.annotations.map(\.transferID) {
                guard let id, !id.isEmpty, id.utf8.count <= 1024, childIDs.insert(id).inserted else {
                    throw TransferError.invalid("duplicate or missing child identity")
                }
            }
        }
        let episodeSet = Set(episodeIDs)
        var audioIDs = Set<String>()
        var chunks: [String: Int] = [:]
        var total: Int64 = 0
        var chunkCount = 0
        for asset in audio {
            guard episodeSet.contains(asset.episodeID), audioIDs.insert(asset.episodeID).inserted,
                  Self.validDigest(asset.sha256), asset.byteCount > 0, asset.byteCount <= 100 * 1_024 * 1_024 * 1_024,
                  ["mp3", "m4a", "mp4", "aac", "wav", "ogg", "flac", "audio"].contains(asset.fileExtension),
                  !asset.chunks.isEmpty else { throw TransferError.invalid("invalid audio manifest") }
            var length: Int64 = 0
            for chunk in asset.chunks {
                guard Self.validDigest(chunk.sha256), chunk.byteCount > 0, chunk.byteCount <= TransferFiles.chunkSize,
                      chunks[chunk.sha256].map({ $0 == chunk.byteCount }) ?? true else {
                    throw TransferError.invalid("invalid chunk")
                }
                chunks[chunk.sha256] = chunk.byteCount
                length += Int64(chunk.byteCount)
            }
            chunkCount += asset.chunks.count
            total += asset.byteCount
            guard length == asset.byteCount, total <= 1_024 * 1_024 * 1_024 * 1_024, chunkCount <= 300_000 else {
                throw TransferError.invalid("audio length or capacity exceeded")
            }
        }
        guard Set(episodes.filter { $0.localFileName != nil }.compactMap(\.internalID)) == audioIDs else {
            throw TransferError.invalid("download manifest is incomplete")
        }
        let assetsByEpisode = Dictionary(uniqueKeysWithValues: audio.map { ($0.episodeID, $0) })
        for episode in episodes {
            if let asset = episode.internalID.flatMap({ assetsByEpisode[$0] }),
               episode.audioSHA256 != asset.sha256 { throw TransferError.invalid("audio identity mismatch") }
        }
        try preferences.validate()
    }
    private func validRange(_ start: Double, _ end: Double) -> Bool {
        start.isFinite && end.isFinite && start >= 0 && end > start
    }
}

public enum TransferFiles {
    public static let chunkSize = 4 * 1_024 * 1_024
    public static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    public static func digest(file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let bytes = try handle.read(upToCount: chunkSize), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public static func checkSpace(at directory: URL, required: Int64) throws {
        let available = try FileManager.default.attributesOfFileSystem(forPath: directory.path)[.systemFreeSize] as? NSNumber
        if let available, available.int64Value < required + 64 * 1_024 * 1_024 { throw TransferError.insufficientSpace }
    }
    public static func regularFile(_ url: URL) throws {
        let value = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard value.isRegularFile == true, value.isSymbolicLink != true else { throw TransferError.invalid("not a regular file") }
    }
    public static func readChunk(at url: URL, expectedSize: Int) throws -> Data {
        guard (1...chunkSize).contains(expectedSize) else { throw TransferError.invalid("invalid chunk size") }
        try regularFile(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: expectedSize + 1) ?? Data()
        guard data.count == expectedSize else { throw TransferError.invalid("incorrect chunk length") }
        return data
    }
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]; return encoder
    }
}
