import Foundation
import CryptoKit
import UIKit

/// Main-actor admission closes the gap before `URLSession.allTasks` returns.
/// Both `start` and `download` claim here synchronously, so only the winner may
/// create a transfer even when neither asynchronous duplicate check has run.
@MainActor
enum BackgroundDownloadStartGate {
    private static var starting: Set<String> = []

    static func claim(_ guid: String) -> Bool {
        starting.insert(guid).inserted
    }

    static func release(_ guid: String) {
        starting.remove(guid)
    }

}
// MARK: - Background downloads

/// Downloads that survive app suspension.
///
/// The destination filename is derived deterministically from the episode GUID,
/// so a download that completes while the app is dead still lands in the right
/// place. `reconcile` then re-attaches those files on the next launch.
final class BackgroundDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundDownloader()

    private let lock = NSLock()
    private var progressHandlers: [String: @Sendable (Int64, Int64) -> Void] = [:]
    private var continuations: [String: CheckedContinuation<String, Error>] = [:]
    private var storedSystemCompletionHandler: (@Sendable () -> Void)?

    /// Set by the app delegate when iOS relaunches us to deliver events.
    var systemCompletionHandler: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedSystemCompletionHandler
        }
        set {
            lock.lock()
            storedSystemCompletionHandler = newValue
            lock.unlock()
        }
    }

    /// The transfer policy, separated from the session so it can be asserted
    /// without standing up a real background session. These flags decide
    /// whether a queued episode ever actually arrives.
    static func makeSessionConfiguration(
        identifier: String = BackgroundIdentifiers.downloadSession
    ) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.background(withIdentifier: identifier)
        // Not discretionary. Every transfer this session runs was asked for —
        // the person queued the episode, tapped Prepare, or subscribed to a
        // show with automation on. `isDiscretionary` hands the start time to
        // the system, which waits for charging and Wi-Fi and may hold an
        // enclosure for hours; the symptom is an episode that just never
        // downloads. The session is still a *background* session, so transfers
        // survive suspension and termination either way.
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        // These three have to agree. `allowsCellularAccess = true` alone is
        // not enough: iOS classifies cellular as expensive, so leaving
        // `allowsExpensiveNetworkAccess` false silently blocked every transfer
        // that was not on Wi-Fi. Constrained (Low Data Mode) stays off — that
        // one is an explicit request from the person to stop bulk transfers.
        config.allowsCellularAccess = true
        config.allowsExpensiveNetworkAccess = true
        config.allowsConstrainedNetworkAccess = false
        return config
    }

    private lazy var session: URLSession = {
        URLSession(configuration: Self.makeSessionConfiguration(),
                   delegate: self, delegateQueue: nil)
    }()

    static var audioDirectory: URL {
        let dir = URL.documentsDirectory.appending(path: "audio")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// GUIDs whose transfer was handed to the session and has not been seen
    /// through to a delegate callback in this process.
    ///
    /// Persisted, because the whole point of a background session is that the
    /// delivery can outlive us. It is what lets launch reconciliation ask
    /// about the two episodes that were downloading instead of reading every
    /// episode in the library.
    private static let inFlightKey = "backgroundDownloadsInFlight"
    private static let mappingKey = "backgroundDownloadEpisodeMappings"
    private static let resolvedMappingKey = "backgroundDownloadResolvedEpisodeMappings"
    private static let fileNameMappingKey = "backgroundDownloadFileNames"

    static var inFlightFileNames: [String: String] {
        UserDefaults.standard.dictionary(forKey: fileNameMappingKey) as? [String: String] ?? [:]
    }

    static var inFlightGUIDs: [String] {
        UserDefaults.standard.stringArray(forKey: inFlightKey) ?? []
    }

    static func markInFlight(_ guid: String, legacyGUID: String? = nil,
                             episodeID: String? = nil, fileName: String? = nil) {
        var fileNames = inFlightFileNames
        fileNames[guid] = fileName
        UserDefaults.standard.set(fileNames, forKey: fileNameMappingKey)
        var guids = Set(inFlightGUIDs)
        _ = guids.insert(guid)
        UserDefaults.standard.set(guids.sorted(), forKey: inFlightKey)
        if let legacyGUID {
            var mappings = inFlightMappings
            mappings[guid] = legacyGUID
            UserDefaults.standard.set(mappings, forKey: mappingKey)
        }
        if let episodeID {
            bindTransfer(guid, toEpisodeID: episodeID)
        }
    }

    static func clearInFlight(_ guid: String) {
        Diagnostics.emit("download.inflight_clear", episode: guid)
        var guids = Set(inFlightGUIDs)
        guard guids.remove(guid) != nil else { return }
        UserDefaults.standard.set(guids.sorted(), forKey: inFlightKey)
        var mappings = inFlightMappings
        mappings.removeValue(forKey: guid)
        UserDefaults.standard.set(mappings, forKey: mappingKey)
        var resolved = resolvedEpisodeMappings
        resolved.removeValue(forKey: guid)
        UserDefaults.standard.set(resolved, forKey: resolvedMappingKey)
        var fileNames = inFlightFileNames
        fileNames.removeValue(forKey: guid)
        UserDefaults.standard.set(fileNames, forKey: fileNameMappingKey)
    }

    static var inFlightMappings: [String: String] {
        UserDefaults.standard.dictionary(forKey: mappingKey)
            as? [String: String] ?? [:]
    }

    /// Durable bridge from an OS transfer identifier (which may be a legacy
    /// raw GUID) to the new internal episode identity. Migration records this
    /// before a second feed is allowed to import the same publisher GUID.
    static var resolvedEpisodeMappings: [String: String] {
        UserDefaults.standard.dictionary(forKey: resolvedMappingKey)
            as? [String: String] ?? [:]
    }

    static func bindTransfer(_ transferID: String, toEpisodeID episodeID: String) {
        var mappings = resolvedEpisodeMappings
        mappings[transferID] = episodeID
        UserDefaults.standard.set(mappings, forKey: resolvedMappingKey)
    }

    static func taskDescription(_ description: String?, matches episodeID: String,
                                legacyGUID: String?) -> Bool {
        description == episodeID || (legacyGUID != nil && description == legacyGUID)
    }

    static func fileName(for guid: String, url: URL) -> String {
        let ext = url.pathExtension.isEmpty ? "mp3" : url.pathExtension
        return "\(fileStem(for: guid)).\(ext)"
    }

    /// The extension-free part of `fileName(for:url:)`. Enough to recognise a
    /// transfer's file without knowing the enclosure URL.
    static func fileStem(for guid: String) -> String {
        SHA256.hash(data: Data(guid.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Stops transfers for episodes being deleted, so a late delivery cannot
    /// write audio nothing references. Identifiers may be internal IDs or, for
    /// transfers started by older builds, publisher GUIDs.
    @MainActor
    func cancelTransfers(for identifiers: Set<String>) {
        guard !identifiers.isEmpty else { return }
        if let id = ProgressiveDownloads.shared.episodeID, identifiers.contains(id) {
            ProgressiveDownloads.shared.cancel()
        }
        let tracked = Set(Self.inFlightGUIDs).intersection(identifiers)
        for identifier in tracked { Self.clearInFlight(identifier) }
        Task { [weak self] in
            guard let self else { return }
            for task in await self.session.allTasks
            where task.taskDescription.map(identifiers.contains) == true {
                task.cancel()
            }
        }
    }

    /// Import is a stronger boundary than ordinary background cancellation:
    /// release pipeline continuations and ignore all later delegate deliveries
    /// from these task IDs before restored artifacts become visible.
    @MainActor
    func cancelForLibraryTransfer() async {
        ProgressiveDownloads.shared.cancel()
        let tasks = await session.allTasks
        let identifiers = Set(tasks.compactMap(\.taskDescription)).union(Self.inFlightGUIDs)
        let waiters = cancelTransferState(tasks: tasks, identifiers: identifiers)
        for identifier in identifiers {
            Self.clearInFlight(identifier)
            BackgroundDownloadStartGate.release(identifier)
        }
        for task in tasks { task.cancel() }
        for waiter in waiters { waiter.resume(throwing: CancellationError()) }
    }

    private var ignoredTransferIDs: Set<Int> = []

    private func cancelTransferState(tasks: [URLSessionTask], identifiers: Set<String>) -> [CheckedContinuation<String, Error>] {
        lock.lock()
        defer { lock.unlock() }
        ignoredTransferIDs.formUnion(tasks.map(\.taskIdentifier))
        return identifiers.compactMap { id in
            progressHandlers.removeValue(forKey: id)
            return continuations.removeValue(forKey: id)
        }
    }

    private func ignoresTransfer(_ task: URLSessionTask, completed: Bool = false) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let ignored = ignoredTransferIDs.contains(task.taskIdentifier)
        if completed { ignoredTransferIDs.remove(task.taskIdentifier) }
        return ignored
    }

    /// Wake the session so downloads that finished while we were dead are
    /// delivered, and re-attach any files already on disk.
    func activate() {
        _ = session
        Task { @MainActor in
            // Unlike background URL sessions, an unfinished progressive
            // transfer cannot survive process termination.
            for (id, name) in Self.inFlightFileNames
            where !ProgressiveDownloads.shared.isActive(for: id)
                && !DownloadStore.isValidCachedFile(Self.audioDirectory.appending(path: name)) {
                Self.clearInFlight(id)
            }
        }
    }

    @MainActor
    func download(guid: String, legacyGUID: String? = nil, from urlString: String,
                  progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> String {
        Diagnostics.emit("download.await", outcome: "started", episode: guid)
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }
        // Playback is already downloading this episode as it plays; that file
        // is the one to analyse, so wait for it instead of fetching another.
        if let name = try await ProgressiveDownloads.shared.awaitCompletion(of: guid) {
            return name
        }

        let name = Self.fileName(for: guid, url: url)
        let dest = Self.audioDirectory.appending(path: name)
        if DownloadStore.isValidCachedFile(dest) {
            Diagnostics.emit("download.cache", outcome: "succeeded", episode: guid)
            let attributes = try? FileManager.default.attributesOfItem(atPath: dest.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            progress(size, size)
            return name
        } else if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.removeItem(at: dest)
        }

        let ownsStart = BackgroundDownloadStartGate.claim(guid)
        // If a task for this episode is already in flight (started before the
        // app was suspended), attach to it rather than starting a second one.
        let existing = await session.allTasks.first {
            Self.taskDescription($0.taskDescription, matches: guid,
                                 legacyGUID: legacyGUID) && $0.state == .running
        }

        if Task.isCancelled {
            if ownsStart { BackgroundDownloadStartGate.release(guid) }
            throw CancellationError()
        }

        // A task created by an older build is described by the publisher GUID.
        // Retag it so its progress/completion callback reaches the continuation
        // keyed by the new internal ID; do not launch a duplicate transfer.
        let priorTaskDescription = existing?.taskDescription
        Diagnostics.emit("download.adoption", episode: guid,
            fields: ["existing_transfer": existing.map { "\($0.taskIdentifier)" } ?? "none", "owns_start": "\(ownsStart)"])
        if let existing, priorTaskDescription != guid { existing.taskDescription = guid }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            let displaced = continuations.updateValue(continuation, forKey: guid)
            progressHandlers[guid] = progress
            lock.unlock()
            displaced?.resume(throwing: BackgroundDownloadError.superseded(guid))

            Self.markInFlight(guid, legacyGUID: legacyGUID, episodeID: guid)
            if let priorTaskDescription, priorTaskDescription != guid {
                Self.clearInFlight(priorTaskDescription)
            }
            if existing == nil && ownsStart {
                let task = session.downloadTask(with: url)
                task.taskDescription = guid
                Diagnostics.emit("download.transfer_start", outcome: "started", episode: guid, fields: ["transfer": "\(task.taskIdentifier)"])
                task.resume()
            }
        }
    }

    /// Start a durable background download without waiting for it. Used by a
    /// refresh task whose process may be reclaimed before the transfer ends.
    @MainActor
    func start(guid: String, legacyGUID: String? = nil, from urlString: String) {
        Diagnostics.emit("download.start", outcome: "started", episode: guid)
        guard !ProgressiveDownloads.shared.isActive(for: guid),
              let url = URL(string: urlString) else { return }
        let name = Self.fileName(for: guid, url: url)
        let dest = Self.audioDirectory.appending(path: name)
        guard !FileManager.default.fileExists(atPath: dest.path) else { return }
        guard BackgroundDownloadStartGate.claim(guid) else { return }

        Task { [weak self] in
            guard let self else { return }
            let existing = await self.session.allTasks.first {
                Self.taskDescription($0.taskDescription, matches: guid,
                                     legacyGUID: legacyGUID) && $0.state == .running
            }
            let priorTaskDescription = existing?.taskDescription
            if let existing, priorTaskDescription != guid { existing.taskDescription = guid }
            Self.markInFlight(guid, legacyGUID: legacyGUID, episodeID: guid)
            if let priorTaskDescription, priorTaskDescription != guid {
                Self.clearInFlight(priorTaskDescription)
            }
            guard existing == nil else { return }
            let task = self.session.downloadTask(with: url)
            task.taskDescription = guid
            task.resume()
        }
    }

    private func finish(_ guid: String, with result: Result<String, Error>) {
        switch result {
        case .success: Diagnostics.emit("download.delivery", outcome: "succeeded", episode: guid)
        case .failure(let error): Diagnostics.emit("download.delivery", outcome: "failed", episode: guid, error: error)
        }
        // Delegate callbacks arrive off the actor. Release on the main actor,
        // where every creation claim is serialized, before a resumed pipeline
        // can make another foreground request for this GUID.
        Task { @MainActor in BackgroundDownloadStartGate.release(guid) }
        lock.lock()
        let continuation = continuations.removeValue(forKey: guid)
        progressHandlers.removeValue(forKey: guid)
        lock.unlock()

        if let continuation {
            Diagnostics.emit("download.continuation", outcome: "succeeded", episode: guid, fields: ["decision": "resume_live_pipeline"])
            // A live pipeline job received the result, so it is about to write
            // `localFileName` itself and the next launch has nothing to
            // reconcile for this episode.
            continuation.resume(with: result)
            return
        }

        // Nobody was waiting. This is the case the in-flight list exists for:
        Diagnostics.emit("download.continuation", outcome: "skipped", episode: guid, fields: ["decision": "reconcile_on_delivery"])
        // iOS relaunched us in the background purely to deliver this event, so
        // the process that started the transfer — and the continuation that
        // would have persisted the filename — is gone. Clearing the marker
        // here used to strand the file, because `reconcileDownloads` reads
        // exactly this list to decide which episodes to attach. Keep the guid
        // until reconciliation has written it to the store, and let a failed
        // transfer go so it is retried rather than reconciled forever.
        if case .failure = result { Self.clearInFlight(guid) }
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard !ignoresTransfer(downloadTask) else { return }
        guard let guid = downloadTask.taskDescription else { return }
        lock.lock()
        let handler = progressHandlers[guid]
        lock.unlock()
        handler?(totalBytesWritten, totalBytesExpectedToWrite)
        if DiagnosticRecorder.shared.isEnabled {
            Diagnostics.sampled("download.progress", key: guid,
                fields: ["received": "\(totalBytesWritten)", "expected": "\(totalBytesExpectedToWrite)", "transfer": "\(downloadTask.taskIdentifier)"])
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard !ignoresTransfer(downloadTask) else { return }
        guard let guid = downloadTask.taskDescription,
              let source = downloadTask.originalRequest?.url else { return }
        let name = Self.fileName(for: guid, url: source)
        Diagnostics.emit("download.response", episode: guid, fields: ["status": "\((downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0)", "mime": downloadTask.response?.mimeType ?? "unknown", "transfer": "\(downloadTask.taskIdentifier)"])
        let dest = Self.audioDirectory.appending(path: name)
        do {
            try DownloadStore.commit(
                temporaryURL: location,
                response: downloadTask.response,
                destinationURL: dest)
            finish(guid, with: .success(name))
        } catch {
            finish(guid, with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard !ignoresTransfer(task, completed: true) else { return }
        guard let guid = task.taskDescription else { return }
        if let error {
            let code = (error as? URLError)?.code ?? .unknown
            finish(guid, with: .failure(BackgroundDownloadError.transport(code)))
        }
    }

    /// Every event in this batch has been delivered.
    ///
    /// On a background relaunch this is the only chance to act on them. The
    /// delegate callbacks above moved files into place but wrote nothing to
    /// the store, and there is no scene — so `RootView.catchUpForegroundWork`
    /// never runs and `scenePhase` never reaches `.background`, which is what
    /// otherwise schedules the follow-on work. Without this hop, a download
    /// that completed while the app was suspended sat on disk, unattached and
    /// untranscribed, until the person next opened the app.
    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Diagnostics.emit("download.batch_finish", outcome: "started")
        lock.lock()
        let handler = storedSystemCompletionHandler
        storedSystemCompletionHandler = nil
        lock.unlock()
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                let assertion = BackgroundStageAssertion()
                let identifier = UIApplication.shared.beginBackgroundTask(
                    withName: "ListenArc.download-delivery") {
                        assertion.end()
                    }
                assertion.arm(identifier)
                // G3 — every event that could yield runtime chains to the next
                // one. Keep the UIKit assertion across the store write, pending
                // scan, and scheduler XPC call; suspension between those steps
                // otherwise strands a successfully delivered file.
                BackgroundWork.resumeAfterBackgroundDownloads()
                assertion.end()
            }
            // Documented contract: call this once the events are handled, or
            // the system takes the app's background time away next launch.
            handler?()
            Diagnostics.emit("download.batch_finish", outcome: "succeeded", fields: ["system_handler_present": "\(handler != nil)"])
        }
    }
}

enum BackgroundDownloadError: LocalizedError, Sendable {
    case superseded(String)
    case transport(URLError.Code)

    var errorDescription: String? {
        switch self {
        case .superseded(let guid):
            return "A newer download request replaced the request for \(guid)."
        case .transport(let code):
            return "The audio transfer was interrupted (\(code.rawValue)). It can be retried."
        }
    }
}
