import Foundation
import BackgroundTasks
import CryptoKit
import SwiftData
import UIKit

/// Background downloads and background processing.
///
/// Two distinct mechanisms, because iOS treats them differently:
///
/// * **Downloads** use a background `URLSession`, which the system continues
///   after the app is suspended and even after it is terminated. Completion is
///   delivered by relaunching the app into the background.
/// * **Transcription and ad detection** use `BGProcessingTask`, which the
///   system schedules when the device is idle and (as we request) charging.
///   It is discretionary: iOS decides when, and may decide never.
///
/// Because of that second point, background processing is treated as an
/// optimisation, never a guarantee. Everything it does is also done in the
/// foreground, and every stage is resumable.
enum BackgroundIdentifiers {
    static let processing = "app.listenarc.processing"
    static let refresh = "app.listenarc.refresh"
    static let downloadSession = "app.listenarc.downloads"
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

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(
            withIdentifier: BackgroundIdentifiers.downloadSession)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.allowsCellularAccess = true
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    static var audioDirectory: URL {
        let dir = URL.documentsDirectory.appending(path: "audio")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func fileName(for guid: String, url: URL) -> String {
        let ext = url.pathExtension.isEmpty ? "mp3" : url.pathExtension
        let digest = SHA256.hash(data: Data(guid.utf8))
        let identifier = digest.map { String(format: "%02x", $0) }.joined()
        return "\(identifier).\(ext)"
    }

    /// Wake the session so downloads that finished while we were dead are
    /// delivered, and re-attach any files already on disk.
    func activate() { _ = session }

    func download(guid: String, from urlString: String,
                  progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> String {
        guard let url = URL(string: urlString) else { throw URLError(.badURL) }

        let name = Self.fileName(for: guid, url: url)
        let dest = Self.audioDirectory.appending(path: name)
        if FileManager.default.fileExists(atPath: dest.path) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: dest.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            progress(size, size)
            return name
        }

        // If a task for this episode is already in flight (started before the
        // app was suspended), attach to it rather than starting a second one.
        let existing = await session.allTasks.first {
            $0.taskDescription == guid && $0.state == .running
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            let displaced = continuations.updateValue(continuation, forKey: guid)
            progressHandlers[guid] = progress
            lock.unlock()
            displaced?.resume(throwing: BackgroundDownloadError.superseded(guid))

            if existing == nil {
                let task = session.downloadTask(with: url)
                task.taskDescription = guid
                task.resume()
            }
        }
    }

    /// Start a durable background download without waiting for it. Used by a
    /// refresh task whose process may be reclaimed before the transfer ends.
    func start(guid: String, from urlString: String) {
        guard let url = URL(string: urlString) else { return }
        let name = Self.fileName(for: guid, url: url)
        let dest = Self.audioDirectory.appending(path: name)
        guard !FileManager.default.fileExists(atPath: dest.path) else { return }

        Task { [weak self] in
            guard let self else { return }
            let existing = await self.session.allTasks.first {
                $0.taskDescription == guid && $0.state == .running
            }
            guard existing == nil else { return }
            let task = self.session.downloadTask(with: url)
            task.taskDescription = guid
            task.resume()
        }
    }

    private func finish(_ guid: String, with result: Result<String, Error>) {
        lock.lock()
        let continuation = continuations.removeValue(forKey: guid)
        progressHandlers.removeValue(forKey: guid)
        lock.unlock()
        continuation?.resume(with: result)
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let guid = downloadTask.taskDescription else { return }
        lock.lock()
        let handler = progressHandlers[guid]
        lock.unlock()
        handler?(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let guid = downloadTask.taskDescription,
              let source = downloadTask.originalRequest?.url else { return }
        let name = Self.fileName(for: guid, url: source)
        let dest = Self.audioDirectory.appending(path: name)
        do {
            // The temporary file is deleted the moment this method returns, so
            // the move has to happen here rather than on another queue.
            if FileManager.default.fileExists(atPath: dest.path) {
                try FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: location, to: dest)
            finish(guid, with: .success(name))
        } catch {
            finish(guid, with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        guard let guid = task.taskDescription else { return }
        if let error { finish(guid, with: .failure(error)) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = storedSystemCompletionHandler
        storedSystemCompletionHandler = nil
        lock.unlock()
        DispatchQueue.main.async { handler?() }
    }
}

enum BackgroundDownloadError: LocalizedError, Sendable {
    case superseded(String)

    var errorDescription: String? {
        switch self {
        case .superseded(let guid):
            return "A newer download request replaced the request for \(guid)."
        }
    }
}

// MARK: - Background processing

@MainActor
enum BackgroundWork {
    private static var pipelineProvider: (() -> Pipeline?)?
    private static var contextProvider: (() -> ModelContext?)?

    /// Must be called before the app finishes launching — `BGTaskScheduler`
    /// refuses registrations made later, and the identifiers must match
    /// `BGTaskSchedulerPermittedIdentifiers` in Info.plist exactly.
    static func register(pipeline: @escaping () -> Pipeline?,
                         context: @escaping () -> ModelContext?) {
        pipelineProvider = pipeline
        contextProvider = context

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundIdentifiers.processing, using: nil
        ) { task in
            guard let task = task as? BGProcessingTask else { return }
            Task { @MainActor in handleProcessing(task) }
        }

        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundIdentifiers.refresh, using: nil
        ) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            Task { @MainActor in handleRefresh(task) }
        }
    }

    static func scheduleAll() {
        schedule(processing: true)
        schedule(processing: false)
    }

    private static func schedule(processing: Bool) {
        do {
            if processing {
                try submitProcessing(earliestBeginDate: Date(timeIntervalSinceNow: 15 * 60))
            } else {
                let request = BGAppRefreshTaskRequest(
                    identifier: BackgroundIdentifiers.refresh)
                request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
                try BGTaskScheduler.shared.submit(request)
            }
        } catch {
            // Submission fails on Simulator and when the user has disabled
            // Background App Refresh. Neither is worth surfacing.
        }
    }

    private static func submitProcessing(earliestBeginDate: Date?) throws {
        let request = BGProcessingTaskRequest(identifier: BackgroundIdentifiers.processing)
        request.requiresNetworkConnectivity = true
        // Transcription is sustained ANE/CPU work. Asking for external power
        // keeps it off the user's battery and makes iOS far more willing to
        // run it for long enough to matter.
        request.requiresExternalPower = true
        request.earliestBeginDate = earliestBeginDate
        try BGTaskScheduler.shared.submit(request)
    }

    private static func handleProcessing(_ task: BGProcessingTask) {
        schedule(processing: true)   // always leave a successor queued

        guard let pipeline = pipelineProvider?(),
              let context = contextProvider?() else {
            task.setTaskCompleted(success: false)
            return
        }

        let work = Task { @MainActor in
            let pending = pendingEpisodes(in: context)
            for episode in pending {
                if Task.isCancelled { break }
                await pipeline.processAndWait(episode)
            }
        }

        task.expirationHandler = {
            // iOS is reclaiming the time slice. Cancel rather than be killed:
            // every stage checkpoints, so the next run resumes rather than
            // starting over.
            work.cancel()
        }

        Task { @MainActor in
            _ = await work.result
            task.setTaskCompleted(success: !work.isCancelled)
        }
    }

    private static func handleRefresh(_ task: BGAppRefreshTask) {
        schedule(processing: false)

        guard let context = contextProvider?() else {
            task.setTaskCompleted(success: false)
            return
        }

        let work = Task { @MainActor in
            let podcasts = (try? context.fetch(FetchDescriptor<Podcast>())) ?? []
            let ordered = podcasts.sorted {
                ($0.lastRefreshedAt ?? .distantPast) < ($1.lastRefreshedAt ?? .distantPast)
            }
            let pipeline = pipelineProvider?()
            let app = AppModel()
            for podcast in ordered {
                if Task.isCancelled { break }
                guard let parsed = await fetchFeedWithTimeout(podcast.feedURL),
                      !parsed.items.isEmpty else { continue }
                addPodcast(feed: podcast.feedURL, parsed: parsed, context: context,
                           app: app, pipeline: pipeline)
            }

            EpisodeAutomation.cleanupPlayed(context: context, keeping: nil,
                                             pipeline: pipeline)
            reconcileDownloads(in: context, pipeline: pipeline)
            let pending = pendingEpisodes(in: context)
            for episode in pending where !episode.isDownloaded {
                BackgroundDownloader.shared.start(guid: episode.guid,
                                                  from: episode.enclosureURL)
            }
            if !pending.isEmpty {
                try? submitProcessing(earliestBeginDate: nil)
            }
        }

        task.expirationHandler = { work.cancel() }

        Task { @MainActor in
            _ = await work.result
            task.setTaskCompleted(success: !work.isCancelled)
        }
    }

    /// Episodes that still need automated work, deduplicated across queue and
    /// per-podcast latest-N rules.
    static func pendingEpisodes(in context: ModelContext) -> [Episode] {
        let all = (try? context.fetch(FetchDescriptor<Episode>())) ?? []
        let podcasts = (try? context.fetch(FetchDescriptor<Podcast>())) ?? []
        let autoPrepareQueued = UserDefaults.standard.bool(
            forKey: "autoPrepareQueuedEpisodes")

        func eligible(_ episode: Episode) -> Bool {
            episode.processing != .ready &&
            episode.processing != .failed &&
            !episode.isCompleted &&
            !episode.enclosureURL.isEmpty
        }

        var episodesByGUID: [String: Episode] = [:]
        if autoPrepareQueued {
            for episode in all where episode.addedToQueueAt != nil && eligible(episode) {
                episodesByGUID[episode.guid] = episode
            }
        }
        for podcast in podcasts where podcast.preparesLatestCount > 0 {
            let latest = podcast.episodes
                .filter { eligible($0) }
                .sorted { $0.pubDate > $1.pubDate }
                .prefix(podcast.preparesLatestCount)
            for episode in latest where eligible(episode) {
                episodesByGUID[episode.guid] = episode
            }
        }

        return episodesByGUID.values.sorted { left, right in
            let leftQueued = left.addedToQueueAt != nil
            let rightQueued = right.addedToQueueAt != nil
            if leftQueued != rightQueued { return leftQueued }
            if leftQueued,
               left.addedToQueueAt != right.addedToQueueAt {
                return (left.addedToQueueAt ?? .distantPast) <
                    (right.addedToQueueAt ?? .distantPast)
            }
            return left.pubDate > right.pubDate
        }
    }

    private static func fetchFeedWithTimeout(_ url: String) async -> ParsedFeed? {
        await withTaskGroup(of: ParsedFeed?.self) { group in
            group.addTask {
                (try? await FeedService.fetch(url)) ?? nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(10))
                return nil
            }
            let result = await group.next() ?? nil
            group.cancelAll()
            return result
        }
    }

    /// Re-attach audio that a background download delivered while the app was
    /// suspended or terminated. The filename is derived from the GUID, so the
    /// file is findable without any bookkeeping surviving the process.
    static func reconcileDownloads(in context: ModelContext,
                                   pipeline: Pipeline? = nil) {
        let all = (try? context.fetch(FetchDescriptor<Episode>())) ?? []
        var changed = false
        for episode in all where episode.localFileName == nil {
            guard let url = URL(string: episode.enclosureURL) else { continue }
            let name = BackgroundDownloader.fileName(for: episode.guid, url: url)
            let path = BackgroundDownloader.audioDirectory.appending(path: name)
            if FileManager.default.fileExists(atPath: path.path) {
                episode.localFileName = name
                changed = true
            }
        }
        if changed {
            Persistence.save(context, operation: "Reconcile background downloads",
                             pipeline: pipeline)
        }
    }
}

// MARK: - App delegate

private final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// Exists solely to receive `handleEventsForBackgroundURLSession`, which has no
/// SwiftUI equivalent. Without it, iOS relaunches the app to deliver finished
/// downloads and never gets told we are done, which counts against us.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        // UIKit hands this over as a non-Sendable closure; it is documented to
        // be called on the main thread, so hop back there to invoke it.
        let box = UncheckedBox(completionHandler)
        BackgroundDownloader.shared.systemCompletionHandler = {
            DispatchQueue.main.async { box.value() }
        }
        BackgroundDownloader.shared.activate()
    }
}
