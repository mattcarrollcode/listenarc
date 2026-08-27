import SwiftUI
import SwiftData
import UIKit
import ImageIO

@main
struct ListenArcApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    let container: ModelContainer?
    let storeError: String?
    let pipeline: Pipeline?
    let sharedContext: ModelContext?

    init() {
        // Before any other code reads the key.
        AdModelSettings.registerDefaults()

        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self, Playlist.self])
        do {
            let openedContainer = try ModelContainer(for: schema)
            // Deliberately the *main* context, not a second one. `Pipeline` and
            // `BackgroundWork` are both @MainActor, so a private context buys no
            // concurrency — it only splits ownership: UI code hands `process(_:)`
            // episodes belonging to `mainContext`, so the mutations register
            // there while the pipeline saves a context that has none of them.
            let context = openedContainer.mainContext
            container = openedContainer
            storeError = nil
            sharedContext = context
            pipeline = Pipeline(context: context)
        } catch {
            // Never replace a user's persistent library with an empty
            // in-memory store. Keep the original store and its audio files in
            // place so a subsequent launch or migration can recover them.
            container = nil
            storeError = error.localizedDescription
            sharedContext = nil
            pipeline = nil
            NSLog("ListenArc: unable to open the library store: %@", error.localizedDescription)
        }
    }

    var body: some Scene {
        WindowGroup {
            if let container, let pipeline, let sharedContext {
                RootView()
                    .modelContainer(container)
                    .environment(pipeline)
                    .task {
                        // Registration must happen before the app finishes
                        // launching, and the identifiers must match
                        // BGTaskSchedulerPermittedIdentifiers exactly.
                        BackgroundWork.register(
                            pipeline: { pipeline },
                            context: { sharedContext })
                        BackgroundDownloader.shared.activate()
                        BackgroundWork.reconcileDownloads(
                            in: sharedContext, pipeline: pipeline)
                    }
                    .onChange(of: scenePhase) { _, phase in
                        switch phase {
                        case .background:
                            BackgroundWork.scheduleAll()
                        case .active:
                            BackgroundWork.reconcileDownloads(
                                in: sharedContext, pipeline: pipeline)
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
    static var display: String { "\(marketing) (\(build))" }
}

// MARK: - Shared formatting

func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds)
    let h = total / 3600, m = (total % 3600) / 60, s = total % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s)
                 : String(format: "%d:%02d", m, s)
}

func formatDurationShort(_ seconds: Double) -> String {
    guard seconds > 0 else { return "" }
    let minutes = Int(seconds / 60)
    if minutes >= 60 { return "\(minutes / 60)h \(minutes % 60)m" }
    return "\(minutes) min"
}

@MainActor
enum ArtworkCache {
    private static let cache = NSCache<NSString, UIImage>()
    static let nowPlayingPixelSize = 600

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
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              !Task.isCancelled else { return nil }

        return await Task.detached(priority: .utility) {
            ArtworkDecoder.downsample(data: data, maxPixelSize: pixelSize)
        }.value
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
                    Rectangle().fill(.quaternary)
                    Image(systemName: "waveform")
                        .font(.system(size: size * 0.3))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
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
