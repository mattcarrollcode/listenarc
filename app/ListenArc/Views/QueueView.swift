import SwiftData
import SwiftUI

struct QueueView: View {
    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Query(filter: #Predicate<Episode> { $0.addedToQueueAt != nil },
           sort: \Episode.addedToQueueAt) private var queued: [Episode]

    var body: some View {
        NavigationStack {
            Group {
                if queued.isEmpty {
                    ContentUnavailableView {
                        Label("Queue is empty", systemImage: "list.bullet")
                    } description: {
                        Text("Add episodes from a show to build a playlist.")
                    }
                } else {
                    List {
                        ForEach(queued) { episode in
                            QueueRow(episode: episode)
                        }
                        .onDelete { indexes in
                            for index in indexes {
                                queued[index].addedToQueueAt = nil
                                queued[index].preparationRequestedAt = nil
                            }
                            Persistence.save(
                                context,
                                operation: "Remove queued episodes",
                                pipeline: pipeline)
                        }
                        .onMove { fromOffsets, toOffset in
                            var reordered = queued
                            reordered.move(fromOffsets: fromOffsets, toOffset: toOffset)
                            let base = Date.now
                            for (index, episode) in reordered.enumerated() {
                                episode.addedToQueueAt = base.addingTimeInterval(
                                    Double(index - reordered.count))
                            }
                            Persistence.save(
                                context,
                                operation: "Reorder queue",
                                pipeline: pipeline)
                        }
                    }
                    .listStyle(.plain)
                    .navigationDestination(for: Episode.self) {
                        EpisodeDetailView(episode: $0)
                    }
                }
            }
            .navigationTitle("Queue")
            .toolbar { EditButton() }
        }
    }
}

private struct QueueRow: View {
    let episode: Episode
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app

    private var live: EpisodeProgress? { pipeline.progress(for: episode.episodeID) }

    /// Ad count rather than a bare "Ready": the queue is where someone decides
    /// what to play next, and "3 ads will be skipped" is the fact that makes
    /// the preparation worth having.
    private var readyLabel: String {
        let count = episode.activeAdSegments.count
        guard count > 0 else { return "Ready · no ads found" }
        return "Ready · \(count) ad\(count == 1 ? "" : "s")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                NavigationLink(value: episode) {
                    HStack(spacing: 12) {
                        Artwork(url: episode.podcast?.artworkURL, size: 44, corner: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(episode.title).font(.subheadline).lineLimit(2)
                            Text(episode.podcast?.title ?? "")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
                Button {
                    if player.load(episode) { app.showingPlayer = true }
                } label: {
                    Image(systemName: "play.circle")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play \(episode.title)")
            }
            if episode.processing == .ready {
                // A prepared episode otherwise showed nothing at all here, so
                // "ready to play, ads already found" and "not started yet"
                // were indistinguishable at a glance. Same green check the
                // feed uses, so the two screens agree on what it means.
                Label(readyLabel, systemImage: "checkmark.circle.fill")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.green)
                    .labelStyle(.titleAndIcon)
            } else {
                PipelineStepsView(
                    progress: live?.value ?? Pipeline.forecast(for: episode),
                    compact: true)
                PrepareEpisodeButton(episode: episode) {
                    Text("Prepare now")
                }
                .font(.caption2.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
            }
        }
        .padding(.vertical, 2)
    }
}
