import SwiftUI
import SwiftData

struct SearchView: View {
    @Environment(\.modelContext) private var context
    @Query private var podcasts: [Podcast]
    @State private var query = ""
    @State private var results: [SearchResult] = []
    @State private var top: [SearchResult] = []
    @State private var busy = false
    @State private var adding: String?

    private var subscribed: Set<String> { Set(podcasts.map(\.feedURL)) }
    private var shown: [SearchResult] { query.isEmpty ? top : results }

    var body: some View {
        NavigationStack {
            List {
                if !query.isEmpty && shown.isEmpty && !busy {
                    ContentUnavailableView.search(text: query)
                        .listRowSeparator(.hidden)
                }
                if query.isEmpty && !top.isEmpty {
                    Section("Popular") { rows }
                } else {
                    rows
                }
            }
            .listStyle(.plain)
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Podcasts")
            .onSubmit(of: .search) { Task { await runSearch() } }
            .overlay { if busy { ProgressView() } }
            .task { await loadTop() }
        }
    }

    private var rows: some View {
        ForEach(shown) { result in
            HStack(spacing: 12) {
                Artwork(url: result.artworkURL, size: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(result.title).font(.subheadline.weight(.medium)).lineLimit(2)
                    Text(result.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if subscribed.contains(result.feedURL) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else if adding == result.feedURL {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Add") { Task { await subscribe(result) } }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func loadTop() async {
        guard top.isEmpty else { return }
        top = (try? await PodcastSearch.top()) ?? []
    }

    private func runSearch() async {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        busy = true
        defer { busy = false }
        results = (try? await PodcastSearch.search(query)) ?? []
    }

    private func subscribe(_ result: SearchResult) async {
        adding = result.feedURL
        defer { adding = nil }
        guard let parsed = try? await FeedService.fetch(result.feedURL),
              !parsed.items.isEmpty else { return }
        var feed = parsed
        if feed.title.isEmpty { feed.title = result.title }
        if feed.author.isEmpty { feed.author = result.author }
        addPodcast(feed: result.feedURL, parsed: feed, context: context,
                   artworkFallback: result.artworkURL)
    }
}
