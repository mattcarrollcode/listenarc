import SwiftUI
import SwiftData
import UIKit

@main
struct ListenArcApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    let container: ModelContainer?
    let storeError: String?

    init() {
        let schema = Schema([Podcast.self, Episode.self, AdSegment.self,
                             Chapter.self, Annotation.self, Playlist.self])
        do {
            container = try ModelContainer(for: schema)
            storeError = nil
        } catch {
            // Never replace a user's persistent library with an empty
            // in-memory store. Keep the original store and its audio files in
            // place so a subsequent launch or migration can recover them.
            container = nil
            storeError = error.localizedDescription
            NSLog("ListenArc: unable to open the library store: %@", error.localizedDescription)
        }
    }

    var body: some Scene {
        WindowGroup {
            if let container {
                RootView()
                    .modelContainer(container)
                    .task {
                        // Registration must happen before the app finishes
                        // launching, and the identifiers must match
                        // BGTaskSchedulerPermittedIdentifiers exactly.
                        let context = ModelContext(container)
                        BackgroundWork.register(
                            pipeline: { Pipeline(context: context) },
                            context: { context })
                        BackgroundDownloader.shared.activate()
                        BackgroundWork.reconcileDownloads(in: context)
                    }
                    .onChange(of: scenePhase) { _, phase in
                        switch phase {
                        case .background:
                            BackgroundWork.scheduleAll()
                        case .active:
                            let context = ModelContext(container)
                            BackgroundWork.reconcileDownloads(in: context)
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

    static func image(for url: String) -> UIImage? {
        cache.object(forKey: url as NSString)
    }

    static func insert(_ image: UIImage, for url: String) {
        cache.setObject(image, forKey: url as NSString)
    }
}

struct Artwork: View {
    let url: String?
    var size: CGFloat = 56
    var corner: CGFloat = 10

    @State private var loadedImage: UIImage?
    @State private var loadedURL: String?

    init(url: String?, size: CGFloat = 56, corner: CGFloat = 10) {
        self.url = url
        self.size = size
        self.corner = corner
        let cached = url.flatMap { ArtworkCache.image(for: $0) }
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
        .task(id: url) { await loadImage() }
    }

    private func loadImage() async {
        guard let url, let remoteURL = URL(string: url) else {
            loadedImage = nil
            loadedURL = nil
            return
        }

        if let cached = ArtworkCache.image(for: url) {
            loadedImage = cached
            loadedURL = url
            return
        }

        guard let (data, _) = try? await URLSession.shared.data(from: remoteURL),
              !Task.isCancelled,
              let image = UIImage(data: data) else { return }
        ArtworkCache.insert(image, for: url)
        loadedImage = image
        loadedURL = url
    }
}
