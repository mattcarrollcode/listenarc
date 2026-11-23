import SwiftData
import SwiftUI

/// A playlist in a sheet over Home. Playing from it continues through it.
struct PlaylistView: View {
    let playlistID: String

    @State private var editing = false
    @State private var openEpisode: Episode?

    private var store: PlaylistStore { PlaylistStore.shared }

    var body: some View {
        NavigationStack {
            Group {
                if let playlist = store.playlist(playlistID) {
                    PlaylistEpisodes(playlist: playlist, openEpisode: $openEpisode)
                } else {
                    ContentUnavailableView("Playlist deleted", systemImage: "trash")
                }
            }
            .background(Palette.ground)
            .navigationTitle(store.playlist(playlistID)?.name ?? "")
            .toolbar {
                if let playlist = store.playlist(playlistID) {
                    ToolbarItem(placement: .topBarTrailing) { menu(playlist) }
                }
            }
            .appSheet(item: $openEpisode) { EpisodeSheet(episode: $0) }
            .appSheet(isPresented: $editing) {
                if let playlist = store.playlist(playlistID) { PlaylistEditor(playlist: playlist) }
            }
        }
    }

    private func menu(_ playlist: Playlist) -> some View {
        Menu {
            PlaylistActions(playlist: playlist) { editing = true }
            // The Queue has no editor; its device choices live here.
            if playlist.kind == .queue {
                Toggle(isOn: Binding(get: { playlist.inCarPlay }, set: { value in
                    var changed = playlist
                    changed.inCarPlay = value
                    store.save(changed)
                })) {
                    Label("In CarPlay", systemImage: "car")
                }
                NavigationLink { WatchManagementView() } label: {
                    Label("Apple Watch", systemImage: "applewatch")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("Playlist actions")
    }
}

/// A playlist's episodes. The Queue and hand-built playlists reorder by
/// dragging and remove by swiping; a rules playlist groups newest-first lists
/// by day and offers Played and Add to Queue instead.
private struct PlaylistEpisodes: View {
    let playlist: Playlist
    @Binding var openEpisode: Episode?

    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(\.openNowPlaying) private var openNowPlaying
    @State private var episodes: [Episode] = []
    /// Day groups for newest-first rules playlists, built on reload rather
    /// than in `body`, which also runs on every skip and progress change.
    @State private var days: [Day] = []
    @State private var savedThisWeek: Double = 0

    private var byHand: Bool { playlist.kind != .rules }
    private var requested: Bool { playlist.kind == .queue && app.autoPrepareQueuedEpisodes }

    private struct Day: Identifiable {
        let id: Date
        let title: String
        let episodes: [Episode]
    }

    var body: some View {
        Group {
            if episodes.isEmpty {
                ScrollView {
                    EmptyState(title: emptyTitle, message: emptyMessage).padding(.top, 60)
                }
            } else {
                list
            }
        }
        .toolbar {
            if byHand, episodes.count > 1 { ToolbarItem(placement: .topBarLeading) { EditButton() } }
        }
        .task(id: playlist) { reload() }
        .onLibraryChange { reload() }
        .task { savedThisWeek = PlaybackStats.savedThisWeek() }
        .onChange(of: player.lastSkip) { _, _ in savedThisWeek = PlaybackStats.savedThisWeek() }
    }

    private var list: some View {
        List {
            Section { header }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))

            if groupsByDay {
                ForEach(days) { day in
                    Section {
                        ForEach(day.episodes) { row($0) }
                    } header: {
                        Text(day.title).eyebrow()
                    }
                }
            } else {
                Section {
                    ForEach(episodes) { row($0) }
                        .onMove(perform: byHand ? { move(from: $0, to: $1) } : nil)
                        .onDelete(perform: byHand ? { remove(at: $0) } : nil)
                }
            }

            if playlist.kind == .queue, savedThisWeek >= 60 {
                Text("Saved \(formatDurationShort(savedThisWeek)) of ads this week")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            if playlist.kind == .queue {
                QueueSummary(episodes: episodes, requested: requested) {
                    for episode in episodes
                    where Readiness.of(episode, progress: pipeline.rowProgress(for: episode)) == .needsRetry {
                        EpisodeAutomation.prepareOrRetry(episode, pipeline: pipeline)
                    }
                }
            } else {
                Text(playlist.kind == .rules
                     ? "\(episodes.count) · \(playlist.rules.summary)"
                     : "\(episodes.count) · \(formatDurationShort(episodes.remainingSeconds)) · by hand")
                    .font(.meta(.caption))
                    .foregroundStyle(Palette.secondary)
            }
            Button { play(episodes[0]) } label: {
                Label(playlist.kind == .queue ? "Play" : "Play from top", systemImage: "play.fill")
            }
            .buttonStyle(.pill)
        }
    }

    private func row(_ episode: Episode) -> some View {
        HStack(spacing: 10) {
            Button { openEpisode = episode } label: {
                EpisodeRow(episode: episode, requested: requested)
            }
            .buttonStyle(.plain)
            if playlist.kind == .rules { QueueToggleButton(episode: episode) }
        }
        .listRowBackground(Color.clear)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 64 }
        .swipeActions(edge: .leading) {
            Button { play(episode) } label: { Label("Play", systemImage: "play.fill") }
                .tint(Palette.fill)
        }
        .swipeActions(edge: .trailing) {
            if byHand {
                Button { remove(episode) } label: { Label("Remove", systemImage: "minus.circle") }
                    .tint(Palette.secondary)
            } else {
                MarkPlayedButton(episode: episode)
            }
        }
        .contextMenu { EpisodeContextMenu(episode: episode) }
    }

    private var emptyTitle: String {
        switch playlist.kind {
        case .queue: "The Queue is empty"
        case .manual, .rules: "Nothing here yet"
        }
    }

    private var emptyMessage: String {
        switch playlist.kind {
        case .queue: "Add episodes from a playlist or a show. ListenArc gets them ready, ads found, before you press play."
        case .manual: "Long-press any episode and choose Add to Playlist."
        case .rules: "Episodes that match this playlist's rules appear here."
        }
    }


    // MARK: Actions

    private func play(_ episode: Episode) {
        if player.load(episode, from: playlist.playbackSource, order: episodes) { openNowPlaying() }
    }

    private func remove(at offsets: IndexSet) {
        for episode in offsets.map({ episodes[$0] }) { remove(episode) }
    }

    private func remove(_ episode: Episode) {
        switch playlist.kind {
        case .queue: EpisodeAutomation.removeFromQueue(episode, context: context, pipeline: pipeline)
        case .manual: PlaylistStore.shared.remove(episode.episodeID, from: playlist.id)
        case .rules: return
        }
        reload()
    }

    private func move(from source: IndexSet, to destination: Int) {
        var reordered = episodes
        reordered.move(fromOffsets: source, toOffset: destination)
        switch playlist.kind {
        case .queue:
            // The Queue's order is each episode's `addedToQueueAt`.
            let base = Date.now
            do {
                try Persistence.transaction(context, operation: "Reorder queue", pipeline: pipeline) {
                    for (index, episode) in reordered.enumerated() {
                        episode.addedToQueueAt = base.addingTimeInterval(Double(index - reordered.count))
                    }
                }
            } catch { return }
            WatchSync.shared.sync()
        case .manual:
            PlaylistStore.shared.reorder(playlist.id, to: reordered.map(\.episodeID))
        case .rules:
            return
        }
        episodes = reordered
    }

    private var groupsByDay: Bool { playlist.kind == .rules && playlist.rules.order == .newestFirst }

    private func reload() {
        episodes = PlaylistContents.episodes(playlist, in: context)
        guard groupsByDay else { days = []; return }
        let calendar = Calendar.current
        let now = Date.now
        let grouped = Dictionary(grouping: episodes) { calendar.startOfDay(for: $0.pubDate) }
        days = grouped.keys.sorted(by: >).map { day in
            Day(id: day, title: DayTitle.text(for: day, now: now, calendar: calendar),
                episodes: grouped[day] ?? [])
        }
    }
}

/// "2 of 4 ready · 1 preparing · 1 needs a retry", then the time and ads ahead.
private struct QueueSummary: View {
    let episodes: [Episode]
    let requested: Bool
    let retry: () -> Void
    @Environment(Pipeline.self) private var pipeline

    var body: some View {
        let states = episodes.map {
            Readiness.of($0, progress: pipeline.rowProgress(for: $0), requested: requested)
        }
        let summary = ReadinessSummary(states)
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(summary.text)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Palette.text)
                if summary.needsRetry > 0 {
                    Button("Retry", action: retry)
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.borderless)
                }
            }
            Text(ahead(states))
                .font(.meta(.caption))
                .foregroundStyle(Palette.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// "3 h 12 min · 11 ads to skip", over what is still to play.
    private func ahead(_ states: [Readiness]) -> String {
        let ads = zip(episodes, states).reduce(0) { $0 + ($1.1 == .ready ? $1.0.activeAdCount : 0) }
        var parts: [String] = []
        if let time = Estimates.format(episodes.remainingSeconds) { parts.append(time) }
        if ads > 0 { parts.append("\(ads) ad\(ads == 1 ? "" : "s") to skip") }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }
}
