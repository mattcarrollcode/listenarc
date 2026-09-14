import Foundation
import MediaPlayer
import UIKit

struct PlaybackNowPlayingSnapshot: Equatable, Sendable {
    let title: String
    let artist: String
    let artworkURL: String?
    let elapsed: Double
    let duration: Double?
    let rate: Double
    /// Zero-based, as MediaPlayer expects.
    var chapterNumber: Int? = nil
    var chapterCount: Int? = nil
}

struct PlaybackRemoteCommands: Sendable {
    let play: @MainActor @Sendable () -> Void
    let pause: @MainActor @Sendable () -> Void
    let skipForward: @MainActor @Sendable () -> Void
    let skipBackward: @MainActor @Sendable () -> Void
    let next: @MainActor @Sendable () -> Void
}

@MainActor
protocol PlaybackPublishing: AnyObject {
    func installRemoteCommands(_ commands: PlaybackRemoteCommands)
    func publish(_ snapshot: PlaybackNowPlayingSnapshot)
    func clear()
    func setNextEnabled(_ enabled: Bool)
}

/// Owns every MediaPlayer side effect, including artwork generation and
/// command registration. PlayerService only supplies validated snapshots and
/// command intentions.
@MainActor
final class SystemPlaybackPublisher: PlaybackPublishing {
    private var commandTargets: [(MPRemoteCommand, Any)] = []
    isolated deinit {
        for (command, token) in commandTargets { command.removeTarget(token) }
    }

    func uninstallRemoteCommands() {
        for (command, token) in commandTargets { command.removeTarget(token) }
        commandTargets.removeAll()
    }

    private var snapshot: PlaybackNowPlayingSnapshot?
    private var artworkTask: Task<Void, Never>?
    private var artwork: MPMediaItemArtwork?
    private var artworkURL: String?

    func installRemoteCommands(_ commands: PlaybackRemoteCommands) {
        uninstallRemoteCommands()
        let center = MPRemoteCommandCenter.shared()
        let play = center.playCommand.addTarget { _ in
            Task { @MainActor in
                Diagnostics.emit("playback.remote_command", fields: ["command": "play"])
                commands.play()
            }
            return .success
        }
        let pause = center.pauseCommand.addTarget { _ in
            Task { @MainActor in
                Diagnostics.emit("playback.remote_command", fields: ["command": "pause"])
                commands.pause()
            }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [30]
        let forward = center.skipForwardCommand.addTarget { _ in
            Task { @MainActor in
                Diagnostics.emit("playback.remote_command", fields: ["command": "skipForward"])
                commands.skipForward()
            }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [15]
        let backward = center.skipBackwardCommand.addTarget { _ in
            Task { @MainActor in
                Diagnostics.emit("playback.remote_command", fields: ["command": "skipBackward"])
                commands.skipBackward()
            }
            return .success
        }
        let next = center.nextTrackCommand.addTarget { _ in
            Task { @MainActor in
                Diagnostics.emit("playback.remote_command", fields: ["command": "next"])
                commands.next()
            }
            return .success
        }
        center.nextTrackCommand.isEnabled = false
        commandTargets = [(center.playCommand, play), (center.pauseCommand, pause),
                          (center.skipForwardCommand, forward), (center.skipBackwardCommand, backward),
                          (center.nextTrackCommand, next)]
    }

    func publish(_ snapshot: PlaybackNowPlayingSnapshot) {
        self.snapshot = snapshot
        if artworkURL != snapshot.artworkURL {
            artworkTask?.cancel()
            artwork = nil
            artworkURL = snapshot.artworkURL
            loadArtwork(from: snapshot.artworkURL)
        }
        write(snapshot)
    }

    func clear() {
        snapshot = nil
        artworkTask?.cancel()
        artworkTask = nil
        artwork = nil
        artworkURL = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func setNextEnabled(_ enabled: Bool) {
        MPRemoteCommandCenter.shared().nextTrackCommand.isEnabled = enabled
    }

    private func write(_ snapshot: PlaybackNowPlayingSnapshot) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: snapshot.title,
            MPMediaItemPropertyArtist: snapshot.artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: snapshot.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.rate
        ]
        if let duration = snapshot.duration {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let number = snapshot.chapterNumber, let count = snapshot.chapterCount {
            info[MPNowPlayingInfoPropertyChapterNumber] = number
            info[MPNowPlayingInfoPropertyChapterCount] = count
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func loadArtwork(from artworkString: String?) {
        guard let artworkString, let url = URL(string: artworkString) else { return }
        if let cached = ArtworkCache.image(for: artworkString, pixelSize: 600),
           let artwork = Self.makeArtwork(for: cached) {
            self.artwork = artwork
            if let snapshot { write(snapshot) }
            return
        }

        artworkTask = Task { @MainActor [weak self] in
            guard let image = await ArtworkLoader.image(from: url, pixelSize: 600),
                  !Task.isCancelled,
                  let artwork = Self.makeArtwork(for: image),
                  self?.artworkURL == artworkString else { return }
            ArtworkCache.insert(image, for: artworkString, pixelSize: 600)
            self?.artwork = artwork
            if let snapshot = self?.snapshot { self?.write(snapshot) }
        }
    }

    /// MediaPlayer invokes this handler on a background queue. Core Graphics
    /// keeps the resizing closure free of main-actor UIKit drawing APIs.
    nonisolated private static func makeArtwork(for image: UIImage) -> MPMediaItemArtwork? {
        let size = image.size
        guard size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        let bounded = image.preparingThumbnail(of: CGSize(width: 600, height: 600)) ?? image
        guard let source = bounded.cgImage else { return nil }
        let boundsSize = CGSize(width: source.width, height: source.height)

        return MPMediaItemArtwork(boundsSize: boundsSize) { requested in
            let fallback = UIImage(cgImage: source, scale: 1, orientation: .up)
            guard requested.width.isFinite, requested.height.isFinite else { return fallback }
            let width = Int(requested.width.rounded())
            let height = Int(requested.height.rounded())
            guard width > 0, height > 0 else { return fallback }
            if width == source.width && height == source.height { return fallback }

            let space = source.colorSpace ?? CGColorSpaceCreateDeviceRGB()
            guard let context = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: 0, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return fallback }
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let scaled = context.makeImage() else { return fallback }
            return UIImage(cgImage: scaled, scale: 1, orientation: .up)
        }
    }
}
