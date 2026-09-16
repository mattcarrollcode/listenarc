import SwiftData
import SwiftUI

/// Opening a feed does not follow it. Its persisted episodes can be queued
/// individually, and following later reuses the same identities and artifacts.
struct PodcastBrowseView: View {
    let result: SearchResult
    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @State private var podcast: Podcast?
    @State private var error: String?

    var body: some View {
        Group {
            if let podcast {
                ShowDetailView(podcast: podcast)
            } else if let error {
                ContentUnavailableView {
                    Label("Couldn't load this show", systemImage: "wifi.exclamationmark")
                } description: { Text(error) } actions: {
                    Button("Try again") { Task { await load() } }
                }
            } else {
                ProgressView("Loading episodes…")
            }
        }
        .task { if podcast == nil { await load() } }
    }

    private func load() async {
        error = nil
        do {
            guard var feed = try await FeedService.fetch(result.feedURL) else {
                throw FeedMergeError.noPlayableEpisodes
            }
            try Task.checkCancellation()
            if feed.title.isEmpty { feed.title = result.title }
            if feed.author.isEmpty { feed.author = result.author }
            podcast = try addPodcast(feed: result.feedURL, parsed: feed, context: context,
                                     artworkFallback: result.artworkURL,
                                     pipeline: pipeline, follow: false)
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}
