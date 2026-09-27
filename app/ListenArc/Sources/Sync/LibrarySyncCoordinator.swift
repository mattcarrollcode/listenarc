import Foundation
import Observation
import Network
import SwiftData
import UIKit
import LibraryTransferCore

enum LibrarySyncMode: String, CaseIterable, Identifiable {
    case off, cloud, nearby
    var id: String { rawValue }
    var title: String { switch self { case .off: "Off"; case .cloud: "iCloud"; case .nearby: "Nearby devices" } }
}

struct LibrarySyncConflict: Identifiable {
    struct Choice: Identifiable { var id: String; var title: String }
    var id: String
    var entity: String
    var field: String
    var title: String
    var choices: [Choice]
}

@MainActor @Observable final class LibrarySyncCoordinator {
    static let shared = LibrarySyncCoordinator()
    private(set) var mode: LibrarySyncMode = .off
    private(set) var busy = false
    private(set) var isApplying = false
    private(set) var status = "Sync is off"
    private(set) var error: String?
    private(set) var peers: [LibraryPeer] = []
    private(set) var conflicts: [LibrarySyncConflict] = []
    private(set) var pendingChanges = 0
    private(set) var pendingBytes: Int64 = 0
    private(set) var transferredBytes: Int64 = 0
    private(set) var cacheBytes: Int64 = 0
    @ObservationIgnored private var pendingCloudApproval = false
    @ObservationIgnored private var cloudStarted = false
    private(set) var lastMetadataSync: Date?
    private(set) var lastCompleteSync: Date?
    var includesDownloads = UserDefaults.standard.object(forKey: "librarySyncDownloads") as? Bool ?? true {
        didSet { UserDefaults.standard.set(includesDownloads, forKey: "librarySyncDownloads"); session?.includesAudio = includesDownloads; requestSync() }
    }
    var wifiOnly = UserDefaults.standard.object(forKey: "librarySyncWiFiOnly") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(wifiOnly, forKey: "librarySyncWiFiOnly")
            cloud?.allowsCellular = !wifiOnly
            nearby?.allowsCellular = !wifiOnly
            nearby?.stop(); if mode == .nearby, foreground { try? nearby?.start() }
            requestSync()
        }
    }
    @ObservationIgnored private var context: ModelContext?
    @ObservationIgnored private weak var pipeline: Pipeline?
    @ObservationIgnored private weak var player: PlayerService?
    @ObservationIgnored private var session: LibrarySyncSession?
    @ObservationIgnored private var cloud: CloudLibrarySync?
    @ObservationIgnored private var nearby: NearbyLibrarySync?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var bootstrapWork: Task<Void, Error>?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var defaultsObserver: NSObjectProtocol?
    @ObservationIgnored private var preferencesCheckpoint: Task<Void, Never>?
    @ObservationIgnored private var preferencesFingerprint: Data?
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var networkAvailable = false
    @ObservationIgnored private var unmetered = false
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var modeGeneration = UUID()
    @ObservationIgnored private var incomingWaits: [String: Date] = [:]
    @ObservationIgnored private var lastReceivedBytes: Date = .distantPast

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LibrarySync", isDirectory: true)
    }
    func configure(context: ModelContext, pipeline: Pipeline, player: PlayerService) {
        guard self.context == nil else { return }
        self.context = context; self.pipeline = pipeline; self.player = player
        let session = LibrarySyncSession(context: context, files: LibrarySyncFiles(root: Self.directory))
        session.includesAudio = includesDownloads
        session.transferred = { [weak self] count in self?.transferredBytes += count; self?.lastReceivedBytes = .now }
        session.changed = { [weak self] in self?.requestSync() }
        session.metadataReceived = { [weak self, weak session] in
            guard let self, let session else { return }; try await self.applyReceived(session)
        }
        self.session = session
        LibrarySyncJournal.didCommit = { [weak self] in self?.requestSync() }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.schedulePreferencesCheckpoint() }
        }
        monitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            let unmetered = !path.isExpensive && !path.isConstrained && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            Task { @MainActor in
                guard let self else { return }
                let changed = self.networkAvailable != available || self.unmetered != unmetered
                self.networkAvailable = available; self.unmetered = unmetered
                if changed { self.requestSync() }
            }
        }
        monitor.start(queue: .global(qos: .utility))
        lastMetadataSync = UserDefaults.standard.object(forKey: "librarySyncLastMetadata") as? Date
        lastCompleteSync = UserDefaults.standard.object(forKey: "librarySyncLastComplete") as? Date
        Task {
            do {
                try await session.files.cleanWorkspaces()
                try LibrarySyncStore.replaySharedPreferences(in: context)
                let saved = LibrarySyncMode(rawValue: UserDefaults.standard.string(forKey: "librarySyncMode") ?? "") ?? .off
                // Disabled sync must not spend launch time expanding the
                // entire library into wire records while the user scrolls.
                if saved != .off {
                    await setMode(saved, acceptAccount: false)
                    try await refreshStatus()
                }
            } catch { report(error) }
        }
    }
    /// Defaults change constantly (the selected tab is a shared setting, so
    /// every tab switch is one). Checkpointing saves the store twice, so wait
    /// for changes to settle instead of doing it during the transition.
    private func schedulePreferencesCheckpoint() {
        preferencesCheckpoint?.cancel()
        preferencesCheckpoint = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.checkpointPreferences()
        }
    }

    private func checkpointPreferences() {
        guard let context, !LibrarySyncJournal.applyingRemote else { return }
        do {
            // Compare the allowlist before saving: sync's own timestamps and
            // transport settings must not trigger a defaults/save feedback loop.
            let preferences = LibraryTransferStore.preferences(.standard)
            let data = try TransferFiles.encoder().encode(preferences)
            guard preferencesFingerprint != data else { return }
            if try LibrarySyncStore.localData("preferences-fingerprint", in: context) == data {
                preferencesFingerprint = data
                return
            }
            try Persistence.saveRequired(context, operation: "Checkpoint shared settings")
            try LibrarySyncStore.transaction(context, operation: "Remember shared settings") {
                try LibrarySyncStore.setLocalData(data, key: "preferences-fingerprint", in: context)
            }
            preferencesFingerprint = data
        } catch { report(error) }
    }
    func setMode(_ selected: LibrarySyncMode, acceptAccount: Bool = true) async {
        let generation = UUID(); modeGeneration = generation
        bootstrapWork?.cancel(); bootstrapWork = nil
        debounce?.cancel(); timer?.cancel(); work?.cancel(); nearby?.stop()
        await work?.value
        await cloud?.stop(); cloud = nil; cloudStarted = false; nearby = nil
        guard modeGeneration == generation, let session else { return }
        mode = selected; error = nil; failures = 0
        UserDefaults.standard.set(selected.rawValue, forKey: "librarySyncMode")
        do {
            if selected != .off {
                status = "Preparing library changes"
                let bootstrap = Task { try await LibrarySyncJournal.bootstrap(session.context) }
                bootstrapWork = bootstrap
                try await bootstrap.value
                guard modeGeneration == generation else { return }
                bootstrapWork = nil
            }
            switch selected {
            case .off: status = "Sync is off"
            case .cloud:
                status = "Connecting to iCloud"
                let transport = CloudLibrarySync(session: session)
                transport.allowsCellular = !wifiOnly
                transport.networkAllowed = { [weak self] in
                    guard let self else { return false }; return self.mode == .cloud && self.networkAvailable && (!self.wifiOnly || self.unmetered)
                }
                transport.failed = { [weak self] error in self?.report(error) }
                transport.accountChanged = { [weak self] in
                    Task { @MainActor in
                        await self?.setMode(.off)
                        self?.error = "iCloud signed out or changed accounts. Your local library is kept. Enable iCloud sync again to approve merging it with the current account."
                    }
                }
                cloud = transport
                pendingCloudApproval = acceptAccount
                if networkAvailable && (!wifiOnly || unmetered) {
                    try await transport.start(acceptAccount: acceptAccount); cloudStarted = true
                } else { status = "Waiting for an allowed network" }
                guard modeGeneration == generation else { await transport.stop(); return }
                UIApplication.shared.registerForRemoteNotifications()
            case .nearby:
                status = "Looking for paired devices"
                let transport = NearbyLibrarySync(session: session, deviceName: UIDevice.current.name)
                transport.allowsCellular = !wifiOnly
                transport.updated = { [weak self, weak transport] in self?.peers = transport?.peers ?? [] }
                transport.failed = { [weak self] error in self?.report(error) }
                transport.completed = { [weak self] in
                    guard let self else { return }
                    self.lastMetadataSync = .now
                    UserDefaults.standard.set(self.lastMetadataSync, forKey: "librarySyncLastMetadata")
                    self.requestSync()
                }
                nearby = transport; if foreground { try transport.start() }
            }
            if selected != .off { requestSync(); startTimer() }
        } catch {
            guard modeGeneration == generation else { return }
            bootstrapWork = nil
            await cloud?.stop(); cloud = nil
            mode = .off; UserDefaults.standard.set("off", forKey: "librarySyncMode")
            report(error)
        }
    }
    func sceneChanged(active: Bool) {
        foreground = active
        if active {
            if mode == .nearby { do { try nearby?.start() } catch { report(error) } }
            requestSync(); startTimer()
        } else {
            timer?.cancel(); nearby?.stop()
            if mode == .nearby { work?.cancel(); status = "Nearby sync resumes when ListenArc is open" }
        }
    }
    func requestSync() {
        guard mode != .off else { return }
        if busy { dirty = true; return }
        debounce?.cancel()
        debounce = Task {
            do { try await Task.sleep(for: .seconds(2)); try Task.checkCancellation(); syncNow() } catch { }
        }
    }
    func syncNow() {
        guard mode != .off, !busy, let context, let session, !LibraryTransferController.isActive else { return }
        if mode == .nearby, !foreground { return }
        busy = true; dirty = false; error = nil; transferredBytes = 0
        work = Task {
            defer {
                busy = false
                if dirty { requestSync() }
            }
            do {
                status = "Preparing library changes"
                player?.persistPositionNow()
                try Persistence.saveRequired(context, operation: "Checkpoint before sync")
                try await LibrarySyncJournal.bootstrap(context)
                try await prepareAudio(session)
                try Task.checkCancellation()
                var transferFailure: Error?
                if mode == .cloud {
                    guard networkAvailable && (!wifiOnly || unmetered) else { status = "Waiting for an allowed network"; return }
                    status = "Syncing with iCloud"
                    if !cloudStarted { try await cloud?.start(acceptAccount: pendingCloudApproval); cloudStarted = true }
                    do {
                        try await cloud?.synchronize()
                        lastMetadataSync = .now; UserDefaults.standard.set(lastMetadataSync, forKey: "librarySyncLastMetadata")
                    } catch { transferFailure = error }
                }
                // A nearby receive commits fields incrementally, but we wait
                // for the exchange to finish before projecting its models.
                if nearby?.isBusy != true { try await applyReceived(session) }
                try await refreshStatus()
                if let transferFailure { throw transferFailure }
                if mode == .nearby { nearby?.synchronize() }
                failures = 0
                if pendingChanges == 0, pendingBytes == 0, lastMetadataSync != nil {
                    lastCompleteSync = lastMetadataSync; UserDefaults.standard.set(lastCompleteSync, forKey: "librarySyncLastComplete")
                    status = "Up to date"
                } else if pendingBytes > 0 { status = "Waiting for \(ByteCountFormatter.string(fromByteCount: pendingBytes, countStyle: .file)) of downloads" }
                else if mode == .nearby { status = "Open ListenArc on the other device to sync" }
                else { status = "Changes queued; sync will retry" }
            } catch is CancellationError { status = "Sync paused; received chunks are kept" }
            catch { failures += 1; report(error) }
        }
    }
    func pause() async { await setMode(.off) }
    func backgroundSync() async -> Bool {
        guard mode == .cloud else { return false }
        let deadline = Task { do { try await Task.sleep(for: .seconds(25)); cancelBackgroundSync() } catch { } }
        defer { deadline.cancel() }
        syncNow(); await work?.value
        return error == nil
    }
    func cancelBackgroundSync() { work?.cancel() }
    func waitsForPreparedDownload(_ episode: Episode, now: Date = .now) -> Bool {
        guard mode != .off, includesDownloads, let context else { return false }
        do {
            let entity = try LibrarySyncStore.canonical("episode:\(episode.episodeID)", in: context)
            guard try LibrarySyncStore.localData("pending:\(entity)", in: context) != nil,
                  let data = try LibrarySyncStore.register(entity: entity, field: "audio", in: context)?.selected?.value,
                  let content = try? JSONDecoder().decode(LibrarySyncContent.self, from: data),
                  episode.audioSHA256 != content.sha256 || episode.verifiedLocalURL == nil else { incomingWaits[episode.episodeID] = nil; return false }
            let deadline = incomingWaits[episode.episodeID] ?? now.addingTimeInterval(120)
            incomingWaits[episode.episodeID] = deadline
            return now < deadline || (busy && now.timeIntervalSince(lastReceivedBytes) < 30)
        } catch { return false }
    }
    private func startTimer() {
        timer?.cancel(); guard foreground, mode != .off else { return }
        timer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(min(300, 30 * (1 << min(failures, 3))))); try Task.checkCancellation(); requestSync() }
                catch { return }
            }
        }
    }
    func invite() -> LibraryPeer? {
        do { return try nearby?.invite() } catch { report(error); return nil }
    }
    func join(_ code: String) {
        do { try nearby?.join(code) } catch { report(error) }
    }
    func forget(_ id: String) {
        do { try nearby?.forget(id) } catch { report(error) }
    }
    func resolve(_ conflict: LibrarySyncConflict, choice: String) {
        guard let context else { return }
        do {
            guard let head = try LibrarySyncStore.register(entity: conflict.entity, field: conflict.field, in: context)?.heads.first(where: { $0.id == choice }) else { return }
            try LibrarySyncStore.write(head.value, entity: conflict.entity, field: conflict.field, in: context)
            requestSync()
        } catch { report(error) }
    }
    func clearCache() async {
        guard mode == .off, !busy, let session else { return }
        do { try await session.files.clear(); try await refreshStatus() } catch { report(error) }
    }
    func reconnectCloud() async {
        work?.cancel(); await work?.value
        do { await cloud?.stop(); try cloud?.resetCheckpoint(); await setMode(.cloud) }
        catch { report(error) }
    }

    private struct AudioStamp: Codable, Equatable { var name: String; var size: Int64; var modified: Date; var digest: String }
    private func prepareAudio(_ session: LibrarySyncSession) async throws {
        // Hashing is also needed in metadata mode to bind retained timings to
        // exact bytes. Only the transport's download toggle controls copying.
        let context = session.context
        let episodes = try context.fetch(FetchDescriptor<Episode>(predicate: #Predicate { $0.localFileName != nil }))
        for episode in episodes {
            try Task.checkCancellation()
            guard let source = episode.verifiedLocalURL, let name = episode.localFileName else { continue }
            let attributes = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(attributes.fileSize ?? 0), date = attributes.contentModificationDate ?? .distantPast
            let key = "audio-stamp:\(episode.episodeID)"
            let before = try session.data(key).map { try JSONDecoder().decode(AudioStamp.self, from: $0) }
            let entity = try LibrarySyncStore.canonical("episode:\(episode.episodeID)", in: context)
            if before?.name == name, before?.size == size, before?.modified == date, before?.digest == episode.audioSHA256,
               let content = try LibrarySyncStore.audioContent(entity, in: context), try await session.files.missing(content).isEmpty { continue }
            status = "Verifying download: \(episode.title)"
            let pin = Self.directory.appendingPathComponent("pins/\(UUID().uuidString).\(source.pathExtension)")
            try FileManager.default.createDirectory(at: pin.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.linkItem(at: source, to: pin)
            defer { try? FileManager.default.removeItem(at: pin) }
            let content = try await session.files.prepare(pin, fileExtension: Self.audioExtension(source.pathExtension))
            try Task.checkCancellation()
            guard episode.modelContext != nil, episode.localFileName == name,
                  (try? source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]).contentModificationDate) == date else { continue }
            try EpisodeRepository(context: context, pipeline: pipeline).bindAudioDigest(content.sha256, to: episode)
            try LibrarySyncStore.write(TransferFiles.encoder().encode(content), entity: entity, field: "audio", in: context)
            try session.save(TransferFiles.encoder().encode(AudioStamp(name: name, size: size, modified: date, digest: content.sha256)), key: key)
            await Task.yield()
        }
    }
    private static func audioExtension(_ value: String) -> String {
        ["mp3", "m4a", "mp4", "aac", "wav", "ogg", "flac", "audio"].contains(value.lowercased()) ? value.lowercased() : "audio"
    }
    private func protectedEpisodes() -> Set<String> {
        guard let player, player.isPlaying || player.playbackRequested, let current = player.current else { return [] }
        return [current.episodeID]
    }
    private func applyReceived(_ session: LibrarySyncSession) async throws {
        guard !isApplying, !LibraryTransferController.isActive, let pipeline else { return }
        let context = session.context
        guard try !LibrarySyncStore.pending(in: context).isEmpty else { return }
        isApplying = true
        defer { isApplying = false; pipeline.resumeAfterLibraryTransfer() }
        await pipeline.suspendForLibraryTransfer()
        try Task.checkCancellation()
        status = "Applying received library changes"
        var files: [String: String] = [:], created: [URL] = []
        defer {
            let referenced = Set((try? context.fetch(FetchDescriptor<Episode>()).compactMap(\.localFileName)) ?? [])
            for url in created where !referenced.contains(url.lastPathComponent) { try? FileManager.default.removeItem(at: url) }
        }
        if includesDownloads {
            for entity in try LibrarySyncStore.pending(in: context) where entity.hasPrefix("episode:") {
                if let model = try LibrarySyncStore.episode(entity, in: context), protectedEpisodes().contains(model.episodeID) { continue }
                guard let content = try LibrarySyncStore.audioContent(entity, in: context) else { continue }
                if let model = try LibrarySyncStore.episode(entity, in: context), model.audioSHA256 == content.sha256, model.verifiedLocalURL != nil { continue }
                if try await session.files.missing(content).isEmpty {
                    let name = "sync-\(UUID().uuidString).\(content.fileExtension)"
                    let staged = Self.directory.appendingPathComponent("assembled/\(name)")
                    try await session.files.assemble(content, to: staged)
                    defer { try? FileManager.default.removeItem(at: staged) }
                    guard DownloadStore.isValidCachedFile(staged) else { throw TransferError.invalid("Received audio could not be opened.") }
                    let destination = BackgroundDownloader.audioDirectory.appendingPathComponent(name)
                    try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: staged, to: destination)
                    files[entity] = name; created.append(destination)
                }
            }
        }
        let order = ["podcast": 0, "episode": 1, "ad": 2, "annotation": 3]
        let entities = try LibrarySyncStore.pending(in: context).sorted {
            let a = order[String($0.split(separator: ":").first ?? "")] ?? 4
            let b = order[String($1.split(separator: ":").first ?? "")] ?? 4
            return a == b ? $0 < $1 : a < b
        }
        for offset in stride(from: 0, to: entities.count, by: 16) {
            _ = try LibrarySyncStore.materialize(in: context, audioFiles: files, requireAudio: includesDownloads, protecting: protectedEpisodes(), entities: Array(entities.dropFirst(offset).prefix(16)))
            try Task.checkCancellation(); await Task.yield()
        }
        player?.reloadPreferencesAfterImport()
        NotificationCenter.default.post(name: .librarySyncPreferencesChanged, object: nil)
        WatchSync.shared.reloadTransferPreferences(); WatchSync.shared.sync()
        UpNextSnapshot.publish(from: context)
    }
    func refreshStatus() async throws {
        guard let context, let session else { return }
        pendingChanges = try context.fetchCount(FetchDescriptor<LibrarySyncOutbox>()) + LibrarySyncStore.pending(in: context).count
        var missing: [String: AudioChunk] = [:]
        for content in try session.contents() { for chunk in try await session.files.missing(content) { missing[chunk.sha256] = chunk } }
        pendingBytes = missing.values.reduce(0) { $0 + Int64($1.byteCount) }
        cacheBytes = try await session.files.diskUsage()
        var conflicts: [LibrarySyncConflict] = []
        for (key, _) in try session.entries(prefix: "conflict:") {
            guard let field = try LibrarySyncStore.record(String(key.dropFirst("conflict:".count)), in: context),
                  ["progress", "prepared", "bounds"].contains(field.field) else { continue }
            let register = field.register
            guard Set(register.heads.map(\.value)).count > 1 else { continue }
            let episode = field.entity.hasPrefix("episode:") ? try LibrarySyncStore.episode(field.entity, in: context) : nil
            let title = (episode?.title ?? "Correction") + " · " + (field.field == "prepared" ? "Prepared results" : field.field == "progress" ? "Playback" : "Timing")
            let choices = register.heads.map { head in
                var value = head.value == nil ? "Removed" : "Version"
                if let data = head.value, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if field.field == "progress", let position = object["playPosition"] as? Double {
                        value = (object["isPlayed"] as? Bool == true ? "Played · " : "") + Self.timestamp(position)
                    } else if field.field == "bounds", let start = object["start"] as? Double, let end = object["end"] as? Double {
                        value = Self.timestamp(start) + "–" + Self.timestamp(end)
                    } else if field.field == "prepared" {
                        value = "\((object["adSegments"] as? [Any])?.count ?? 0) ads · \((object["chapters"] as? [Any])?.count ?? 0) chapters"
                        if let through = object["transcriptCompleteThrough"] as? Double { value = "Transcript \(Self.timestamp(through)) · " + value }
                    }
                }
                let date = Date(timeIntervalSince1970: Double(head.logicalMilliseconds) / 1000).formatted(date: .abbreviated, time: .shortened)
                let device = head.author == UserDefaults.standard.string(forKey: "librarySyncInstallationID") ? "This device" : peers.first(where: { $0.deviceID == head.author })?.name ?? "Device \(head.author.prefix(6))"
                return LibrarySyncConflict.Choice(id: head.id, title: "\(value) · \(date) · \(device)\(register.selected?.id == head.id ? " · Selected" : "")")
            }
            conflicts.append(.init(id: field.key, entity: field.entity, field: field.field, title: title, choices: choices))
        }
        self.conflicts = conflicts
    }
    private func report(_ error: Error) {
        if case TransferError.invalid(let reason) = error { self.error = reason }
        else { self.error = error.localizedDescription }
        status = "Sync needs attention"
    }
    private static func timestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "Unknown time" }
        return String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}

extension Notification.Name { static let librarySyncPreferencesChanged = Notification.Name("ListenArc.librarySyncPreferencesChanged") }
