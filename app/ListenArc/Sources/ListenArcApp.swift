import SwiftUI
import SwiftData
import UIKit
import ImageIO
import CryptoKit

@main
struct ListenArcApp: App {
    @State private var player: PlayerService
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    let container: ModelContainer?
    let storeError: String?
    let pipeline: Pipeline?
    let sharedContext: ModelContext?

    init() {
        // Before any other code reads the key.
        AppDefaults.register()
        AppTabMigration.migrate()
        BrandAppearance.apply()
        // Battery state reads `.unknown` until monitoring is on. The
        // scheduler's power window and the window history both need it.
        UIDevice.current.isBatteryMonitoringEnabled = true
        let player = PlayerService()
        _player = State(initialValue: player)
        DiagnosticContext.snapshot(reason: "process_launch")
        DiagnosticContext.updateObservers()
        ArtworkCache.configure()

        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self])
        do {
            let openedContainer = try ModelContainer(for: schema)
            // Deliberately the *main* context, not a second one. `Pipeline` and
            // `BackgroundWork` are both @MainActor, so a private context buys no
            // concurrency — it only splits ownership: UI code hands `process(_:)`
            // episodes belonging to `mainContext`, so the mutations register
            // there while the pipeline saves a context that has none of them.
            let context = openedContainer.mainContext
            Diagnostics.emit("store.open", outcome: "succeeded")
            try EpisodeRepository(context: context).migrateIdentities()
            container = openedContainer
            storeError = nil
            sharedContext = context
            let builtPipeline = Pipeline(context: context)
            pipeline = builtPipeline
            BackgroundWork.configure(
                pipeline: { [weak builtPipeline] in builtPipeline },
                context: { [weak context] in context })
            PreparationScheduler.configure(
                context: { [weak context] in context },
                pipeline: { [weak builtPipeline] in builtPipeline },
                player: { [weak player] in player })
            WatchSync.shared.configure(
                context: { [weak context] in context },
                pipeline: { [weak builtPipeline] in builtPipeline },
                isPlaying: { [weak player] id in player?.current?.episodeID == id })
        } catch {
            // Never replace a user's persistent library with an empty
            // in-memory store. Keep the original store and its audio files in
            // place so a subsequent launch or migration can recover them.
            container = nil
            storeError = error.localizedDescription
            sharedContext = nil
            pipeline = nil
            BackgroundWork.configure(pipeline: { nil }, context: { nil })
            Diagnostics.emit("store.open", outcome: "failed", error: error)
        }
    }

    var body: some Scene {
        WindowGroup {
            if let container, let pipeline {
                RootView()
                    .environment(player)
                    .modelContainer(container)
                    .environment(pipeline)
                    // Reconciliation belongs to `RootView.catchUpForegroundWork`,
                    // which already runs it on launch and on every activation and
                    // then acts on the result. Doing it here as well meant every
                    // foreground paid for the same library sweep twice.
                    .onChange(of: scenePhase) { _, phase in
                        DiagnosticContext.snapshot(reason: "scene_\(phase)")
                        switch phase {
                        case .background:
                            // Running stages keep going through the leaving
                            // grace window instead of pausing here.
                            PreparationScheduler.sceneDidEnterBackground()
                            BackgroundWork.scheduleAll()
                        case .active:
                            PreparationScheduler.sceneDidBecomeActive()
                        default:
                            break
                        }
                    }
            } else {
                StoreUnavailableView(message: storeError ?? "Unknown store error")
            }
        }
    }
}

private struct StoreUnavailableView: View {
    let message: String

    var body: some View {
        ContentUnavailableView {
            Label("Library unavailable", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text("Your downloaded audio was not deleted. ListenArc could not open its library store. Close and reopen the app to retry.")
            Text(message)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }
}

/// Build identity. The git hash cannot live in CFBundleVersion (digits and
/// periods only), so `scripts/release.sh` puts it in a custom key and this
/// surfaces it — otherwise there would be no way to tell which commit a
/// TestFlight build came from.
enum AppVersion {
    static var marketing: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }
    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
    }
    static var commit: String {
        Bundle.main.infoDictionary?["ListenArcGitCommit"] as? String ?? "dev"
    }
    /// Identifies the *source*, where `commit` identifies the history. A build
    /// made from an edited working tree shares its commit with the build
    /// before it and cannot be told apart by that alone.
    static var sourceHash: String {
        Bundle.main.infoDictionary?["ListenArcSourceHash"] as? String ?? "dev"
    }
    static var display: String { "\(marketing) (\(build))" }
}

@MainActor
enum ArtworkCache {
    private static let cache = NSCache<NSString, UIImage>()
    static let nowPlayingPixelSize = 600

    static func configure() {
        cache.totalCostLimit = 48 * 1_024 * 1_024
        cache.countLimit = 200
    }

    static func pixelSize(for displaySize: CGFloat) -> Int {
        max(80, min(1_200, Int((displaySize * 3).rounded())))
    }

    static func image(for url: String, pixelSize: Int = nowPlayingPixelSize) -> UIImage? {
        cache.object(forKey: key(url, pixelSize: pixelSize))
    }

    static func insert(_ image: UIImage, for url: String,
                       pixelSize: Int = nowPlayingPixelSize) {
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        cache.setObject(image, forKey: key(url, pixelSize: pixelSize), cost: cost)
    }

    private static func key(_ url: String, pixelSize: Int) -> NSString {
        "\(url)#\(pixelSize)" as NSString
    }
}

/// Decode artwork away from the main actor. ImageIO creates a thumbnail at the
/// requested size instead of decoding a 1400px feed image into every grid cell.
@MainActor
enum ArtworkLoader {
    static func image(from url: URL, pixelSize: Int) async -> UIImage? {
        let diagnosticSpan = DiagnosticSpan.begin("artwork.load")
        defer { diagnosticSpan?.end() }
        let cacheKey = "\(url.absoluteString)#\(pixelSize)"
        if let cached = await Task.detached(priority: .utility, operation: {
            ArtworkDiskCache.image(for: cacheKey, pixelSize: pixelSize)
        }).value {
            Diagnostics.emit("artwork.cache", outcome: "succeeded", fields: ["image_ref": DiagnosticRecorder.shared.reference(cacheKey)])
            return cached
        }

        let data: Data
        do {
            let response: URLResponse
            (data, response) = try await URLSession.shared.data(from: url)
            Diagnostics.emit("artwork.response", fields: ["image_ref": DiagnosticRecorder.shared.reference(cacheKey),
                "status": "\((response as? HTTPURLResponse)?.statusCode ?? 0)", "bytes": "\(data.count)"])
        } catch {
            Diagnostics.emit("artwork.network", outcome: error is CancellationError || (error as? URLError)?.code == .cancelled ? "canceled" : "failed",
                             fields: ["image_ref": DiagnosticRecorder.shared.reference(cacheKey)], error: error)
            return nil
        }
        guard !Task.isCancelled else {
            Diagnostics.emit("artwork.load", outcome: "canceled")
            return nil
        }

        let image: UIImage? = await Task.detached(priority: .utility) {
            guard let image = ArtworkDecoder.downsample(
                data: data, maxPixelSize: pixelSize) else { return nil }
            ArtworkDiskCache.insert(image, for: cacheKey)
            return image
        }.value
        Diagnostics.emit("artwork.decode", outcome: image == nil ? "failed" : "succeeded",
                         fields: ["image_ref": DiagnosticRecorder.shared.reference(cacheKey), "pixel_size": "\(pixelSize)"])
        return image
    }
}

private enum ArtworkDiskCache {
    nonisolated static func image(for key: String, pixelSize: Int) -> UIImage? {
        guard let data = try? Data(contentsOf: fileURL(for: key)) else { return nil }
        return ArtworkDecoder.downsample(data: data, maxPixelSize: pixelSize)
    }

    nonisolated static func insert(_ image: UIImage, for key: String) {
        guard let cgImage = image.cgImage else { return }
        let destinationURL = fileURL(for: key)
        try? FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(
            destinationURL as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(
            destination, cgImage,
            [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        _ = CGImageDestinationFinalize(destination)
    }

    nonisolated private static func fileURL(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return URL.cachesDirectory
            .appending(path: "Artwork", directoryHint: .isDirectory)
            .appending(path: "\(digest).jpg")
    }
}

private enum ArtworkDecoder {
    nonisolated static func downsample(data: Data, maxPixelSize: Int) -> UIImage? {
        guard maxPixelSize > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(
            source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

struct Artwork: View {
    let url: String?
    var size: CGFloat = 56
    var corner: CGFloat = 10

    @State private var loadedImage: UIImage?
    @State private var loadedURL: String?

    private var targetPixelSize: Int { ArtworkCache.pixelSize(for: size) }
    private var loadKey: String { "\(url ?? "")#\(targetPixelSize)" }

    init(url: String?, size: CGFloat = 56, corner: CGFloat = 10) {
        self.url = url
        self.size = size
        self.corner = corner
        let targetPixelSize = ArtworkCache.pixelSize(for: size)
        let cached = url.flatMap {
            ArtworkCache.image(for: $0, pixelSize: targetPixelSize)
        }
        _loadedImage = State(initialValue: cached)
        _loadedURL = State(initialValue: cached == nil ? nil : url)
    }

    var body: some View {
        Group {
            if let image = loadedImage, loadedURL == url {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Rectangle().fill(Palette.hatch.opacity(0.35))
                    ArcMark(line: Palette.secondary.opacity(0.6), hatch: Palette.hatch,
                            arc: Palette.secondary)
                        .padding(size * 0.18)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .accessibilityHidden(true)
        .task(id: loadKey) { await loadImage() }
    }

    private func loadImage() async {
        guard let url, let remoteURL = URL(string: url) else {
            loadedImage = nil
            loadedURL = nil
            return
        }

        if let cached = ArtworkCache.image(for: url, pixelSize: targetPixelSize) {
            loadedImage = cached
            loadedURL = url
            return
        }

        guard let image = await ArtworkLoader.image(from: remoteURL,
                                                    pixelSize: targetPixelSize),
              !Task.isCancelled else { return }
        ArtworkCache.insert(image, for: url, pixelSize: targetPixelSize)
        loadedImage = image
        loadedURL = url
    }
}
