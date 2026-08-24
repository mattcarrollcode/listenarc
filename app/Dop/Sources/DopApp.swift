import SwiftUI
import SwiftData

@main
struct ListenArcApp: App {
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

struct Artwork: View {
    let url: String?
    var size: CGFloat = 56
    var corner: CGFloat = 10

    var body: some View {
        AsyncImage(url: url.flatMap(URL.init(string:))) { phase in
            switch phase {
            case .success(let image):
                image.resizable().aspectRatio(contentMode: .fill)
            default:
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
    }
}
