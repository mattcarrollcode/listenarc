import AVFoundation
import Foundation
import Observation
import UniformTypeIdentifiers

/// Plays an episode from its own download while that download is arriving.
///
/// With dynamic ad insertion, a stream and a separate download can carry
/// different ads at different times, so analysis of one never applies to the
/// other. Here the player reads the very bytes being written to the episode's
/// download file: playback starts after the first seconds of data, and once
/// the file is complete it is the episode's download, so transcription, ads
/// and chapters describe exactly what is playing.
///
/// Everything runs on one serial queue: the URL session's delegate callbacks
/// and the resource loader's requests.
final class ProgressiveAudioLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate,
    @unchecked Sendable {
    static let scheme = "listenarc-progressive"

    let episodeID: String
    let remoteURL: URL
    let fileName: String
    /// What the player loads: a custom scheme, so AVFoundation asks this
    /// loader for every byte.
    let assetURL: URL
    let queue = DispatchQueue(label: "app.listenarc.progressive")

    private let partialURL: URL
    private let destinationURL: URL
    private var session: URLSession?
    private var writer: FileHandle?
    private var reader: FileHandle?
    private var response: HTTPURLResponse?
    private var received: Int64 = 0
    private var reportedPercent = -1
    private var finished = false
    private var failed = false
    private var pending: [AVAssetResourceLoadingRequest] = []

    /// Main-actor callbacks: bytes so far, completion (file name) or failure.
    var onProgress: (@Sendable (Int64, Int64) -> Void)?
    var onFinish: (@Sendable (Result<String, Error>) -> Void)?

    init(episodeID: String, remoteURL: URL) {
        self.episodeID = episodeID
        self.remoteURL = remoteURL
        let base = BackgroundDownloader.fileName(for: episodeID, url: remoteURL) as NSString
        fileName = "\(base.deletingPathExtension)-\(UUID().uuidString).\(base.pathExtension)"
        destinationURL = BackgroundDownloader.audioDirectory.appending(path: fileName)
        partialURL = BackgroundDownloader.audioDirectory.appending(path: ".progressive-\(UUID().uuidString)")
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = "episode"
        components.path = "/" + fileName
        assetURL = components.url ?? remoteURL
        super.init()
    }

    func start() {
        queue.async { [self] in
            do {
                try FileManager.default.createDirectory(
                    at: partialURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                FileManager.default.createFile(atPath: partialURL.path, contents: nil)
                writer = try FileHandle(forWritingTo: partialURL)
                reader = try FileHandle(forReadingFrom: partialURL)
            } catch {
                fail(error)
                return
            }
            let delegateQueue = OperationQueue()
            delegateQueue.underlyingQueue = queue
            delegateQueue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: delegateQueue)
            self.session = session
            session.dataTask(with: remoteURL).resume()
            Diagnostics.emit("download.progressive", outcome: "started", episode: episodeID)
        }
    }

    /// Stops the transfer and removes the partial file. A finished download
    /// is already the episode's file and stays.
    func cancel() {
        queue.async { [self] in
            guard !finished else { return }
            failed = true
            session?.invalidateAndCancel()
            session = nil
            for request in pending { request.finishLoading(with: CancellationError()) }
            pending.removeAll()
            closeFiles()
            try? FileManager.default.removeItem(at: partialURL)
        }
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.expectedContentLength > 0 else {
            // Without a length the player cannot be told how big the file is.
            completionHandler(.cancel)
            fail(URLError(.badServerResponse))
            return
        }
        self.response = http
        completionHandler(.allow)
        serve()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !failed, let writer else { return }
        do {
            try writer.write(contentsOf: data)
        } catch {
            fail(error)
            return
        }
        received += Int64(data.count)
        let total = response?.expectedContentLength ?? 0
        let percent = total > 0 ? Int(received * 100 / total) : 0
        if percent != reportedPercent {
            reportedPercent = percent
            onProgress?(received, total)
        }
        serve()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        self.session = nil
        guard !failed else { return }
        if let error {
            fail(error)
            return
        }
        guard let response, received == response.expectedContentLength else {
            fail(URLError(.networkConnectionLost))
            return
        }
        try? writer?.synchronize()
        try? writer?.close()
        writer = nil
        do {
            // The reader keeps its descriptor across the move, so playback
            // continues from the same bytes, now the episode's download.
            try DownloadStore.commit(temporaryURL: partialURL, response: response,
                                     destinationURL: destinationURL)
            finished = true
            Diagnostics.emit("download.progressive", outcome: "succeeded", episode: episodeID,
                             fields: ["bytes": "\(received)"])
            onFinish?(.success(fileName))
        } catch {
            fail(error)
        }
        serve()
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard !failed else { return false }
        pending.append(loadingRequest)
        serve()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        pending.removeAll { $0 === loadingRequest }
    }

    // MARK: Serving

    /// Answers every request as far as the bytes written so far allow; a
    /// request past them (a seek ahead of the download) waits for more.
    private func serve() {
        guard let response, let reader else { return }
        let length = response.expectedContentLength
        pending.removeAll { request in
            if let info = request.contentInformationRequest {
                info.contentType = contentType(response)
                info.contentLength = length
                info.isByteRangeAccessSupported = true
            }
            guard let data = request.dataRequest else {
                request.finishLoading()
                return true
            }
            let end = data.requestsAllDataToEndOfResource
                ? length : min(length, data.requestedOffset + Int64(data.requestedLength))
            var offset = data.currentOffset
            while offset < min(end, received) {
                let count = Int(min(min(end, received) - offset, 1 << 20))
                guard (try? reader.seek(toOffset: UInt64(offset))) != nil,
                      let chunk = try? reader.read(upToCount: count), !chunk.isEmpty else { break }
                data.respond(with: chunk)
                offset += Int64(chunk.count)
            }
            if offset >= end {
                request.finishLoading()
                return true
            }
            return false
        }
    }

    private func contentType(_ response: HTTPURLResponse) -> String {
        if let mime = response.mimeType, let type = UTType(mimeType: mime), type.conforms(to: .audiovisualContent) {
            return type.identifier
        }
        let byExtension = UTType(filenameExtension: remoteURL.pathExtension)
        return byExtension?.conforms(to: .audiovisualContent) == true ? byExtension!.identifier : UTType.mp3.identifier
    }

    private func fail(_ error: Error) {
        guard !failed, !finished else { return }
        failed = true
        session?.invalidateAndCancel()
        session = nil
        for request in pending { request.finishLoading(with: error) }
        pending.removeAll()
        closeFiles()
        try? FileManager.default.removeItem(at: partialURL)
        Diagnostics.emit("download.progressive", outcome: "failed", episode: episodeID, error: error)
        onFinish?(.failure(error))
    }

    private func closeFiles() {
        try? writer?.close()
        writer = nil
        try? reader?.close()
        reader = nil
    }
}

/// The one progressive download at a time, and its bridge to the rest of the
/// app: the background downloader waits for it instead of fetching the same
/// episode again, and the player shows its progress.
@MainActor
@Observable
final class ProgressiveDownloads {
    static let shared = ProgressiveDownloads(
        startLoader: { loader in
            BackgroundDownloader.markInFlight(loader.episodeID, episodeID: loader.episodeID,
                                              fileName: loader.fileName)
            loader.start()
        },
        stopTracking: { BackgroundDownloader.clearInFlight($0) },
        completed: { BackgroundWork.resumeAfterProgressiveDownload() })

    private(set) var episodeID: String?
    /// 0...1 while downloading; nil otherwise.
    private(set) var fraction: Double?
    @ObservationIgnored private var loader: ProgressiveAudioLoader?
    @ObservationIgnored private var transferID: UUID?
    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<String, Error>] = [:]
    @ObservationIgnored private let startLoader: (ProgressiveAudioLoader) -> Void
    @ObservationIgnored private let inFlight: () -> [String]
    @ObservationIgnored private let stopTracking: (String) -> Void
    @ObservationIgnored private let completed: () -> Void
    /// Episodes whose progressive download became their file.
    @ObservationIgnored private(set) var completedFiles: [String: String] = [:]
    /// Told when a download ends, so playback can fall back to streaming.
    @ObservationIgnored var onFailure: ((String) -> Void)?

    init(startLoader: @escaping (ProgressiveAudioLoader) -> Void = { $0.start() },
         inFlight: @escaping () -> [String] = { BackgroundDownloader.inFlightGUIDs },
         stopTracking: @escaping (String) -> Void = { _ in },
         completed: @escaping () -> Void = {}) {
        self.startLoader = startLoader
        self.inFlight = inFlight
        self.stopTracking = stopTracking
        self.completed = completed
    }

    func isActive(for episodeID: String) -> Bool { self.episodeID == episodeID && loader != nil }

    /// A loader for `episode`, or nil when it should stream as before: it has
    /// a file already, or a background transfer for it is in flight.
    func begin(episodeID id: String, legacyGUID: String, remoteURL: URL) -> ProgressiveAudioLoader? {
        if isActive(for: id), let loader, loader.remoteURL == remoteURL { return loader }
        let inFlight = Set(inFlight()).subtracting(episodeID.map { [$0] } ?? [])
        guard !inFlight.contains(id), !inFlight.contains(legacyGUID) else { return nil }
        cancel()
        let transferID = UUID()
        let loader = ProgressiveAudioLoader(episodeID: id, remoteURL: remoteURL)
        loader.onProgress = { [weak self] received, total in
            Task { @MainActor [weak self] in
                guard let self, self.transferID == transferID, total > 0 else { return }
                self.fraction = min(1, Double(received) / Double(total))
            }
        }
        loader.onFinish = { [weak self] result in
            Task { @MainActor [weak self] in self?.finish(id, transferID: transferID, result) }
        }
        self.loader = loader
        self.transferID = transferID
        completedFiles[id] = nil
        episodeID = id
        fraction = 0
        startLoader(loader)
        return loader
    }

    /// For the background downloader: the file name once this episode's
    /// progressive download completes, or nil when none is running.
    func awaitCompletion(of id: String) async throws -> String? {
        try Task.checkCancellation()
        guard isActive(for: id) else { return nil }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { waiters[waiterID] = continuation }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiters.removeValue(forKey: waiterID)?.resume(throwing: CancellationError())
            }
        }
    }

    func cancel() {
        loader?.cancel()
        if let episodeID { stopTracking(episodeID) }
        loader = nil
        transferID = nil
        let waiting = waiters
        waiters.removeAll()
        for waiter in waiting.values { waiter.resume(throwing: CancellationError()) }
        episodeID = nil
        fraction = nil
    }

    private func finish(_ id: String, transferID: UUID, _ result: Result<String, Error>) {
        guard self.transferID == transferID else { return }
        loader = nil
        self.transferID = nil
        episodeID = nil
        fraction = nil
        let waiting = waiters
        waiters.removeAll()
        switch result {
        case .success(let name):
            completedFiles[id] = name
            completed()
            for waiter in waiting.values { waiter.resume(returning: name) }
            NotificationCenter.default.post(name: .listenArcProgressiveDownloadFinished, object: id)
        case .failure(let error):
            stopTracking(id)
            for waiter in waiting.values { waiter.resume(throwing: error) }
            onFailure?(id)
        }
    }
}

extension Notification.Name {
    static let listenArcProgressiveDownloadFinished = Notification.Name("listenArcProgressiveDownloadFinished")
}
