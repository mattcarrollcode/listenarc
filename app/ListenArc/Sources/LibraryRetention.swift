import Foundation
import SwiftData

/// Shared by foreground downloads and background-session recovery. Filenames
/// and URLs can repeat while their bytes change; preserve old provenance and
/// require a fresh digest whenever newly delivered audio is attached.
@MainActor struct EpisodeAudioAttachment {
    let episode: Episode
    private let fileName: String?
    private let digest: String?
    private let enclosure: String?
    private let processing: ProcessingState
    private let checkpointAsset: String?
    private let ads: [(AdSegment, String?)]
    init(_ episode: Episode) {
        self.episode = episode; fileName = episode.localFileName; digest = episode.audioSHA256
        enclosure = episode.downloadedEnclosureURL; processing = episode.processing
        checkpointAsset = episode.transcriptCheckpointAsset
        ads = episode.adSegments.map { ($0, $0.assetIdentity) }
    }
    func apply(fileName: String, enclosureURL: String) {
        let previousIdentity = episode.logicalAssetIdentity ?? episode.currentAssetIdentity
        if episode.transcriptJSON != nil, episode.transcriptCheckpointAsset == nil {
            episode.transcriptCheckpointAsset = previousIdentity
        }
        for (segment, identity) in ads where identity == nil { segment.assetIdentity = previousIdentity }
        episode.localFileName = fileName; episode.audioSHA256 = nil
        episode.downloadedEnclosureURL = enclosureURL
        if episode.processing == .downloading { episode.processing = .queued }
    }
    func restore() {
        episode.localFileName = fileName; episode.audioSHA256 = digest
        episode.downloadedEnclosureURL = enclosure; episode.processing = processing
        episode.transcriptCheckpointAsset = checkpointAsset
        for (segment, identity) in ads { segment.assetIdentity = identity }
    }
}

extension EpisodeRepository {
    /// Evict only this device's audio. Transcripts, checkpoints, predictions,
    /// corrections and chapters remain portable library state. A subsequent
    /// download must prove the same digest before reusing their timings.
    func releaseLocalArtifacts(_ episode: Episode) -> URL? {
        let audio = episode.localURL
        let identity = episode.currentAssetIdentity
        for segment in episode.adSegments where segment.assetIdentity == nil {
            segment.assetIdentity = episode.analysisAssetIdentity ?? identity
        }
        if episode.analysisAssetIdentity == nil, !episode.adSegments.isEmpty { episode.analysisAssetIdentity = identity }
        if episode.transcriptCheckpointAsset == nil, episode.transcriptJSON != nil { episode.transcriptCheckpointAsset = identity }
        episode.localFileName = nil
        episode.processing = .none
        episode.preparationRetryNotBefore = nil
        episode.lastFailedAt = nil
        episode.preparationFailureCount = nil
        return audio
    }

    /// Files are deleted only after the transaction commits; failure retains
    /// both references and bytes, including across a later unrelated save.
    @discardableResult
    func evictLocalAudio(_ episodes: [Episode]) throws -> Set<String> {
        let present = episodes.filter { $0.localFileName != nil && pipeline?.isRunning($0.episodeID) != true }
        guard !present.isEmpty else { return [] }
        let ids = Set(present.map(\.episodeID))
        let files = try Persistence.transaction(context, operation: "Remove local episode audio", pipeline: pipeline) {
            present.compactMap { releaseLocalArtifacts($0) }
        }
        for file in files { try? FileManager.default.removeItem(at: file) }
        return ids
    }
}
