import SwiftUI
import SwiftData

private struct EpisodeAdSummary {
    let count: Int
    let duration: Double
}

struct ShowDetailView: View {
    let podcast: Podcast
    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @State private var sortedEpisodes: [Episode] = []
    @State private var adSummaries: [String: EpisodeAdSummary] = [:]

    var body: some View {
        List {
            Section {
                HStack(alignment: .top, spacing: 14) {
                    Artwork(url: podcast.artworkURL, size: 96, corner: 12)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(podcast.title).font(.headline).lineLimit(3)
                        Text(podcast.author).font(.subheadline).foregroundStyle(.secondary)
                        Text("\(sortedEpisodes.count) episodes")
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
                ForEach(sortedEpisodes) { episode in
                    EpisodeRow(episode: episode, adSummary: adSummaries[episode.episodeID])
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(podcast.title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: Episode.self) { EpisodeDetailView(episode: $0) }
        .task { refreshEpisodes() }
        .onChange(of: podcast.episodes.count) { _, _ in refreshEpisodes() }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeSegmentsDidChange)) { note in
                guard let guid = note.object as? String else { return }
                refreshAdSummary(for: guid)
            }
        .toolbar {
            Menu {
                Button(role: .destructive) {
                    for episode in podcast.episodes {
                        DiagnosticRecorder.shared.eraseTraining(episode: episode.episodeID)
                    }
                    Diagnostics.emit("library.delete_show", fields: ["episodes": "\(podcast.episodes.count)"])
                    context.delete(podcast)
                    Persistence.save(context, operation: "Unsubscribe podcast", pipeline: pipeline)
                } label: { Label("Unsubscribe", systemImage: "trash") }
            } label: { Image(systemName: "ellipsis.circle") }
            .accessibilityLabel("Podcast actions")
        }
    }

    private func refreshEpisodes() {
        sortedEpisodes = podcast.episodes.sorted { $0.pubDate > $1.pubDate }
        adSummaries = Dictionary(uniqueKeysWithValues: sortedEpisodes.map { episode in
            let ads = episode.activeAdSegments
            return (episode.episodeID, EpisodeAdSummary(
                count: ads.count, duration: ads.reduce(0) { $0 + $1.duration }))
        })
    }

    private func refreshAdSummary(for episodeID: String) {
        guard let episode = sortedEpisodes.first(
            where: { $0.episodeID == episodeID }) else {
            return
        }
        let ads = episode.activeAdSegments
        adSummaries[episodeID] = EpisodeAdSummary(
            count: ads.count, duration: ads.reduce(0) { $0 + $1.duration })
    }
}

private struct EpisodeRow: View {
    let episode: Episode
    let adSummary: EpisodeAdSummary?
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context

    private var live: EpisodeProgress? { pipeline.progress(for: episode.episodeID) }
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
    }

    @ViewBuilder private var statusArea: some View {
        if let live, !live.value.isComplete {
            PipelineInlineStatus(progress: live.value)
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
                PrepareEpisodeButton(episode: episode) {
                    Text("Prepare")
                }
                        .font(.caption2.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var adStatus: some View {
        if let adSummary, adSummary.count > 0 {
            Label("\(adSummary.count) ad\(adSummary.count == 1 ? "" : "s") · \(formatTime(adSummary.duration))",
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
        EpisodeAutomation.toggleQueue(
            episode, context: context, app: app, pipeline: pipeline)
    }
}
