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

    private var progress: Pipeline.Progress? { pipeline.progress(for: episode.guid) }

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

            HStack(spacing: 12) {
                Button {
                    player.load(episode)
                    app.showingPlayer = true
                } label: {
                    Label(formatDurationShort(episode.duration).isEmpty
                          ? "Play" : formatDurationShort(episode.duration),
                          systemImage: "play.circle.fill")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)

                adStatus

                Spacer()

                if let progress, progress.state.isWorking {
                    ProgressView(value: progress.fraction)
                        .progressViewStyle(.circular)
                        .controlSize(.mini)
                } else if !episode.isDownloaded {
                    Button {
                        pipeline.process(episode)
                    } label: {
                        Image(systemName: "arrow.down.circle")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
            }
            .padding(.leading, 2)

            if let progress, progress.state.isWorking {
                Text(progress.note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .navigationDestination(for: Episode.self) { EpisodeDetailView(episode: $0) }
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
}
