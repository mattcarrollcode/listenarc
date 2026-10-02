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

/// An episode's page in its own sheet.
struct EpisodeSheet: View {
    let episode: Episode

    var body: some View {
        NavigationStack { EpisodeDetailView(episode: episode) }
    }
}

/// A show's page in its own sheet.
struct ShowSheet: View {
    let podcast: Podcast

    var body: some View {
        NavigationStack { ShowDetailView(podcast: podcast) }
    }
}
