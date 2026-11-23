import SwiftData
import SwiftUI

struct ShowDetailView: View {
    let podcast: Podcast
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(\.openNowPlaying) private var openNowPlaying
    /// Fetched by hand: a @Query here refetched a show's whole back catalog
    /// on every playback and transcription checkpoint.
    @State private var sortedEpisodes: [Episode] = []
    @State private var confirmingUnsubscribe = false
    @State private var showingSettings = false
    @State private var openEpisode: Episode?

    var body: some View {
        // The view can render once more between deletion and dismissal. A
        // deleted model's attributes must not be read.
        if podcast.isDeleted || podcast.modelContext == nil {
            Color.clear
        } else {
            content
                .task(id: podcast.persistentModelID) { reload() }
                .onLibraryChange { reload() }
        }
    }

    private func reload() {
        guard !podcast.isDeleted, podcast.modelContext != nil else { return }
        let podcastID = podcast.persistentModelID
        sortedEpisodes = (try? context.fetch(FetchDescriptor<Episode>(
            predicate: #Predicate { $0.podcast?.persistentModelID == podcastID },
            sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)]))) ?? []
    }

    private var content: some View {
        List {
            Section {
                ShowHeader(podcast: podcast, episodeCount: sortedEpisodes.count) {
                    if podcast.isFollowed { showingSettings = true }
                    else { follow() }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 16, trailing: 20))
            }

            Section {
                ForEach(sortedEpisodes) { episode in
                    HStack(spacing: 10) {
                        Button { openEpisode = episode } label: {
                            EpisodeRow(episode: episode, showsShow: false, artworkSize: 44)
                        }
                        .buttonStyle(.plain)
                        QueueToggleButton(episode: episode)
                    }
                    .listRowBackground(Color.clear)
                    // The same swipes as a playlist; the row's button queues.
                    .swipeActions(edge: .leading) {
                        Button {
                            if player.load(episode) { openNowPlaying() }
                        } label: {
                            Label("Play", systemImage: "play.fill")
                        }
                        .tint(Palette.fill)
                    }
                    .swipeActions(edge: .trailing) { MarkPlayedButton(episode: episode) }
                    .contextMenu { EpisodeContextMenu(episode: episode) }
                }
            } header: {
                Text("Episodes").eyebrow().textCase(nil)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .navigationTitle(podcast.title)
        .navigationBarTitleDisplayMode(.inline)
        .appSheet(item: $openEpisode) { EpisodeSheet(episode: $0) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if podcast.isFollowed {
                    Menu {
                        Button { showingSettings = true } label: {
                            Label("Show settings", systemImage: "slider.horizontal.3")
                        }
                        Button(role: .destructive) {
                            confirmingUnsubscribe = true
                        } label: {
                            Label("Unfollow", systemImage: "minus.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("Show actions")
                } else {
                    Button("Follow", action: follow)
                }
            }
        }
        .appSheet(isPresented: $showingSettings) {
            NavigationStack {
                PodcastSettingsView(podcast: podcast)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showingSettings = false }
                        }
                    }
            }
        }
        .confirmationDialog(
            "Unfollow \(podcast.title)?",
            isPresented: $confirmingUnsubscribe,
            titleVisibility: .visible
        ) {
            Button("Unfollow", role: .destructive) { unsubscribe() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its downloaded audio, transcripts, and your ad corrections for its episodes are deleted.")
        }
    }

    private func follow() {
        podcast.isFollowed = true
        if !Persistence.save(context, operation: "Follow podcast", pipeline: pipeline) {
            podcast.isFollowed = false
        }
    }

    private func unsubscribe() {
        let target = podcast
        dismiss()
        // Failures are reported through the pipeline's notice by the required
        // save.
        try? EpisodeRepository(context: context, pipeline: pipeline)
            .unsubscribe(target, player: player)
    }

}

private struct ShowHeader: View {
    let podcast: Podcast
    let episodeCount: Int
    let openSettings: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
            layout {
                Artwork(url: podcast.artworkURL, size: 120, corner: 18)
                VStack(alignment: .leading, spacing: 6) {
                    Text(podcast.title)
                        .font(.brandTitle(24))
                        .foregroundStyle(Palette.text)
                        .fixedSize(horizontal: false, vertical: true)
                    if !podcast.author.isEmpty {
                        Text(podcast.author)
                            .font(.subheadline)
                            .foregroundStyle(Palette.secondary)
                    }
                    Text(settingsSummary)
                        .font(.meta(.caption))
                        .foregroundStyle(Palette.secondary)
                }
            }
            if !podcast.summary.isEmpty {
                Text(podcast.summary)
                    .font(.reading(15))
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(4)
            }
            Button(action: openSettings) {
                Label(podcast.isFollowed ? "Show settings" : "Follow",
                      systemImage: podcast.isFollowed ? "slider.horizontal.3" : "plus")
            }
            .buttonStyle(podcast.isFollowed ? PillButtonStyle(filled: false) : PillButtonStyle(filled: true))
        }
    }

    /// "240 episodes · new ones join the Queue · latest 3 prepared".
    private var settingsSummary: String {
        var parts = ["\(episodeCount) episode\(episodeCount == 1 ? "" : "s")"]
        if podcast.queuesNewEpisodes { parts.append("new ones join the Queue") }
        if podcast.preparesLatestCount > 0 {
            parts.append("latest \(podcast.preparesLatestCount) prepared")
        }
        return parts.joined(separator: " · ")
    }
}
