import Foundation
import Observation
import SwiftData
import WatchConnectivity
import UIKit

/// Sends prepared episodes to Apple Watch, the audio and its ads together,
/// and takes playback back from the watch.
///
/// The watch gets the exact file this iPhone analyzed, through
/// `WCSession.transferFile`, rather than downloading its own: with dynamic ad
/// insertion, another download can carry different ads at different times.
@MainActor
@Observable
final class WatchSync: NSObject {
    static let shared = WatchSync()
    @ObservationIgnored private let channel = WatchDeliveryChannel()
    @ObservationIgnored private let reconciliationRequest = UUID().uuidString

    enum State: Equatable {
        case unavailable
        case notSent
        /// Asked for; sends once it is prepared.
        case waiting
        case sending(Double)
        case onWatch
        case failed
    }

    private static let onWatchKey = "watchEpisodeIDs"
    private static let managedKey = "watchManagedEpisodeIDs"
    private static let declinedKey = "watchDeclinedEpisodeIDs"
    private static let sentKey = "watchSentCopies"
    private static let artworkKey = "watchArtworkSentIDs"
    @ObservationIgnored private var artworkSent: Set<String>
    private static let awaitingKey = "watchAwaitingReceiptIDs"
    private var awaitingReceipt: Set<String>
    private static let failedKey = "watchFailedTransfers"

    /// A watch is paired and has the app.
    private(set) var isAvailable = false
    /// What the watch last reported having.
    private(set) var onWatch: Set<String>
    private var failed: Set<String>
    @ObservationIgnored private var managed: Set<String>
    /// Queue episodes removed from the watch by hand, on either device.
    /// Queue sync leaves them off until they leave the Queue.
    @ObservationIgnored private var declined: Set<String>
    /// Episodes on the Watch because a playlist keeps its first few there.
    @ObservationIgnored private var playlistPicked: Set<String> = []

    private struct SentCopy: Codable {
        var bytes: Int
        var ads: [Double]
        var assetIdentity: String?
        var modifiedAt: Date?
        var selection: Double?
        /// Nil for copies recorded before chapters were tracked.
        var chapters: [WatchEpisode.Chapter]?
    }

    /// The file and ads each episode went to the watch with, so an ad
    /// corrected here reaches the watch copy.
    @ObservationIgnored private var sent: [String: SentCopy]
    @ObservationIgnored private var contextProvider: () -> ModelContext? = { nil }
    @ObservationIgnored private var pipelineProvider: () -> Pipeline? = { nil }
    @ObservationIgnored private weak var player: PlayerService?
    @ObservationIgnored private var isPlayingOnPhone: (String) -> Bool = { _ in false }

    override init() {
        let defaults = UserDefaults.standard
        artworkSent = Set(defaults.stringArray(forKey: Self.artworkKey) ?? [])
        awaitingReceipt = Set(defaults.stringArray(forKey: Self.awaitingKey) ?? [])
        onWatch = Set(defaults.stringArray(forKey: Self.onWatchKey) ?? [])
        failed = Set(defaults.stringArray(forKey: Self.failedKey) ?? [])
        managed = Set(defaults.stringArray(forKey: Self.managedKey) ?? [])
        declined = Set(defaults.stringArray(forKey: Self.declinedKey) ?? [])
        sent = defaults.data(forKey: Self.sentKey)
            .flatMap { try? JSONDecoder().decode([String: SentCopy].self, from: $0) } ?? [:]
        super.init()
    }

    func configure(context: @escaping () -> ModelContext?,
                   pipeline: @escaping () -> Pipeline?,
                   isPlaying: @escaping (String) -> Bool, player: PlayerService? = nil) {
        contextProvider = context
        pipelineProvider = pipeline
        isPlayingOnPhone = isPlaying
        self.player = player
        channel.reportError = { [weak self] message in self?.pipelineProvider()?.reportPersistenceFailure(message) }
        player?.didCheckpoint = { [weak self] episode in self?.reportPlayback(episode) }
        player?.beforePlay = { [weak self] id, completion in
            guard let self else { completion(); return }
            self.requestHandoff(id, completion: completion)
        }
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private var session: WCSession? {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else {
            return nil
        }
        return WCSession.default
    }

    private func outstanding(_ id: String) -> WCSessionFileTransfer? {
        session?.outstandingFileTransfers.first {
            WatchEpisode(metadata: $0.file.metadata)?.id == id
        }
    }

    @ObservationIgnored private var artworkTasks: [String: Task<Void, Never>] = [:]

    private var sendingIDs: Set<String> {
        Set(session?.outstandingFileTransfers.compactMap {
            WatchEpisode(metadata: $0.file.metadata)?.id
        } ?? []).union(artworkTasks.keys)
    }

    func state(for episode: Episode) -> State {
        guard isAvailable else { return .unavailable }
        let id = episode.episodeID
        if artworkTasks[id] != nil && !onWatch.contains(id) { return .sending(0) }
        if let transfer = outstanding(id) { return .sending(transfer.progress.fractionCompleted) }
        if awaitingReceipt.contains(id) { return .sending(1) }
        if onWatch.contains(id) { return .onWatch }
        if failed.contains(id) { return .failed }
        if episode.watchRequestedAt != nil { return .waiting }
        return .notSent
    }

    /// Choosing a Queue episode for the Watch.
    func request(_ episode: Episode) {
        guard isAvailable, episode.addedToQueueAt != nil else { return }
        let oldRequest = episode.watchRequestedAt
        episode.watchRequestedAt = .now
        guard let context = contextProvider(),
              Persistence.save(context, operation: "Select episode for Apple Watch",
                               pipeline: pipelineProvider()) else {
            episode.watchRequestedAt = oldRequest
            return
        }
        declined.remove(episode.episodeID)
        failed.remove(episode.episodeID)
        persist()
        sync()
        if !canSend(episode), let pipeline = pipelineProvider() {
            EpisodeAutomation.prepareOrRetry(episode, pipeline: pipeline)
        }
    }

    func remove(_ episode: Episode) {
        let id = episode.episodeID
        let oldRequest = episode.watchRequestedAt
        episode.watchRequestedAt = nil
        guard let context = contextProvider(),
              Persistence.save(context, operation: "Cancel Apple Watch copy",
                               pipeline: pipelineProvider()) else {
            episode.watchRequestedAt = oldRequest
            return
        }
        artworkTasks.removeValue(forKey: id)?.cancel()
        outstanding(id)?.cancel()
        failed.remove(id)
        awaitingReceipt.remove(id)
        queueRemovals([id])
        onWatch.remove(id)
        managed.remove(id)
        declined.insert(id)
        persist()
    }

    /// Reconcile selections: episodes chosen from the Queue, plus the first
    /// episodes of playlists set to keep some on the Watch. Leaving the Queue
    /// (or falling out of such a playlist's first few) cancels a transfer and
    /// removes the Watch copy.
    func sync() {
        guard isAvailable, let context = contextProvider() else { return }
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.addedToQueueAt != nil },
            sortBy: [SortDescriptor(\Episode.addedToQueueAt)])
        guard let inQueue = try? context.fetch(descriptor).sorted(by: Episode.queuePrecedes) else { return }
        let picks = playlistPicks(in: context).filter { !declined.contains($0.episodeID) }
        playlistPicked = Set(picks.map(\.episodeID))
        let queuedIDs = Set(inQueue.map(\.episodeID))
        let queued = inQueue + picks.filter { !queuedIDs.contains($0.episodeID) }
        let unrequested = picks.filter { $0.watchRequestedAt == nil }
        if !unrequested.isEmpty {
            do {
                try Persistence.transaction(context, operation: "Select playlist episodes for Apple Watch", pipeline: pipelineProvider()) {
                    for episode in unrequested { episode.watchRequestedAt = .now }
                }
            } catch { return }
        }
        let selected = Set(queued.filter { $0.watchRequestedAt != nil && !declined.contains($0.episodeID) }.map(\.episodeID))
        let candidates = selected.subtracting(onWatch).subtracting(sendingIDs).subtracting(awaitingReceipt)
        let plan = WatchSyncPlan.make(
            queue: queued.map { (id: $0.episodeID, ready: candidates.contains($0.episodeID) && canSend($0)) },
            selected: selected,
            onWatch: onWatch, sending: sendingIDs.union(awaitingReceipt))
        let obsolete = Set(plan.remove)
        let requests = FetchDescriptor<Episode>(predicate: #Predicate {
            $0.watchRequestedAt != nil && $0.addedToQueueAt == nil
        })
        do {
            let orphaned = try context.fetch(requests).filter { !playlistPicked.contains($0.episodeID) }
            if !obsolete.isEmpty || !orphaned.isEmpty {
                try Persistence.transaction(context, operation: "Reconcile Apple Watch selection", pipeline: pipelineProvider()) {
                    for id in obsolete { storedEpisode(id, in: context)?.watchRequestedAt = nil }
                    for episode in orphaned { episode.watchRequestedAt = nil }
                }
            }
        } catch { return }
        for id in obsolete {
            artworkTasks.removeValue(forKey: id)?.cancel()
            outstanding(id)?.cancel()
        }
        if !obsolete.isEmpty {
            queueRemovals(obsolete)
            onWatch.subtract(obsolete)
            awaitingReceipt.subtract(obsolete)
            managed.subtract(obsolete)
            failed.subtract(obsolete)
            declined.formUnion(obsolete)
        }
        for episode in queued where plan.send.contains(episode.episodeID) {
            let id = episode.episodeID
            guard canSend(episode), !onWatch.contains(id), !awaitingReceipt.contains(id),
                  outstanding(id) == nil, !failed.contains(id) else { continue }
            send(episode, managed: true)
        }
        // Upgrade already-downloaded episodes with artwork without resending audio.
        for episode in queued where onWatch.contains(episode.episodeID)
            && !artworkSent.contains(episode.episodeID) {
            sendArtwork(episode)
        }
        sendAdCorrections(in: context)
        persist()
    }

    func reloadTransferPreferences() {
        declined = Set(UserDefaults.standard.stringArray(forKey: Self.declinedKey) ?? [])
    }

    /// Ads marked, unmarked, or found again here since an episode went to
    /// the watch. Only while this iPhone still has the same file: after
    /// Download again, the new ads belong to a different recording.
    private func sendAdCorrections(in context: ModelContext) {
        var corrected = 0
        for id in onWatch {
            guard var copy = sent[id], let episode = storedEpisode(id, in: context),
                  let url = episode.verifiedLocalURL, fileSize(url) == copy.bytes,
                  copy.assetIdentity == episode.currentAssetIdentity,
                  let modifiedAt = copy.modifiedAt,
                  (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate == modifiedAt
            else { continue }
            let ads = WatchEpisode.flatten(watchAds(episode))
            let chapters = watchChapters(episode)
            // A copy recorded before chapters were tracked gets them once.
            let chaptersChanged = copy.chapters != chapters
            guard ads != copy.ads || chaptersChanged else { continue }
            let correction = WatchAdCorrection(episodeID: id,
                assetIdentity: episode.currentAssetIdentity, ads: watchAds(episode),
                chapters: chaptersChanged ? chapters : nil)
            guard channel.enqueue(correction, kind: "ads", key: "ads:\(id)") else { continue }
            corrected += 1
            copy.ads = ads
            copy.chapters = chapters
            sent[id] = copy
        }
        let sending = sendingIDs
        sent = sent.filter { onWatch.contains($0.key) || sending.contains($0.key) || awaitingReceipt.contains($0.key) }
        if corrected > 0 { Diagnostics.emit("watch.ads_corrected", fields: ["episodes": "\(corrected)"]) }
    }

    /// What the watch skips: the episode's ads where its skip types include
    /// ads, and chapters of its other skipped types. A later change reaches
    /// copies already on the watch as an ad correction.
    private func watchAds(_ episode: Episode) -> [WatchEpisode.Ad] {
        let types = episode.skipTypes
        let ads = types.contains(.ad) ? PlaybackSkipPolicy.validSegments(episode.activeAdSegments) : []
        let chapters = PlaybackSkipPolicy.chapterSegments(
            episode.skippableChapters,
            duration: episode.duration > 0 ? episode.duration : nil, types: types)
        return PlaybackSkipPolicy.merged(ads + chapters).map { WatchEpisode.Ad(start: $0.start, end: $0.end) }
    }

    private func watchChapters(_ episode: Episode) -> [WatchEpisode.Chapter] {
        episode.chapters
            .sorted { $0.start < $1.start }
            .map { WatchEpisode.Chapter(start: $0.start, title: $0.displayTitle, type: $0.typeRaw) }
    }

    private func fileSize(_ url: URL) -> Int? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
    }

    /// Playlists' first episodes, for playlists set to keep some on the Watch.
    private func playlistPicks(in context: ModelContext) -> [Episode] {
        var seen = Set<String>()
        var picks: [Episode] = []
        for playlist in PlaylistStore.shared.playlists where playlist.kind != .queue && playlist.watchCount > 0 {
            for episode in PlaylistContents.first(playlist.watchCount, of: playlist, in: context)
            where seen.insert(episode.episodeID).inserted {
                picks.append(episode)
            }
        }
        return picks
    }

    private func canSend(_ episode: Episode) -> Bool {
        (episode.addedToQueueAt != nil || playlistPicked.contains(episode.episodeID)) && Pipeline.forecast(for: episode).isComplete && !episode.isCompleted && episode.verifiedLocalURL != nil
    }

    private func sendArtwork(_ episode: Episode) {
        let id = episode.episodeID
        guard artworkTasks[id] == nil,
              let value = episode.podcast?.artworkURL, let url = URL(string: value) else { return }
        artworkTasks[id] = Task { @MainActor [weak self] in
            let image = await ArtworkLoader.image(from: url, pixelSize: 240)
            guard let self, !Task.isCancelled else { return }
            self.artworkTasks[id] = nil
            guard self.onWatch.contains(id), !self.declined.contains(id),
                  let data = image?.jpegData(compressionQuality: 0.65), data.count <= 28_000,
                  let copy = self.sent[id] else { return }
            let update = WatchArtworkUpdate(copy: WatchRemoval(episodeID: id, assetIdentity: copy.assetIdentity, selection: copy.selection), data: data)
            guard self.channel.enqueue(update, kind: "artwork", key: "artwork:\(id)") else { return }
            self.artworkSent.insert(id)
            self.persist()
        }
    }

    private func send(_ episode: Episode, managed: Bool) {
        let id = episode.episodeID
        guard artworkTasks[id] == nil else { return }
        let artworkURL = episode.podcast?.artworkURL.flatMap(URL.init(string:))
        artworkTasks[id] = Task { @MainActor [weak self] in
            let image: UIImage?
            if let artworkURL { image = await ArtworkLoader.image(from: artworkURL, pixelSize: 240) }
            else { image = nil }
            guard let self, !Task.isCancelled else { return }
            self.artworkTasks[id] = nil
            guard !episode.isDeleted, episode.modelContext != nil,
                  episode.watchRequestedAt != nil, !self.declined.contains(id),
                  self.canSend(episode) else { return }
            let data = image?.jpegData(compressionQuality: 0.65)
            self.enqueueTransfer(episode, managed: managed,
                                 artworkData: data.flatMap { $0.count <= 64_000 ? $0 : nil })
        }
    }

    private func enqueueTransfer(_ episode: Episode, managed: Bool, artworkData: Data?) {
        guard let session, let url = episode.verifiedLocalURL else { return }
        let version: WatchFieldVersion
        do { version = WatchFieldVersion(author: channel.store.installationID, sequence: try channel.store.reserveSequence()) }
        catch { pipelineProvider()?.reportPersistenceFailure(error.localizedDescription); return }
        let payload = WatchEpisode(
            id: episode.episodeID,
            title: episode.title,
            show: episode.podcast?.title ?? "",
            duration: episode.duration,
            published: episode.pubDate,
            ads: watchAds(episode),
            chapters: watchChapters(episode),
            position: episode.playPosition,
            played: episode.isPlayed,
            managed: managed,
            fileName: WatchEpisode.fileName(for: episode.episodeID, extension: url.pathExtension),
            artworkData: artworkData,
            assetIdentity: episode.currentAssetIdentity,
            playback: PlaybackHandoffStore.shared.values[episode.episodeID],
            selection: episode.watchRequestedAt?.timeIntervalSince1970, metadataVersion: version)
        failed.remove(episode.episodeID)
        do {
            let pinned = try WatchTransferFiles.shared.pin(url)
            session.transferFile(pinned, metadata: payload.metadata())
        } catch {
            failed.insert(episode.episodeID)
            pipelineProvider()?.reportPersistenceFailure("Stage Apple Watch audio: \(error.localizedDescription)")
            persist()
            return
        }
        if artworkData != nil { artworkSent.insert(episode.episodeID) }
        if managed { self.managed.insert(episode.episodeID) }
        if let bytes = fileSize(url) {
            sent[episode.episodeID] = SentCopy(bytes: bytes, ads: WatchEpisode.flatten(payload.ads),
                assetIdentity: episode.currentAssetIdentity,
                modifiedAt: (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                selection: episode.watchRequestedAt?.timeIntervalSince1970,
                chapters: payload.chapters)
        }
        persist()
        Diagnostics.emit("watch.send", outcome: "started", episode: episode.episodeID,
                         fields: ["ads": "\(payload.ads.count)", "managed": "\(managed)"])
    }

    /// What the watch has. A copy missing from it without being deleted
    /// there, such as after reinstalling the watch app, is sent again.
    fileprivate func receiveLibrary(_ ids: Set<String>, managed watchManaged: Set<String>, complete: Bool = false) {
        // An in-flight library snapshot can still mention a just-removed
        // episode. Keep that stale acknowledgment from undoing the selection.
        let rejected = ids.intersection(declined)
        if !rejected.isEmpty { queueRemovals(rejected) }
        onWatch = ids.subtracting(declined)
        artworkSent.formIntersection(onWatch.union(sendingIDs).union(awaitingReceipt))
        awaitingReceipt.subtract(ids)
        if complete { awaitingReceipt.formIntersection(sendingIDs) }
        failed.subtract(ids)
        managed = watchManaged.union(managed.intersection(sendingIDs))
        persist()
        sync()
    }

    /// Queue episodes deleted on the watch stay off it until they leave
    /// the Queue, rather than coming straight back with the next sync.
    @discardableResult fileprivate func deletedOnWatch(_ ids: Set<String>) -> Bool {
        guard let context = contextProvider() else { return false }
        do {
            try Persistence.transaction(context, operation: "Apply Watch removals", pipeline: pipelineProvider()) {
                for id in ids { storedEpisode(id, in: context)?.watchRequestedAt = nil }
            }
        } catch { return false }
        declined.formUnion(ids)
        awaitingReceipt.subtract(ids)
        onWatch.subtract(ids)
        managed.subtract(ids)
        persist()
        Diagnostics.emit("watch.deleted_on_watch", fields: ["episodes": "\(ids.count)"])
        return true
    }

    fileprivate func transferFinished(_ id: String, error: String?) {
        if let error {
            awaitingReceipt.remove(id)
            if !declined.contains(id) { failed.insert(id) }
            managed.remove(id)
            persist()
            Diagnostics.emit("watch.send", outcome: "failed", episode: id, fields: ["error": error])
        } else {
            // A removal may race the transport completion callback.
            if declined.contains(id) {
                queueRemovals([id])
                return
            }
            if !onWatch.contains(id) { awaitingReceipt.insert(id) }
            persist()
            Diagnostics.emit("watch.send", outcome: "succeeded", episode: id)
            sync()
        }
    }

    func reportPlayback(_ episode: Episode) {
        guard let update = PlaybackHandoffStore.shared.record(id: episode.episodeID, position: episode.playPosition,
            played: episode.isPlayed, asset: episode.currentAssetIdentity) else { return }
        _ = channel.enqueue(update, kind: "playback", key: "playback:\(episode.episodeID)")
        publishPlayback()
    }

    func publishPlayback() {
        guard let session else { return }
        let message = PlaybackHandoffStore.shared.message
        var context = session.applicationContext
        context.merge(message) { _, new in new }
        context[WatchDeliveryPacket.peerKey] = channel.store.installationID
        context[WatchDeliveryPacket.requestKey] = reconciliationRequest
        do { try session.updateApplicationContext(context) }
        catch { Diagnostics.emit("watch.playback_context", outcome: "failed", error: error) }
        if session.isReachable { session.sendMessage(message, replyHandler: nil, errorHandler: nil) }
    }

    func requestHandoff(_ id: String, completion: @escaping @MainActor () -> Void) {
        guard let session, session.isReachable else { completion(); return }
        let request = PlaybackHandoffRequest(completion)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            request.finish()
        }
        // WatchConnectivity calls both handlers on its own queue. They must be
        // @Sendable (nonisolated): closures formed in this main-actor class
        // otherwise inherit its isolation and trap when called off the main
        // thread — the crash when a skip ended an episode and the next one
        // asked the reachable Watch for its position.
        session.sendMessage([PlaybackHandoff.requestKey: id], replyHandler: { @Sendable reply in
            let updates = PlaybackHandoff.decode(reply)
            Task { @MainActor in self.applyPlayback(updates); request.finish() }
        }, errorHandler: { @Sendable _ in Task { @MainActor in request.finish() } })
    }

    /// Versioned updates can move backwards intentionally, but delayed old
    /// messages cannot resurrect a completed episode or overwrite active audio.
    func applyPlayback(_ updates: [PlaybackHandoff]) {
        guard let context = contextProvider() else { return }
        for update in updates.sorted(by: { $0.updatedAt < $1.updatedAt }) {
            guard let episode = storedEpisode(update.episodeID, in: context),
                  PlaybackHandoffStore.shared.canAccept(update, asset: episode.currentAssetIdentity,
                    activelyPlaying: isPlayingOnPhone(update.episodeID)) else { continue }
            let previous = (episode.playPosition, episode.isPlayed, episode.playedAt)
            episode.playPosition = update.position
            episode.isPlayed = update.played
            episode.playedAt = update.played ? Date(timeIntervalSince1970: update.updatedAt) : nil
            if Persistence.save(context, operation: "Apply Apple Watch playback", pipeline: pipelineProvider()) {
                PlaybackHandoffStore.shared.accept(update, asset: episode.currentAssetIdentity, activelyPlaying: false)
                player?.applyRemotePlayback(update)
            } else {
                (episode.playPosition, episode.isPlayed, episode.playedAt) = previous
            }
        }
    }

    /// A watch counts once it is paired and has the app. The event says which
    /// is missing when Send to Apple Watch doesn't appear.
    fileprivate func refreshAvailability(activated: Bool, paired: Bool, installed: Bool) {
        Diagnostics.emit("watch.availability", fields: [
            "activated": "\(activated)", "paired": "\(paired)", "installed": "\(installed)"])
        isAvailable = activated && paired && installed
        if isAvailable {
            WatchTransferFiles.shared.cleanup(keeping: Set(WCSession.default.outstandingFileTransfers.map(\.file.fileURL)))
            channel.reconcile(peer: WCSession.default.receivedApplicationContext[WatchDeliveryPacket.peerKey] as? String)
            applyPlayback(PlaybackHandoff.decode(WCSession.default.receivedApplicationContext))
            sync()
            publishPlayback()
        }
    }

    private func queueRemovals(_ ids: Set<String>) {
        for id in ids {
            guard let copy = sent[id] else { continue }
            let removal = WatchRemoval(episodeID: id, assetIdentity: copy.assetIdentity, selection: copy.selection)
            _ = channel.enqueue(removal, kind: "remove", key: "remove:\(id)")
        }
    }

    fileprivate func receive(_ packet: WatchDeliveryPacket) {
        channel.receive(packet) { record in
            let decoder = JSONDecoder()
            switch record.kind {
            case "playback":
                let update = try decoder.decode(PlaybackHandoff.self, from: record.payload)
                guard update.isValid else { return false }
                if let context = self.contextProvider(), let episode = self.storedEpisode(update.episodeID, in: context),
                   !update.matches(asset: episode.currentAssetIdentity) { return true }
                self.applyPlayback([update])
                if let context = self.contextProvider(), self.storedEpisode(update.episodeID, in: context) == nil {
                    PlaybackHandoffStore.shared.accept(update, asset: update.assetIdentity, activelyPlaying: false)
                }
                let known = PlaybackHandoffStore.shared.values[update.episodeID]
                return !update.isNewer(than: known)
            case "deleted":
                let removal = try decoder.decode(WatchRemoval.self, from: record.payload)
                guard let context = self.contextProvider() else { return false }
                if let episode = self.storedEpisode(removal.episodeID, in: context),
                   let selection = episode.watchRequestedAt?.timeIntervalSince1970,
                   selection != removal.selection { return true }
                return self.deletedOnWatch([removal.episodeID])
            case "library":
                let page = try decoder.decode(WatchLibraryPage.self, from: record.payload)
                return try self.channel.store.receiveLibrary(page) { copies in self.receiveCopies(copies) }
            default: return false
            }
        }
    }

    private func receiveCopies(_ copies: [WatchCopyReceipt]) -> Bool {
        guard let context = contextProvider() else { return false }
        var accepted: [WatchCopyReceipt] = []
        for copy in copies {
            if let episode = storedEpisode(copy.episodeID, in: context),
               episode.watchRequestedAt != nil,
               episode.watchRequestedAt?.timeIntervalSince1970 == copy.selection,
               (episode.logicalAssetIdentity ?? episode.currentAssetIdentity) == copy.assetIdentity,
               !declined.contains(copy.episodeID) {
                accepted.append(copy)
            } else {
                guard channel.enqueue(WatchRemoval(episodeID: copy.episodeID, assetIdentity: copy.assetIdentity, selection: copy.selection),
                                      kind: "remove", key: "remove:\(copy.episodeID)") else { return false }
            }
        }
        receiveLibrary(Set(accepted.map(\.episodeID)), managed: Set(accepted.filter(\.managed).map(\.episodeID)), complete: true)
        return true
    }

    private func persist() {
        let defaults = UserDefaults.standard
        defaults.set(artworkSent.sorted(), forKey: Self.artworkKey)
        defaults.set(awaitingReceipt.sorted(), forKey: Self.awaitingKey)
        defaults.set(onWatch.sorted(), forKey: Self.onWatchKey)
        defaults.set(failed.sorted(), forKey: Self.failedKey)
        defaults.set(managed.sorted(), forKey: Self.managedKey)
        defaults.set(declined.sorted(), forKey: Self.declinedKey)
        defaults.set(try? JSONEncoder().encode(sent), forKey: Self.sentKey)
    }

    private func storedEpisode(_ id: String, in context: ModelContext) -> Episode? {
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate { $0.internalID == id })
        descriptor.fetchLimit = 1
        if let found = (try? context.fetch(descriptor))?.first { return found }
        var legacy = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.internalID == nil && $0.guid == id })
        legacy.fetchLimit = 2
        let matches = (try? context.fetch(legacy)) ?? []
        return matches.count == 1 ? matches[0] : nil
    }
}

extension WatchSync: WCSessionDelegate {
    nonisolated func session(_ session: WCSession,
                             activationDidCompleteWith activationState: WCSessionActivationState,
                             error: Error?) {
        let activated = activationState == .activated
        let paired = session.isPaired, installed = session.isWatchAppInstalled
        Task { @MainActor in
            self.refreshAvailability(activated: activated, paired: paired, installed: installed)
        }
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        let activated = session.activationState == .activated
        let paired = session.isPaired, installed = session.isWatchAppInstalled
        Task { @MainActor in
            self.refreshAvailability(activated: activated, paired: paired, installed: installed)
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    /// Switching to another watch: activate again for the new one.
    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveApplicationContext applicationContext: [String: Any]) {
        let ids = applicationContext[WatchMessage.libraryKey] as? [String]
        let managed = Set(applicationContext[WatchMessage.managedKey] as? [String] ?? [])
        let updates = PlaybackHandoff.decode(applicationContext)
        let peer = applicationContext[WatchDeliveryPacket.peerKey] as? String
        Task { @MainActor in
            self.channel.observePeer(peer)
            self.applyPlayback(updates)
            if peer == nil, let ids { self.receiveLibrary(Set(ids), managed: managed) }
        }
    }

    nonisolated func session(_ session: WCSession,
                             didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let packet = WatchDeliveryPacket.decode(userInfo) {
            Task { @MainActor in self.receive(packet) }
            return
        }
        if let deleted = userInfo[WatchMessage.deletedKey] as? [String] {
            Task { @MainActor in self.deletedOnWatch(Set(deleted.filter { self.sent[$0]?.selection == nil })) }
        }
        let updates = PlaybackHandoff.decode(userInfo)
        Task { @MainActor in self.applyPlayback(updates) }
    }

    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        Task { @MainActor in self.channel.resume() }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        let updates = PlaybackHandoff.decode(message)
        Task { @MainActor in self.applyPlayback(updates) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                            replyHandler: @escaping ([String: Any]) -> Void) {
        let id = message[PlaybackHandoff.requestKey] as? String
        let reply = PlaybackHandoffReply(replyHandler)
        Task { @MainActor in
            if let id, self.player?.current?.episodeID == id { self.player?.pause() }
            let values = id.flatMap { PlaybackHandoffStore.shared.values[$0] }.map { [$0] } ?? []
            reply.send([PlaybackHandoff.contextKey: (try? JSONEncoder().encode(values)) ?? Data()])
        }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer,
                             error: Error?) {
        WatchTransferFiles.shared.release(fileTransfer.file.fileURL)
        guard let id = WatchEpisode(metadata: fileTransfer.file.metadata)?.id else { return }
        let message = error?.localizedDescription
        Task { @MainActor in self.transferFinished(id, error: message) }
    }
}
