import SwiftUI
import SwiftData

struct FeedView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query private var episodes: [Episode]
    @Query private var podcasts: [Podcast]
    @State private var visible: [Episode] = []

    init() {
        let cutoff = Date.now.addingTimeInterval(-31 * 24 * 60 * 60)
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.pubDate >= cutoff },
            sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
        descriptor.fetchLimit = 2_000
        _episodes = Query(descriptor)
    }

    var body: some View {
        let visibleEpisodes = visible
        NavigationStack {
            Group {
                if podcasts.isEmpty {
                    ContentUnavailableView {
                        Label("No subscriptions", systemImage: "newspaper")
                    } description: {
                        Text("Subscribe to a podcast to see its recent episodes here.")
                    }
                } else if visibleEpisodes.isEmpty {
                    ContentUnavailableView {
                        Label("No recent episodes", systemImage: "calendar.badge.clock")
                    } description: {
                        Text("New episodes from your subscriptions will appear here for 30 days.")
                    }
                } else {
                    List(visibleEpisodes) { episode in
                        FeedEpisodeRow(episode: episode)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Feed")
            .navigationDestination(for: Episode.self) { EpisodeDetailView(episode: $0) }
            .refreshable { await refresh() }
            .task { refreshVisible() }
            // Two Ints, not a string per episode: this is read on every body
            // pass, so the change key has to be cheaper than the work it guards.
            .onChange(of: feedRevision) { _, _ in refreshVisible() }
            .onChange(of: app.playedRetention) { _, _ in refreshVisible() }
        }
    }

    /// Insertions, deletions, and played-state flips all reorder the feed.
    private var feedRevision: [Int] {
        [episodes.count, episodes.reduce(into: 0) { if $1.isCompleted { $0 += 1 } }]
    }

    private func refreshVisible() {
        let cutoff = Date.now.addingTimeInterval(-30 * 24 * 60 * 60)
        let retention = app.playedRetention
        let now = Date.now
        visible = episodes
            .filter {
                $0.pubDate >= cutoff && $0.podcast != nil &&
                !EpisodeAutomation.retentionLapsed($0, now: now, retention: retention)
            }
            .sorted {
                if $0.isCompleted != $1.isCompleted {
                    return !$0.isCompleted
                }
                return $0.pubDate > $1.pubDate
            }
    }

    private func refresh() async {
        await FeedRefresh.refreshAll(
            podcasts, context: context, app: app, pipeline: pipeline)
    }
}

private struct FeedEpisodeRow: View {
    let episode: Episode
    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline

    private var isQueued: Bool { episode.addedToQueueAt != nil }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            NavigationLink(value: episode) {
                HStack(alignment: .top, spacing: 12) {
                    Artwork(url: episode.podcast?.artworkURL, size: 52, corner: 9)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(episode.podcast?.title ?? "")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Text(episode.pubDate, format: .dateTime.month().day())
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        Text(episode.title)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                        if !episode.subtitle.isEmpty {
                            Text(episode.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
            }

            VStack(spacing: 12) {
                Button {
                    if player.load(episode) { app.showingPlayer = true }
                } label: {
                    Image(systemName: "play.circle.fill")
                        .font(.title3)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play \(episode.title)")

                if episode.isCompleted {
                    Label("Played", systemImage: "checkmark.circle.fill")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                        .labelStyle(.titleAndIcon)
                }

                EpisodeQueueButton(episode: episode) { isQueued in
                    Image(systemName: isQueued ? "checkmark.circle.fill" : "text.append")
                        .font(.subheadline)
                        .foregroundStyle(isQueued ? .green : .secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isQueued ? "Remove from queue" : "Add to queue")
            }
        }
        .opacity(episode.isCompleted ? 0.5 : 1)
        .padding(.vertical, 4)
    }
}
