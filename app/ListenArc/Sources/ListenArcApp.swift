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
        ProgressiveDownloads.shared.onFailure = { [weak player] id in
            player?.streamAfterProgressiveFailure(id)
        }
        DiagnosticContext.snapshot(reason: "process_launch")
        DiagnosticContext.updateObservers()
        ArtworkCache.configure()

        let schema = LibrarySchema.current
        do {
            let openedContainer = try ModelContainer(for: schema,
                configurations: ModelConfiguration(schema: schema, cloudKitDatabase: .none))
            // Deliberately the *main* context, not a second one. `Pipeline` and
            // `BackgroundWork` are both @MainActor, so a private context buys no
            // concurrency — it only splits ownership: UI code hands `process(_:)`
            // episodes belonging to `mainContext`, so the mutations register
            // there while the pipeline saves a context that has none of them.
            let context = openedContainer.mainContext
            try LibraryPeerKeys.ensureInstallationIdentity(in: context)
            // Every writer explicitly saves through Persistence, where its
            // portable state and pending replication are committed together.
            context.autosaveEnabled = false
            Diagnostics.emit("store.open", outcome: "succeeded")
            try EpisodeRepository(context: context).migrateIdentities()
            try LibraryTransferStore.replayPreferences(context: context)
            try LibrarySyncStore.replaySharedPreferences(in: context)
            AdModelSettings.skipModelBlocks = UserDefaults.standard.bool(forKey: AdModelSettings.skipModelBlocksKey)
            PlayedRetention.current = PlayedRetention(rawValue: UserDefaults.standard.string(forKey: PlayedRetention.defaultsKey) ?? "") ?? .threeDays
            player.reloadPreferencesAfterImport()
            container = openedContainer
            storeError = nil
            sharedContext = context
            let builtPipeline = Pipeline(context: context)
            pipeline = builtPipeline
            LibrarySyncCoordinator.shared.configure(context: context, pipeline: builtPipeline, player: player)
            BackgroundWork.configure(
                pipeline: { [weak builtPipeline] in builtPipeline },
                context: { [weak context] in context })
            PreparationScheduler.configure(
                context: { [weak context] in context },
                pipeline: { [weak builtPipeline] in builtPipeline },
                player: { [weak player] in player })
            player.attach(modelContext: context)
            CarPlayLibrary.shared.configure(context: context, player: player)
            WatchSync.shared.configure(
                context: { [weak context] in context },
                pipeline: { [weak builtPipeline] in builtPipeline },
                isPlaying: { [weak player] id in
                    player?.current?.episodeID == id && (player?.playbackRequested == true || player?.isPlaying == true)
                }, player: player)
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
                            LibrarySyncCoordinator.shared.sceneChanged(active: false)
                            if let sharedContext {
                                Persistence.save(sharedContext, operation: "Checkpoint portable settings", pipeline: pipeline)
                            }
                            // Running stages keep going through the leaving
                            // grace window instead of pausing here.
                            PreparationScheduler.sceneDidEnterBackground()
                            BackgroundWork.scheduleAll()
                        case .active:
                            LibrarySyncCoordinator.shared.sceneChanged(active: true)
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
final class ArtworkLoader {
    // A disappearing cell cancels its waiter, never the shared work. A second
    // cell (or the next appearance) can use the result, even during fast scrolls.
    private var pending: [String: Task<UIImage?, Never>] = [:]
    private var downloads: [URL: Task<Data?, Never>] = [:]
    private static let shared = ArtworkLoader(session: {
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 20
        return URLSession(configuration: configuration)
    }())
    private let session: URLSession

    init(session: URLSession) { self.session = session }

    static func image(from url: URL, pixelSize: Int) async -> UIImage? {
        await shared.loadImage(from: url, pixelSize: pixelSize)
    }

    func loadImage(from url: URL, pixelSize: Int) async -> UIImage? {
        guard pixelSize > 0 else { return nil }
        if let cached = ArtworkCache.image(for: url.absoluteString, pixelSize: pixelSize) {
            return cached
        }
        let key = "\(url.absoluteString)#\(pixelSize)"
        if let work = pending[key] { return await work.value }
        let work = Task { @MainActor [self] in
            defer { pending[key] = nil }
            let image = await load(from: url, key: key, pixelSize: pixelSize)
            if let image {
                ArtworkCache.insert(image, for: url.absoluteString, pixelSize: pixelSize)
            }
            return image
        }
        pending[key] = work
        return await work.value
    }

    private func load(from url: URL, key: String, pixelSize: Int) async -> UIImage? {
        let span = DiagnosticSpan.begin("artwork.load")
        defer { span?.end() }
        if let cached = await Task.detached(priority: .utility, operation: {
            ArtworkDiskCache.image(for: key, pixelSize: pixelSize)
        }).value {
            Diagnostics.emit("artwork.cache", outcome: "succeeded")
            return cached
        }
        guard let data = await data(from: url) else { return nil }
        return await Task.detached(priority: .utility) {
            guard let image = ArtworkDecoder.downsample(data: data, maxPixelSize: pixelSize) else {
                return nil as UIImage?
            }
            ArtworkDiskCache.insert(image, for: key)
            return image
        }.value
    }

    // Different display sizes share the original download as well. URLSession's
    // cache retains publisher-cacheable originals between these short jobs.
    private func data(from url: URL) async -> Data? {
        if let work = downloads[url] { return await work.value }
        let work = Task { @MainActor [self] () -> Data? in
            defer { downloads[url] = nil }
            for attempt in 0..<3 {
                do {
                    let (data, response) = try await session.data(from: url)
                    Diagnostics.emit("artwork.response", fields: [
                        "image_ref": DiagnosticRecorder.shared.reference(url.absoluteString),
                        "status": "\((response as? HTTPURLResponse)?.statusCode ?? 0)",
                        "bytes": "\(data.count)"])
                    if let http = response as? HTTPURLResponse,
                       !(200..<300).contains(http.statusCode) {
                        if http.statusCode != 429 && http.statusCode < 500 { return nil }
                        throw URLError(.badServerResponse)
                    }
                    return data
                } catch {
                    Diagnostics.emit("artwork.network", outcome: "failed", error: error)
                    if attempt < 2 { try? await Task.sleep(for: .seconds(attempt + 1)) }
                }
            }
            return nil
        }
        downloads[url] = work
        return await work.value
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
        // Readers must never observe a partially encoded JPEG at startup.
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(
            destination, cgImage,
            [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return }
        try? (data as Data).write(to: destinationURL, options: .atomic)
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

    @Environment(\.scenePhase) private var scenePhase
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
        .task(id: "\(loadKey)#\(scenePhase == .active)") {
            // Retry placeholders when connectivity may have changed while away.
            guard scenePhase == .active else { return }
            await loadImage()
        }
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
