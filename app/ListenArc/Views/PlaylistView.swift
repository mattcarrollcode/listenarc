import SwiftData
import SwiftUI

/// A playlist in a sheet over Home: the Queue (built by hand) or a rules
/// playlist. Playing from it continues through it.
struct PlaylistView: View {
    let playlistID: String

    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @State private var editing = false
    @State private var openEpisode: Episode?

    private var store: PlaylistStore { PlaylistStore.shared }

    var body: some View {
        NavigationStack {
            Group {
                if let playlist = store.playlist(playlistID) {
                    switch playlist.kind {
                    case .queue: QueueList(openEpisode: $openEpisode)
                    case .rules: RulesList(playlist: playlist, openEpisode: $openEpisode)
                    case .manual: ManualList(playlist: playlist, openEpisode: $openEpisode)
                    }
                } else {
                    ContentUnavailableView("Playlist deleted", systemImage: "trash")
                }
            }
            .background(Palette.ground)
            .navigationTitle(store.playlist(playlistID)?.name ?? "")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { menu }
            }
            .appSheet(item: $openEpisode) { EpisodeSheet(episode: $0) }
            .appSheet(isPresented: $editing) {
                if let playlist = store.playlist(playlistID) { PlaylistEditor(playlist: playlist) }
            }
        }
    }

    private var menu: some View {
        Menu {
            if let playlist = store.playlist(playlistID) {
                if store.pinnedID == playlist.id {
                    Button { store.setPinned(nil) } label: { Label("Unpin from Home", systemImage: "pin.slash") }
                } else {
                    Button { store.setPinned(playlist.id) } label: {
                        Label(store.pinned.map { "Pin to Home — replaces \($0.name)" } ?? "Pin to Home",
                              systemImage: "pin")
                    }
                }
                if playlist.kind != .queue {
                    Button { editing = true } label: { Label("Edit playlist", systemImage: "slider.horizontal.3") }
                } else {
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
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("Playlist actions")
    }
}

/// The Queue: drag to reorder, swipe to remove or play.
struct QueueList: View {
    @Binding var openEpisode: Episode?

    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Query(filter: #Predicate<Episode> { $0.addedToQueueAt != nil },
           sort: \Episode.addedToQueueAt) private var queuedRows: [Episode]
    private var queued: [Episode] { queuedRows.sorted(by: Episode.queuePrecedes) }
    @State private var savedThisWeek: Double = 0

    var body: some View {
        let episodes = queued
        Group {
            if episodes.isEmpty {
                ScrollView {
                    EmptyState(title: "The Queue is empty",
                               message: "Add episodes from a playlist or a show. ListenArc gets them ready, ads found, before you press play.")
                        .padding(.top, 60)
                }
            } else {
                list(episodes)
            }
        }
        .toolbar {
            if episodes.count > 1 { ToolbarItem(placement: .topBarLeading) { EditButton() } }
        }
        .task { savedThisWeek = PlaybackStats.savedThisWeek() }
        .onChange(of: player.lastSkip) { _, _ in savedThisWeek = PlaybackStats.savedThisWeek() }
    }

    private func list(_ episodes: [Episode]) -> some View {
        let requested = app.autoPrepareQueuedEpisodes
        return List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    QueueSummary(episodes: episodes, requested: requested, retry: { retryFailed(episodes) })
                    Button {
                        if let first = episodes.first, player.load(first, from: .queue) { app.showingPlayer = true }
                    } label: {
                        Label("Play", systemImage: "play.fill")
                    }
                    .buttonStyle(.pill)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))

                ForEach(episodes) { episode in
                    Button { openEpisode = episode } label: {
                        EpisodeRow(episode: episode, requested: requested)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .alignmentGuide(.listRowSeparatorLeading) { _ in 64 }
                    .swipeActions(edge: .trailing) {
                        Button {
                            EpisodeAutomation.removeFromQueue(episode, context: context, pipeline: pipeline)
                        } label: {
                            Label("Remove", systemImage: "minus.circle")
                        }
                        .tint(Palette.secondary)
                    }
                    .swipeActions(edge: .leading) {
                        Button {
                            if player.load(episode, from: .queue) { app.showingPlayer = true }
                        } label: {
                            Label("Play", systemImage: "play.fill")
                        }
                        .tint(Palette.fill)
                    }
                    .contextMenu { EpisodeContextMenu(episode: episode) }
                }
                .onMove { move(episodes, from: $0, to: $1) }
                .onDelete { offsets in
                    for episode in offsets.map({ episodes[$0] }) {
                        EpisodeAutomation.removeFromQueue(episode, context: context, pipeline: pipeline)
                    }
                }
            }

            if savedThisWeek >= 60 {
                Section {
                    Text("Saved \(formatDurationShort(savedThisWeek)) of ads this week")
                        .font(.footnote)
                        .foregroundStyle(Palette.secondary)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func move(_ episodes: [Episode], from source: IndexSet, to destination: Int) {
        var reordered = episodes
        reordered.move(fromOffsets: source, toOffset: destination)
        let base = Date.now
        do {
            try Persistence.transaction(context, operation: "Reorder queue", pipeline: pipeline) {
                for (index, episode) in reordered.enumerated() {
                    episode.addedToQueueAt = base.addingTimeInterval(Double(index - reordered.count))
                }
            }
        } catch { return }
        WatchSync.shared.sync()
    }

    private func retryFailed(_ episodes: [Episode]) {
        for episode in episodes where Readiness.of(episode, progress: pipeline.rowProgress(for: episode)) == .needsRetry {
            if episode.processing == .ready { pipeline.requestChapters(episode, retry: true) }
            else { BackgroundWork.prepareNow(episode, pipeline: pipeline) }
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
        let seconds = episodes.reduce(0.0) {
            $0 + max(0, $1.duration - ($1.isCompleted ? $1.duration : $1.playPosition))
        }
        let ads = zip(episodes, states).reduce(0) { $0 + ($1.1 == .ready ? $1.0.activeAdCount : 0) }
        var parts: [String] = []
        if let time = Estimates.format(seconds) { parts.append(time) }
        if ads > 0 { parts.append("\(ads) ad\(ads == 1 ? "" : "s") to skip") }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }
}

/// A rules playlist: evaluated now, refreshed as episodes change.
private struct RulesList: View {
    let playlist: Playlist
    @Binding var openEpisode: Episode?

    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @State private var episodes: [Episode] = []
    @State private var reloadTask: Task<Void, Never>?

    private struct Day: Identifiable {
        let id: Date
        let title: String
        let episodes: [Episode]
    }

    var body: some View {
        Group {
            if episodes.isEmpty {
                ScrollView {
                    EmptyState(title: "Nothing here yet",
                               message: "Episodes that match this playlist's rules appear here.")
                        .padding(.top, 60)
                }
            } else {
                list
            }
        }
        .task(id: playlist) { reload() }
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)) { note in
            // Only membership changes; the rows observe their own episodes.
            let keys: [ModelContext.NotificationKey] = [.insertedIdentifiers, .deletedIdentifiers, .updatedIdentifiers]
            let touched = keys.flatMap { note.userInfo?[$0.rawValue] as? [PersistentIdentifier] ?? [] }
            guard touched.contains(where: { $0 != player.current?.persistentModelID }) else { return }
            reloadTask?.cancel()
            reloadTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { reload() }
            }
        }
    }

    private var list: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text("\(episodes.count) · \(PlaylistSummary.text(playlist.rules))")
                        .font(.meta(.caption))
                        .foregroundStyle(Palette.secondary)
                    Button { play(episodes[0]) } label: {
                        Label("Play from top", systemImage: "play.fill")
                    }
                    .buttonStyle(.pill)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))
            }
            if playlist.rules.order == .newestFirst {
                ForEach(days) { day in
                    Section {
                        ForEach(day.episodes) { row($0) }
                    } header: {
                        Text(day.title).eyebrow()
                    }
                }
            } else {
                Section { ForEach(episodes) { row($0) } }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func row(_ episode: Episode) -> some View {
        HStack(spacing: 10) {
            Button { openEpisode = episode } label: { EpisodeRow(episode: episode) }
                .buttonStyle(.plain)
            QueueToggleButton(episode: episode)
        }
        .listRowBackground(Color.clear)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 64 }
        .swipeActions(edge: .leading) {
            Button { play(episode) } label: { Label("Play", systemImage: "play.fill") }
                .tint(Palette.fill)
        }
        .swipeActions(edge: .trailing) {
            MarkPlayedButton(episode: episode)
        }
        .contextMenu { EpisodeContextMenu(episode: episode) }
    }

    private var days: [Day] {
        let calendar = Calendar.current
        let now = Date.now
        let grouped = Dictionary(grouping: episodes) { calendar.startOfDay(for: $0.pubDate) }
        return grouped.keys.sorted(by: >).map { day in
            Day(id: day, title: DayTitle.text(for: day, now: now, calendar: calendar),
                episodes: grouped[day] ?? [])
        }
    }

    private func play(_ episode: Episode) {
        if player.load(episode, from: .playlist(id: playlist.id, name: playlist.name), order: episodes) {
            app.showingPlayer = true
        }
    }

    private func reload() {
        episodes = PlaylistContents.episodes(playlist, in: context)
    }
}

/// A hand-built playlist: drag to reorder, swipe to remove or play.
private struct ManualList: View {
    let playlist: Playlist
    @Binding var openEpisode: Episode?

    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @State private var episodes: [Episode] = []

    private var store: PlaylistStore { PlaylistStore.shared }

    var body: some View {
        Group {
            if episodes.isEmpty {
                ScrollView {
                    EmptyState(title: "Nothing here yet",
                               message: "Long-press any episode and choose Add to Playlist.")
                        .padding(.top, 60)
                }
            } else {
                List {
                    Section {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("\(episodes.count) · by hand")
                                .font(.meta(.caption))
                                .foregroundStyle(Palette.secondary)
                            Button { play(episodes[0]) } label: {
                                Label("Play from top", systemImage: "play.fill")
                            }
                            .buttonStyle(.pill)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))
                    }
                    Section {
                        ForEach(episodes) { episode in
                            Button { openEpisode = episode } label: { EpisodeRow(episode: episode) }
                                .buttonStyle(.plain)
                                .listRowBackground(Color.clear)
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 64 }
                                .swipeActions(edge: .leading) {
                                    Button { play(episode) } label: { Label("Play", systemImage: "play.fill") }
                                        .tint(Palette.fill)
                                }
                                .contextMenu { EpisodeContextMenu(episode: episode) }
                        }
                        .onMove { source, destination in
                            var ids = episodes.map(\.episodeID)
                            ids.move(fromOffsets: source, toOffset: destination)
                            store.reorder(playlist.id, to: ids)
                        }
                        .onDelete { offsets in
                            for episode in offsets.map({ episodes[$0] }) {
                                store.remove(episode.episodeID, from: playlist.id)
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            }
        }
        .toolbar {
            if episodes.count > 1 { ToolbarItem(placement: .topBarLeading) { EditButton() } }
        }
        .task(id: playlist) { episodes = PlaylistContents.episodes(playlist, in: context) }
    }

    private func play(_ episode: Episode) {
        if player.load(episode, from: .playlist(id: playlist.id, name: playlist.name), order: episodes) {
            app.showingPlayer = true
        }
    }
}

/// Marks an episode played, or unplayed again.
struct MarkPlayedButton: View {
    let episode: Episode

    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline

    var body: some View {
        let played = episode.isCompleted
        Button {
            EpisodePlayedState.set(episode, played: !played, context: context, pipeline: pipeline)
        } label: {
            Label(played ? "Unplayed" : "Played", systemImage: played ? "circle" : "checkmark.circle")
        }
        .tint(Palette.secondary)
    }
}

enum EpisodePlayedState {
    /// Played leaves the Queue and every rules playlist that hides played
    /// episodes; unplayed starts from the beginning.
    @MainActor
    static func set(_ episode: Episode, played: Bool, context: ModelContext, pipeline: Pipeline) {
        let previous = (episode.isPlayed, episode.playedAt, episode.playPosition, episode.addedToQueueAt)
        do {
            try Persistence.transaction(context, operation: played ? "Mark played" : "Mark unplayed", pipeline: pipeline) {
                episode.isPlayed = played
                episode.playedAt = played ? .now : nil
                episode.playPosition = played ? max(episode.playPosition, episode.duration) : 0
                if played { episode.addedToQueueAt = nil }
            }
        } catch {
            (episode.isPlayed, episode.playedAt, episode.playPosition, episode.addedToQueueAt) = previous
            return
        }
        WatchSync.shared.sync()
    }
}

/// "Today", "Yesterday", a weekday this week, then a date.
enum DayTitle {
    static func text(for day: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: day, to: calendar.startOfDay(for: now)).day,
           days < 7 {
            return day.formatted(.dateTime.weekday(.wide))
        }
        return day.formatted(.dateTime.month(.wide).day())
    }
}

/// The long-press menu every episode row shares.
struct EpisodeContextMenu: View {
    let episode: Episode

    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app

    var body: some View {
        Button {
            if player.load(episode) { app.showingPlayer = true }
        } label: {
            Label("Play", systemImage: "play.fill")
        }
        Button {
            EpisodeAutomation.toggleQueue(episode, context: context, app: app, pipeline: pipeline)
        } label: {
            if episode.addedToQueueAt == nil {
                Label("Add to Queue", systemImage: "text.append")
            } else {
                Label("Remove from Queue", systemImage: "minus.circle")
            }
        }
        let manual = PlaylistStore.shared.manualPlaylists
        if !manual.isEmpty {
            Menu {
                ForEach(manual) { playlist in
                    Button(playlist.name) { PlaylistStore.shared.add(episode, to: playlist.id) }
                        .disabled(playlist.episodeIDs.contains(episode.episodeID))
                }
            } label: {
                Label("Add to Playlist", systemImage: "music.note.list")
            }
        }
        Button {
            EpisodePlayedState.set(episode, played: !episode.isCompleted, context: context, pipeline: pipeline)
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
