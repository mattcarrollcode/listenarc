import SwiftUI
import SwiftData

struct FeedView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query(sort: \Episode.pubDate, order: .reverse) private var episodes: [Episode]
    @Query private var podcasts: [Podcast]

    private var recentEpisodes: [Episode] {
        let cutoff = Date.now.addingTimeInterval(-30 * 24 * 60 * 60)
        return episodes
            .filter {
                $0.pubDate >= cutoff && $0.podcast != nil &&
                !EpisodeAutomation.retentionLapsed($0)
            }
            .sorted {
                if $0.isCompleted != $1.isCompleted {
                    return !$0.isCompleted
                }
                return $0.pubDate > $1.pubDate
            }
    }

    var body: some View {
        NavigationStack {
            Group {
                if podcasts.isEmpty {
                    ContentUnavailableView {
                        Label("No subscriptions", systemImage: "newspaper")
                    } description: {
                        Text("Subscribe to a podcast to see its recent episodes here.")
                    }
                } else if recentEpisodes.isEmpty {
                    ContentUnavailableView {
                        Label("No recent episodes", systemImage: "calendar.badge.clock")
                    } description: {
                        Text("New episodes from your subscriptions will appear here for 30 days.")
                    }
                } else {
                    List(recentEpisodes) { episode in
                        FeedEpisodeRow(episode: episode)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle("Feed")
            .navigationDestination(for: Episode.self) { EpisodeDetailView(episode: $0) }
            .refreshable { await refresh() }
        }
    }

    private func refresh() async {
        for podcast in podcasts {
            guard let parsed = try? await FeedService.fetch(podcast.feedURL) else { continue }
            addPodcast(feed: podcast.feedURL, parsed: parsed, context: context,
                       app: app, pipeline: pipeline)
        }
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

                if episode.isCompleted {
                    Label("Played", systemImage: "checkmark.circle.fill")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                        .labelStyle(.titleAndIcon)
                }

                Button {
                    if isQueued {
                        EpisodeAutomation.removeFromQueue(episode, context: context)
                    } else {
                        EpisodeAutomation.queue(episode, context: context,
                                                app: app, pipeline: pipeline)
                    }
                } label: {
                    Image(systemName: isQueued ? "checkmark.circle.fill" : "text.append")
                        .font(.subheadline)
                        .foregroundStyle(isQueued ? .green : .secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .opacity(episode.isCompleted ? 0.5 : 1)
        .padding(.vertical, 4)
    }
}
