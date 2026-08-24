import SwiftUI
import SwiftData

struct ShowDetailView: View {
    let podcast: Podcast
    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app

    var episodes: [Episode] {
        podcast.episodes.sorted { $0.pubDate > $1.pubDate }
    }

    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 14) {
                    Artwork(url: podcast.artworkURL, size: 96, corner: 12)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(podcast.title).font(.headline).lineLimit(3)
                        Text(podcast.author).font(.subheadline).foregroundStyle(.secondary)
                        Text("\(episodes.count) episodes")
                            .font(.caption).foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .listRowSeparator(.hidden)
                if !podcast.summary.isEmpty {
                    Text(podcast.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .listRowSeparator(.hidden)
                }
            }

            Section("Episodes") {
                ForEach(episodes) { episode in
                    EpisodeRow(episode: episode)
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(podcast.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Menu {
                NavigationLink {
                    PodcastSettingsView(podcast: podcast)
                } label: {
                    Label("Podcast settings", systemImage: "gearshape")
                }
                Button(role: .destructive) {
                    context.delete(podcast)
                    try? context.save()
                } label: { Label("Unsubscribe", systemImage: "trash") }
            } label: { Image(systemName: "ellipsis.circle") }
        }
    }
}

struct EpisodeRow: View {
    let episode: Episode
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context

    private var live: PipelineProgress? { pipeline.progress(for: episode.guid) }
    private var isQueued: Bool { episode.addedToQueueAt != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            NavigationLink(value: episode) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(episode.pubDate, format: .dateTime.month().day())
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(episode.title).font(.subheadline.weight(.medium)).lineLimit(2)
                    if !episode.subtitle.isEmpty {
                        Text(episode.subtitle).font(.caption)
                            .foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    if player.load(episode) { app.showingPlayer = true }
                } label: {
                    Label(formatDurationShort(episode.duration).isEmpty
                          ? "Play" : formatDurationShort(episode.duration),
                          systemImage: "play.circle.fill")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)

                // Queueing must not require the episode to be processed first:
                // adding to the queue is how you say "do this one next".
                Button {
                    toggleQueue()
                } label: {
                    Label(isQueued ? "Queued" : "Queue",
                          systemImage: isQueued ? "checkmark" : "text.append")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(isQueued ? .green : .secondary)

                adStatus
                Spacer(minLength: 0)
            }
            .padding(.leading, 2)

            statusArea
        }
        .padding(.vertical, 4)
        .swipeActions(edge: .leading) {
            Button { toggleQueue() } label: {
                Label(isQueued ? "Remove" : "Queue",
                      systemImage: isQueued ? "minus.circle" : "text.append")
            }
            .tint(isQueued ? .gray : .accentColor)
        }
        .navigationDestination(for: Episode.self) { EpisodeDetailView(episode: $0) }
    }

    @ViewBuilder private var statusArea: some View {
        if let live, !live.isComplete {
            PipelineInlineStatus(progress: live)
        } else if episode.processing != .ready {
            // Not started: show what it will cost before committing to it.
            let forecast = Pipeline.forecast(for: episode)
            HStack(spacing: 6) {
                Image(systemName: "clock").font(.caption2)
                if let total = Estimates.format(forecast.totalETA) {
                    Text("about \(total) to prepare")
                } else {
                    Text("Not prepared")
                }
                Button("Prepare") { pipeline.process(episode) }
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var adStatus: some View {
        let ads = episode.activeAdSegments
        if !ads.isEmpty {
            let total = ads.reduce(0) { $0 + $1.duration }
            Label("\(ads.count) ad\(ads.count == 1 ? "" : "s") · \(formatTime(total))",
                  systemImage: "scissors")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.green)
        } else if episode.processing == .ready {
            Label("No ads found", systemImage: "checkmark.circle")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func toggleQueue() {
        if isQueued {
            EpisodeAutomation.removeFromQueue(episode, context: context)
        } else {
            EpisodeAutomation.queue(episode, context: context, app: app, pipeline: pipeline)
        }
    }
}
