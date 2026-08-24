import Foundation
import SwiftData
import Observation

/// download → transcribe → ads → chapters, in that order.
///
/// Ads come before chapters because ads gate playback and chapters don't
/// (plans/PLAN.md D4). Processing runs front-to-back so the head of the
/// episode — where pre-rolls live — is covered first.
@MainActor
@Observable
final class Pipeline {
    struct Progress: Sendable, Equatable {
        var state: ProcessingState = .none
        var fraction: Double = 0
        var note: String = ""
    }

    private(set) var progressByGUID: [String: Progress] = [:]
    private(set) var lastError: String?
    private var running: Set<String> = []
    private let context: ModelContext

    init(context: ModelContext) { self.context = context }

    func progress(for guid: String) -> Progress? { progressByGUID[guid] }

    func isRunning(_ guid: String) -> Bool { running.contains(guid) }

    /// Download if needed, then transcribe and detect ads.
    func process(_ episode: Episode) {
        let guid = episode.guid
        guard !running.contains(guid) else { return }
        running.insert(guid)
        let enclosure = episode.enclosureURL

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.running.remove(guid)
            }
            do {
                // 1. Download
                var fileName = episode.localFileName
                if episode.localURL == nil {
                    self.set(guid, .downloading, 0, "Downloading")
                    episode.processing = .downloading
                    fileName = try await DownloadService.shared.download(
                        guid: guid, from: enclosure
                    ) { [weak self] f in
                        Task { @MainActor in self?.set(guid, .downloading, f, "Downloading") }
                    }
                    episode.localFileName = fileName
                    try? self.context.save()
                }
                guard let audioURL = episode.localURL else {
                    throw PipelineError.missingAudio
                }

                // 2. Transcribe
                self.set(guid, .transcribing, 0, "Transcribing on device")
                episode.processing = .transcribing
                NSLog("DOP transcribe: start %@", audioURL.lastPathComponent)
                let segments = try await TranscriptionService.transcribe(url: audioURL) {
                    [weak self] f in
                    Task { @MainActor in self?.set(guid, .transcribing, f, "Transcribing on device") }
                }
                NSLog("DOP transcribe: done, %d segments", segments.count)
                episode.transcriptJSON = try? JSONEncoder().encode(segments)

                // 3. Ads
                self.set(guid, .analyzing, 0.5, "Finding ads")
                episode.processing = .analyzing
                let blocks = AdDetector.detect(segments)
                NSLog("DOP detect: %d ad blocks", blocks.count)
                for b in blocks {
                    NSLog("DOP   ad %.1f-%.1f %@", b.startSec, b.endSec,
                          b.evidence.prefix(3).joined(separator: " | "))
                }
                for existing in episode.adSegments where existing.source == .detector {
                    self.context.delete(existing)
                }
                for block in blocks {
                    let segment = AdSegment(start: block.startSec, end: block.endSec,
                                            evidence: block.evidence)
                    segment.episode = episode
                    self.context.insert(segment)
                }

                episode.processing = .ready
                try? self.context.save()
                self.set(guid, .ready, 1, "\(blocks.count) ad break\(blocks.count == 1 ? "" : "s")")
            } catch {
                episode.processing = .failed
                try? self.context.save()
                NSLog("DOP pipeline FAILED: %@", String(describing: error))
                self.lastError = error.localizedDescription
                self.set(guid, .failed, 0, error.localizedDescription)
            }
        }
    }

    /// Re-run detection on a stored transcript. Cheap (31 ms/episode measured),
    /// so it's fine to call after a detector change.
    func redetect(_ episode: Episode) {
        guard let data = episode.transcriptJSON,
              let segments = try? JSONDecoder().decode([TranscriptSegment].self, from: data)
        else { return }
        for existing in episode.adSegments where existing.source == .detector {
            context.delete(existing)
        }
        for block in AdDetector.detect(segments) {
            let segment = AdSegment(start: block.startSec, end: block.endSec,
                                    evidence: block.evidence)
            segment.episode = episode
            context.insert(segment)
        }
        try? context.save()
    }

    private func set(_ guid: String, _ state: ProcessingState,
                     _ fraction: Double, _ note: String) {
        progressByGUID[guid] = Progress(state: state, fraction: fraction, note: note)
    }

    enum PipelineError: LocalizedError {
        case missingAudio
        var errorDescription: String? {
            switch self {
            case .missingAudio: return "The episode audio couldn't be found after downloading."
            }
        }
    }
}

func transcriptSegments(_ episode: Episode) -> [TranscriptSegment] {
    guard let data = episode.transcriptJSON else { return [] }
    return (try? JSONDecoder().decode([TranscriptSegment].self, from: data)) ?? []
}
