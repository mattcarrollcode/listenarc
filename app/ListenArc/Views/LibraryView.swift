import SwiftUI
import SwiftData

/// Subscriptions and podcast search on one screen.
///
/// These were two tabs, and the split was arbitrary: finding a show and
/// opening a show you already follow are the same intent a moment apart. The
/// search field is the only control; what it lists is decided by whether it is
/// active, which is `isSearching` rather than "is the query empty" — an empty
/// query while searching still means "show me something to add", which is what
/// the popular list is for.
struct LibraryView: View {
    @State private var query = ""

    var body: some View {
        NavigationStack {
            LibraryContent(query: $query)
                .navigationTitle("Library")
                .navigationDestination(for: Podcast.self) {
                    ShowDetailView(podcast: $0)
                }
                // Applied to the content, not the stack, so `isSearching`
                // reaches `LibraryContent` and everything below it.
                .searchable(text: $query, prompt: "Podcasts")
        }
    }
}

private struct LibraryContent: View {
    @Binding var query: String
    @Environment(\.isSearching) private var isSearching
    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query(sort: \Podcast.addedAt, order: .reverse) private var podcasts: [Podcast]

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 16)]

    var body: some View {
        Group {
            if isSearching {
                PodcastSearchList(query: query)
            } else if podcasts.isEmpty {
                ContentUnavailableView {
                    Label("No subscriptions", systemImage: "square.stack")
                } description: {
                    Text("Search above to find a show to follow.")
                }
            } else {
                subscriptions
            }
        }
        .refreshable { await refreshAll() }
    }

    private var subscriptions: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(podcasts) { podcast in
                    NavigationLink(value: podcast) {
                        VStack(alignment: .leading, spacing: 8) {
                            Artwork(url: podcast.artworkURL, size: 160, corner: 14)
                                .frame(maxWidth: .infinity)
                            Text(podcast.title)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text(podcast.author)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding()
        }
    }

    private func refreshAll() async {
        await FeedRefresh.refreshAll(
            podcasts, context: context, app: app, pipeline: pipeline)
    }
}
