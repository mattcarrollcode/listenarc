import Foundation
import Observation
import SwiftData
import LibraryTransferCore

@MainActor @Observable final class LibraryTransferController {
    var recoveryKey = ""
    var sourceURL: URL?
    var exportURL: URL?
    var recoveryURL: URL?
    var preview: LibraryArchive.ReadResult?
    var conflictCount = 0
    var policy: LibraryTransferStore.ConflictPolicy = .keepExisting
    var restorePreferences = false
    var message: String?
    var error: String?
    private(set) var busy = false
    private(set) var status = ""
    private(set) var bytes: Int64 = 0
    private(set) var storageUsage = TransferStorage.Usage()
    private var task: Task<Void, Never>?
    private var importWorkspace: URL?
    private static var activeTransfer: UUID?
    static var isActive: Bool { activeTransfer != nil }
    private var lease: UUID?

    func cancel() { task?.cancel() }

    func refreshStorage() async {
        let storage = LibraryTransferStore.storage
        do { storageUsage = try await Self.work { try storage.usage() } }
        catch { self.error = error.localizedDescription }
    }

    func clearTemporaryStorage() {
        guard begin("Removing unfinished transfer data") else { return }
        // Invalidate the preview before deleting the chunks it points to.
        preview = nil; importWorkspace = nil
        let storage = LibraryTransferStore.storage
        task = Task {
            defer { end() }
            do {
                let count = try await Self.work { try storage.removeTemporary(olderThan: .distantFuture) }
                await refreshStorage()
                message = "Removed \(count) unfinished transfers. Saved backups and recovery copies are kept."
            } catch { report(error) }
        }
    }

    func export(context: ModelContext, player: PlayerService) {
        guard begin("Preparing backup") else { return }
        exportURL = nil
        preview = nil
        sourceURL = nil
        recoveryURL = nil
        recoveryKey = LibraryArchive.recoveryKey()
        let key = recoveryKey
        task = Task {
            defer { end() }
            do {
                player.persistPositionNow()
                // WCSession is asynchronous. The backup honestly reports that
                // a Watch-only update may still be pending.
                let snapshot = try LibraryTransferStore.snapshot(context: context)
                defer { try? FileManager.default.removeItem(at: snapshot.directory) }
                let destination = try LibraryTransferStore.workspace("Backups").appendingPathComponent("ListenArc.listenarcbackup")
                status = "Copying and verifying downloads"
                let progress = progressHandler()
                try await Self.work {
                    let size = try snapshot.sources.values.reduce(Int64(0)) { total, url in
                        total + Int64(try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                    }
                    try TransferFiles.checkSpace(at: snapshot.directory, required: size * 2)
                    let chunks = snapshot.directory.appendingPathComponent("chunks")
                    let manifest = try LibraryArchive.prepare(snapshot.manifest, sources: snapshot.sources, chunksAt: chunks, progress: progress)
                    try LibraryArchive.write(manifest, chunksAt: chunks, to: destination, recoveryKey: key, progress: progress)
                }
                exportURL = destination
                message = "Backup complete. Save the file and its recovery key separately. Watch changes that have not reached this phone are not included."
            } catch { report(error) }
        }
    }

    func inspect(context: ModelContext) {
        guard !busy, let sourceURL else { return }
        let key = recoveryKey
        guard begin("Verifying backup") else { return }
        preview = nil
        task = Task {
            defer { end() }
            let scoped = sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }
            do {
                let workspace: URL
                if let importWorkspace { workspace = importWorkspace }
                else { workspace = try LibraryTransferStore.workspace("Imports", sessionID: "Staging"); importWorkspace = workspace }
                let progress = progressHandler()
                let result = try await Self.work {
                    // File providers (including iCloud Drive) may need to
                    // materialize a selected document before its bytes exist.
                    var coordinated: Result<LibraryArchive.ReadResult, Error>?
                    var coordinationError: NSError?
                    NSFileCoordinator().coordinate(readingItemAt: sourceURL, options: [], error: &coordinationError) { url in
                        coordinated = Result {
                            try LibraryArchive.read(from: url, recoveryKey: key, stagingRoot: workspace, progress: progress)
                        }
                    }
                    if let coordinationError { throw coordinationError }
                    guard let coordinated else { throw TransferError.invalid("file provider did not supply the backup") }
                    return try coordinated.get()
                }
                conflictCount = try LibraryTransferStore.conflictCount(result.manifest, context: context)
                restorePreferences = try context.fetchCount(FetchDescriptor<Episode>()) == 0
                preview = result
                message = nil
            } catch { report(error) }
        }
    }

    func apply(context: ModelContext, player: PlayerService, pipeline: Pipeline, app: AppModel) {
        guard !busy, let preview else { return }
        guard begin("Saving a recovery copy of this library") else { return }
        let key = recoveryKey
        let selectedPolicy = policy
        let applyPreferences = restorePreferences
        task = Task {
            var installed: [URL] = []
            var committed = false
            await pipeline.suspendForLibraryTransfer()
            defer { pipeline.resumeAfterLibraryTransfer(); end() }
            do {
                try Task.checkCancellation()
                player.stop()
                let before = try LibraryTransferStore.snapshot(context: context)
                defer { try? FileManager.default.removeItem(at: before.directory) }
                let recovery = try LibraryTransferStore.workspace("Recovery").appendingPathComponent("Before-import.listenarcbackup")
                let progress = progressHandler()
                try await Self.work {
                    let chunks = before.directory.appendingPathComponent("chunks")
                    let manifest = try LibraryArchive.prepare(before.manifest, sources: before.sources, chunksAt: chunks, progress: progress)
                    try LibraryArchive.write(manifest, chunksAt: chunks, to: recovery, recoveryKey: key, progress: progress)
                }
                recoveryURL = recovery
                status = "Restoring verified audio"
                let audioDirectory = BackgroundDownloader.audioDirectory
                let stagingAudio = try LibraryTransferStore.workspace("ImportAudio")
                defer { try? FileManager.default.removeItem(at: stagingAudio) }
                let mapping = try await Self.work {
                    try TransferFiles.checkSpace(at: stagingAudio, required: preview.manifest.audioBytes)
                    var result: [String: String] = [:]
                    var created: [URL] = []
                    do {
                        for asset in preview.manifest.audio {
                            try Task.checkCancellation()
                            let name = "transfer-\(UUID().uuidString).\(asset.fileExtension)"
                            let destination = stagingAudio.appendingPathComponent(name)
                            try LibraryArchive.assemble(asset, chunksAt: preview.chunksDirectory, to: destination)
                            created.append(destination)
                            guard DownloadStore.isValidCachedFile(destination) else { throw TransferError.invalid("unplayable audio") }
                            result[asset.episodeID] = name
                        }
                        return result
                    } catch {
                        for url in created { try? FileManager.default.removeItem(at: url) }
                        throw error
                    }
                }
                try Task.checkCancellation()
                status = "Committing library"
                player.stop()
                // Publish files only immediately before the synchronous DB
                // commit. The audio orphan sweep must never see long-running
                // imports as abandoned, unreferenced downloads.
                for name in mapping.values {
                    let source = stagingAudio.appendingPathComponent(name)
                    let destination = audioDirectory.appendingPathComponent(name)
                    try FileManager.default.setAttributes([.modificationDate: Date.now], ofItemAtPath: source.path)
                    try FileManager.default.moveItem(at: source, to: destination)
                    installed.append(destination)
                }
                let summary = try LibraryTransferStore.apply(preview.manifest, audioFiles: mapping, context: context,
                    policy: selectedPolicy, restorePreferences: applyPreferences, manifestSHA256: preview.manifestSHA256)
                committed = true
                // Drop only staged files that the selected merge policy did not
                // adopt; the previous library's files remain for recovery/sweep.
                let episodes = try context.fetch(FetchDescriptor<Episode>())
                let referenced = Set(episodes.compactMap(\.localFileName))
                for file in installed where !referenced.contains(file.lastPathComponent) { try? FileManager.default.removeItem(at: file) }
                if applyPreferences {
                    app.reloadAfterLibraryImport(); player.reloadPreferencesAfterImport()
                    PlaylistStore.shared.reload()
                }
                WatchSync.shared.reloadTransferPreferences()
                let adoptedFiles = Set(mapping.values)
                for episode in episodes where adoptedFiles.contains(episode.localFileName ?? "") {
                    PlaybackHandoffStore.shared.record(id: episode.episodeID, position: episode.playPosition,
                        played: episode.isPlayed, asset: episode.currentAssetIdentity)
                }
                UpNextSnapshot.publish(from: context)
                self.preview = nil
                try? FileManager.default.removeItem(at: preview.chunksDirectory)
                message = summary.message + " The recovery copy uses the same key as the imported backup."
            } catch {
                if !committed { for file in installed { try? FileManager.default.removeItem(at: file) } }
                report(error)
            }
        }
    }

    private func begin(_ value: String) -> Bool {
        guard !busy, Self.activeTransfer == nil, !LibrarySyncCoordinator.shared.isApplying else {
            error = "Another library transfer is already running. Finish or cancel it before starting another."
            return false
        }
        let id = UUID(); lease = id; Self.activeTransfer = id
        busy = true; status = value; bytes = 0; error = nil; message = nil
        return true
    }
    private func end() {
        if Self.activeTransfer == lease { Self.activeTransfer = nil }
        lease = nil; busy = false
    }
    private func report(_ failure: Error) {
        if failure is CancellationError { message = "Transfer paused. The current library is unchanged unless the import already completed." }
        else { error = failure.localizedDescription }
    }
    private func progressHandler() -> @Sendable (Int64) -> Void {
        { [weak self] bytes in Task { @MainActor in self?.bytes = bytes } }
    }
    nonisolated private static func work<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .utility, operation: operation)
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
