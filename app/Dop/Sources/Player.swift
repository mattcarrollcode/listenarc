import Foundation
import AVFoundation
import MediaPlayer
import Observation
import SwiftData

/// Playback plus the skip logic.
///
/// Skipping is deliberately conservative: we only jump a segment when the
/// playhead enters it, we never skip a segment shorter than `minSkip`, and
/// every skip is undoable. Skipping real content is far worse than playing an
/// ad (plans/PLAN.md §3).
@MainActor
@Observable
final class PlayerService: NSObject {
    struct SkipEvent: Identifiable, Equatable {
        let id = UUID()
        let from: Double
        let to: Double
        var duration: Double { to - from }
    }

    private(set) var current: Episode?
    private(set) var isPlaying = false
    private(set) var time: Double = 0
    private(set) var duration: Double = 0
    private(set) var lastSkip: SkipEvent?

    var rate: Double = 1.0 {
        didSet {
            UserDefaults.standard.set(rate, forKey: "defaultRate")
            if isPlaying { player?.rate = Float(rate) }
        }
    }
    var skipAdsEnabled: Bool = true {
        didSet { UserDefaults.standard.set(skipAdsEnabled, forKey: "skipAds") }
    }

    private var player: AVPlayer?
    private var observer: Any?
    private var skipSuppressedUntil: Double = -1
    private var skipToastTask: Task<Void, Never>?

    override init() {
        super.init()
        let defaults = UserDefaults.standard
        rate = defaults.object(forKey: "defaultRate") as? Double ?? 1.0
        skipAdsEnabled = defaults.object(forKey: "skipAds") as? Bool ?? true
        configureSession()
        configureRemoteCommands()
    }

    private func configureSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            // Non-fatal: playback still works in most simulator configurations.
        }
    }

    func load(_ episode: Episode, autoplay: Bool = true) {
        let source: URL?
        if let local = episode.localURL { source = local }
        else { source = URL(string: episode.enclosureURL) }
        guard let url = source else { return }

        if let observer { player?.removeTimeObserver(observer); self.observer = nil }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = true
        self.player = player
        self.current = episode
        self.duration = episode.duration
        self.time = episode.playPosition
        self.skipSuppressedUntil = -1

        if episode.playPosition > 1 {
            player.seek(to: CMTime(seconds: episode.playPosition, preferredTimescale: 600))
        }
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main
        ) { [weak self] t in
            Task { @MainActor in self?.tick(t.seconds) }
        }
        if autoplay { play() }
        updateNowPlaying()
    }

    func play() {
        guard let player else { return }
        player.rate = Float(rate)
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        player?.pause()
        isPlaying = false
        persist()
        updateNowPlaying()
    }

    func toggle() { isPlaying ? pause() : play() }

    func seek(to seconds: Double) {
        guard let player else { return }
        let clamped = max(0, min(seconds, duration > 0 ? duration : seconds))
        // A deliberate seek into an ad shouldn't immediately bounce back out.
        skipSuppressedUntil = clamped + 1
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600))
        time = clamped
    }

    func skip(_ delta: Double) { seek(to: time + delta) }

    func undoLastSkip() {
        guard let event = lastSkip else { return }
        skipSuppressedUntil = event.to
        seek(to: event.from)
        lastSkip = nil
    }

    func dismissSkipToast() { lastSkip = nil }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite else { return }
        time = seconds
        if duration <= 0, let d = player?.currentItem?.duration.seconds, d.isFinite {
            duration = d
        }
        if let episode = current {
            episode.playPosition = seconds
        }
        guard skipAdsEnabled, let episode = current else { return }
        guard seconds > skipSuppressedUntil else { return }

        for segment in episode.activeAdSegments {
            let minSkip = 5.0
            guard segment.duration >= minSkip else { continue }
            if seconds >= segment.start && seconds < segment.end - 0.3 {
                let event = SkipEvent(from: seconds, to: segment.end)
                skipSuppressedUntil = segment.end
                player?.seek(to: CMTime(seconds: segment.end, preferredTimescale: 600))
                time = segment.end
                showSkipToast(event)
                break
            }
        }
    }

    private func showSkipToast(_ event: SkipEvent) {
        lastSkip = event
        skipToastTask?.cancel()
        skipToastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.lastSkip = nil }
        }
    }

    private func persist() {
        guard let episode = current else { return }
        episode.playPosition = time
    }

    // MARK: - Now Playing / remote controls

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }; return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }; return .success
        }
        center.skipForwardCommand.preferredIntervals = [30]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(30) }; return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(-15) }; return .success
        }
    }

    private func updateNowPlaying() {
        guard let episode = current else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: episode.title,
            MPMediaItemPropertyArtist: episode.podcast?.title ?? "",
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}

// MARK: - Annotation export (plans/MVP.md §5)

enum AnnotationExport {
    /// Exports at *episode* granularity, not annotation granularity: every
    /// detector prediction for an annotated episode ships alongside the user's
    /// corrections, so the file is an evaluation set rather than a bug list.
    static func build(episodes: [Episode]) -> String {
        var lines: [String] = []
        for episode in episodes where !episode.annotations.isEmpty {
            let segments = transcriptSegments(episode)
            var payload: [String: Any] = [
                "schema": 1,
                "episode": [
                    "show": episode.podcast?.title ?? "",
                    "feedURL": episode.podcast?.feedURL ?? "",
                    "guid": episode.guid,
                    "title": episode.title,
                    "duration": episode.duration
                ],
                "detector": [
                    "version": AdDetector.version,
                    "app": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
                ]
            ]
            payload["predictions"] = episode.adSegments
                .filter { $0.source == .detector }
                .map { segment in
                    [
                        "start": segment.start,
                        "end": segment.end,
                        "evidence": segment.evidence,
                        "user": segment.override == .notAnAd ? "rejected" : "confirmed"
                    ] as [String: Any]
                }
            payload["annotations"] = episode.annotations.map { note in
                [
                    "start": note.start, "end": note.end, "type": note.kind,
                    "category": note.category, "source": note.sourceKind,
                    "needsReview": note.needsReview
                ] as [String: Any]
            }
            // Transcript windows around every prediction and annotation.
            // Timestamps alone can't improve a lexical parser; we need words.
            var windows: [ClosedRange<Double>] = []
            for segment in episode.adSegments { windows.append((segment.start - 60)...(segment.end + 60)) }
            for note in episode.annotations { windows.append((note.start - 60)...(note.end + 60)) }
            let excerpt = segments.filter { seg in
                windows.contains { $0.contains(seg.start) || $0.contains(seg.end) }
            }
            payload["transcript"] = excerpt.map {
                ["start": $0.start, "end": $0.end, "text": $0.text] as [String: Any]
            }
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    static func write(_ contents: String) -> URL? {
        let url = URL.documentsDirectory.appending(path: "listenarc-annotations.jsonl")
        try? contents.write(to: url, atomically: true, encoding: .utf8)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
