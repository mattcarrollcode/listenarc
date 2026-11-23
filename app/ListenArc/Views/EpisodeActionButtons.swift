import SwiftUI
import SwiftData

/// The single preparation affordance used across episode surfaces. Keeping
/// eligibility here prevents one screen from starting duplicate work while
/// another correctly hides its button.
struct PrepareEpisodeButton<Label: View>: View {
    let episode: Episode
    private let label: () -> Label

    @Environment(Pipeline.self) private var pipeline

    init(episode: Episode, @ViewBuilder label: @escaping () -> Label) {
        self.episode = episode
        self.label = label
    }

    var body: some View {
        let live = pipeline.progress(for: episode.episodeID)
        // An episode waiting its turn can still be moved ahead of the queue;
        // one already moved, or working, cannot.
        let movable = episode.processing != .queued || episode.explicitPreparationAt == nil
        if movable && !(live?.value.isWorking ?? false) {
            Button {
                EpisodeAutomation.prepareOrRetry(episode, pipeline: pipeline)
            } label: {
                label()
            }
        }
    }
}

/// A queue button with caller-owned presentation and shared mutation logic.
struct EpisodeQueueButton<Label: View>: View {
    let episode: Episode
    private let label: (_ isQueued: Bool) -> Label

    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline

    private var isQueued: Bool { episode.addedToQueueAt != nil }

    init(episode: Episode,
         @ViewBuilder label: @escaping (_ isQueued: Bool) -> Label) {
        self.episode = episode
        self.label = label
    }

    var body: some View {
        Button {
            EpisodeAutomation.toggleQueue(
                episode, context: context, app: app, pipeline: pipeline)
        } label: {
            label(isQueued)
        }
    }
}

/// Adds or removes an episode from the Queue in one tap, on a row.
struct QueueToggleButton: View {
    let episode: Episode

    var body: some View {
        EpisodeQueueButton(episode: episode) { queued in
            Image(systemName: queued ? "checkmark" : "text.append")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(queued ? Palette.tint : Palette.text)
                .frame(width: 34, height: 34)
                .background(Palette.field, in: Circle())
                .contentShape(Circle())
                .accessibilityLabel(queued ? "Remove from Queue" : "Add to Queue")
        }
        .buttonStyle(.plain)
    }
}

/// A swipe action that marks an episode played, or unplayed again.
struct MarkPlayedButton: View {
    let episode: Episode

    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline

    var body: some View {
        let played = episode.isCompleted
        Button {
            EpisodeAutomation.setPlayed(episode, played: !played, context: context, pipeline: pipeline)
        } label: {
            Label(played ? "Unplayed" : "Played", systemImage: played ? "circle" : "checkmark.circle")
        }
        .tint(Palette.secondary)
    }
}

/// Adds an episode to one of the hand-built playlists.
struct AddToPlaylistMenu<Label: View>: View {
    let episode: Episode
    @ViewBuilder let label: Label

    private var store: PlaylistStore { PlaylistStore.shared }

    var body: some View {
        if !store.manualPlaylists.isEmpty {
            Menu {
                ForEach(store.manualPlaylists) { playlist in
                    Button(playlist.name) { store.add(episode, to: playlist.id) }
                        .disabled(playlist.episodeIDs.contains(episode.episodeID))
                }
            } label: {
                label
            }
        }
    }
}

/// The long-press menu every episode row shares.
struct EpisodeContextMenu: View {
    let episode: Episode

    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(\.openNowPlaying) private var openNowPlaying

    var body: some View {
        Button {
            if player.load(episode) { openNowPlaying() }
        } label: {
            Label("Play", systemImage: "play.fill")
        }
        EpisodeQueueButton(episode: episode) { queued in
            if queued {
                Label("Remove from Queue", systemImage: "minus.circle")
            } else {
                Label("Add to Queue", systemImage: "text.append")
            }
        }
        AddToPlaylistMenu(episode: episode) {
            Label("Add to Playlist", systemImage: "music.note.list")
        }
        Button {
            EpisodeAutomation.setPlayed(episode, played: !episode.isCompleted, context: context, pipeline: pipeline)
        } label: {
            Label(episode.isCompleted ? "Mark Unplayed" : "Mark Played",
                  systemImage: episode.isCompleted ? "circle" : "checkmark.circle")
        }
        if episode.addedToQueueAt != nil, WatchSync.shared.state(for: episode) == .notSent {
            Button {
                WatchSync.shared.request(episode)
            } label: {
                Label("Send to Apple Watch", systemImage: "applewatch")
            }
        }
        if episode.processing != .ready {
            PrepareEpisodeButton(episode: episode) {
                Label("Prepare now", systemImage: "arrow.down.circle")
            }
        }
    }
}
