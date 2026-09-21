import SwiftData
import SwiftUI

/// Followed shows, with podcast discovery reachable from the search button.
struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query(filter: #Predicate<Podcast> { $0.isFollowed }, sort: \Podcast.addedAt, order: .reverse) private var podcasts: [Podcast]
    @State private var showingSearch = false
    @State private var counts: [String: ShowCounts] = [:]

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 16)]

    struct ShowCounts: Equatable {
        var ready = 0
        var fresh = 0
    }

    var body: some View {
        NavigationStack {
            Group {
                if podcasts.isEmpty {
                    ScrollView {
                        EmptyState(title: "Your shows live here",
                                   message: "Follow a show from Search, or import your subscriptions from another app.") {
                            Button("Find a show") { showingSearch = true }
                                .buttonStyle(.brandFilledCompact)
                        }
                        .padding(.top, 60)
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
                            ForEach(podcasts) { podcast in
                                NavigationLink(value: podcast) {
                                    ShowTile(podcast: podcast, counts: counts[podcast.feedURL])
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(16)
                    }
                    .refreshable {
                        await FeedRefresh.refreshAll(podcasts, context: context, app: app,
                                                     pipeline: pipeline)
                        await refreshCounts()
                    }
                }
            }
            .background(Palette.ground)
            .navigationTitle("Library")
            .navigationDestination(for: Podcast.self) { ShowDetailView(podcast: $0) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingSearch = true } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("Search podcasts")
                }

            }
            .navigationDestination(isPresented: $showingSearch) { SearchView() }
            .task(id: podcasts.count) { await refreshCounts() }
        }
    }

    /// Two counts per show from the store, not by faulting each back catalogue.
    private func refreshCounts() async {
        let ready = ProcessingState.ready.rawValue
        let finishedChapters: [String?] = ["complete", "empty", "unavailable"]
        let week = Date.now.addingTimeInterval(-7 * 24 * 60 * 60)
        var result: [String: ShowCounts] = [:]
        for podcast in podcasts {
            let feed = podcast.feedURL
            let readyCount = (try? context.fetchCount(FetchDescriptor<Episode>(predicate: #Predicate {
                $0.podcast?.feedURL == feed && $0.processingRaw == ready && !$0.isPlayed
                    && finishedChapters.contains($0.chapterOutcome)
            }))) ?? 0
            let freshCount = (try? context.fetchCount(FetchDescriptor<Episode>(predicate: #Predicate {
                $0.podcast?.feedURL == feed && $0.pubDate >= week && !$0.isPlayed
                    && ($0.processingRaw != ready || !finishedChapters.contains($0.chapterOutcome))
            }))) ?? 0
            result[feed] = ShowCounts(ready: readyCount, fresh: freshCount)
            // A large subscription list must not monopolize launch/scrolling
            // while its two per-show database counts are refreshed.
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
        }
        if result != counts { counts = result }
    }
}

private struct ShowTile: View {
    let podcast: Podcast
    let counts: LibraryView.ShowCounts?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Artwork(url: podcast.artworkURL, size: 160, corner: 18)
                .frame(maxWidth: .infinity)
            Text(podcast.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Palette.text)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Text(status)
                .font(.meta(.caption2))
                .foregroundStyle(Palette.secondary)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }

    private var status: String {
        guard let counts, counts.ready + counts.fresh > 0 else { return podcast.author }
        var parts: [String] = []
        if counts.ready > 0 { parts.append("\(counts.ready) ready") }
        if counts.fresh > 0 { parts.append("\(counts.fresh) new") }
        return parts.joined(separator: " · ")
    }
}
