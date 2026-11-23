import SwiftData
import SwiftUI

/// Everything except Home opens as a sheet floating over it, dismissed by
/// pulling down. Sheets are hosted in a separate view hierarchy, so the app's
/// observable services are read here, on the presenting side, and injected.
private struct AppSheet<Item: Identifiable, SheetContent: View>: ViewModifier {
    @Binding var item: Item?
    let sheetContent: (Item) -> SheetContent

    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline

    func body(content: Content) -> some View {
        content.sheet(item: $item) { item in
            sheetContent(item)
                .miniPlayerInset()
                .modifier(LocalNowPlayingHost())
                .environment(player)
                .environment(app)
                .environment(pipeline)
                .modelContext(context)
                .tint(Palette.tint)
                .presentationDragIndicator(.visible)
                .presentationBackground(Palette.ground)
        }
    }
}

/// A `Bool`-driven sheet expressed as an optional item.
struct SheetToken: Identifiable, Hashable {
    let id: String
}

extension View {
    func appSheet<Item: Identifiable, Content: View>(
        item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        modifier(AppSheet(item: item, sheetContent: content))
    }

    func appSheet<Content: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        modifier(AppSheet(
            item: Binding(get: { isPresented.wrappedValue ? SheetToken(id: "sheet") : nil },
                          set: { isPresented.wrappedValue = $0 != nil }),
            sheetContent: { _ in content() }))
    }
}

/// An episode's screen in its own sheet.
struct EpisodeSheet: View {
    let episode: Episode

    var body: some View {
        NavigationStack { EpisodeScreen(.episode(episode)) }
    }
}

// MARK: Now Playing and the mini player

/// Opens Now Playing over the screen that asks. A sheet cannot be presented
/// from a level that is already presenting one, so Root and every sheet each
/// present their own and pass this action to the views inside.
struct OpenNowPlayingAction {
    let open: @MainActor () -> Void
    @MainActor func callAsFunction() { open() }
}

extension EnvironmentValues {
    @Entry var openNowPlaying = OpenNowPlayingAction(open: {})
}

private struct NowPlayingHost: ViewModifier {
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content
            .environment(\.openNowPlaying, OpenNowPlayingAction { isPresented = true })
            .appSheet(isPresented: $isPresented) {
                NavigationStack { EpisodeScreen(.nowPlaying) }
            }
    }
}

private struct LocalNowPlayingHost: ViewModifier {
    @State private var isPresented = false

    func body(content: Content) -> some View {
        content.modifier(NowPlayingHost(isPresented: $isPresented))
    }
}

/// Set by a screen showing the playing episode, where the mini player would
/// only repeat it. Any such screen in a stack hides it for the whole stack.
private struct ShowsCurrentEpisodeKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// The mini player at the bottom of a screen while something is loaded.
private struct MiniPlayerInset: ViewModifier {
    @Environment(PlayerService.self) private var player
    @State private var covered = false

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(ShowsCurrentEpisodeKey.self) { covered = $0 }
            .safeAreaInset(edge: .bottom) {
                if player.current != nil, !covered {
                    MiniPlayer()
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                }
            }
    }
}

extension View {
    /// Presents Now Playing at Root, driven by `isPresented`.
    func nowPlayingHost(isPresented: Binding<Bool>) -> some View {
        modifier(NowPlayingHost(isPresented: isPresented))
    }

    func miniPlayerInset() -> some View { modifier(MiniPlayerInset()) }

    func showsCurrentEpisode(_ shows: Bool) -> some View {
        preference(key: ShowsCurrentEpisodeKey.self, value: shows)
    }
}

/// A show's page in its own sheet.
struct ShowSheet: View {
    let podcast: Podcast

    var body: some View {
        NavigationStack { ShowDetailView(podcast: podcast) }
    }
}
