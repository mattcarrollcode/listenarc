import SwiftUI
import SwiftData

struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query(sort: \Podcast.addedAt, order: .reverse) private var podcasts: [Podcast]
    @State private var refreshing = false

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 16)]

    var body: some View {
        NavigationStack {
            Group {
                if podcasts.isEmpty {
                    ContentUnavailableView {
                        Label("No subscriptions", systemImage: "square.stack")
                    } description: {
                        Text("Find a show in Search to get started.")
                    }
                } else {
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
            }
            .navigationTitle("Library")
            .navigationDestination(for: Podcast.self) { ShowDetailView(podcast: $0) }
            .refreshable { await refreshAll() }
        }
    }

    private func refreshAll() async {
        for podcast in podcasts {
            guard let parsed = try? await FeedService.fetch(podcast.feedURL) else { continue }
            addPodcast(feed: podcast.feedURL, parsed: parsed, context: context,
                       app: app, pipeline: pipeline)
        }
    }
}
