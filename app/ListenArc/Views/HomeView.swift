import SwiftData
import SwiftUI

/// What Home presents over itself.
enum HomeSheet: Identifiable {
    case playlist(String)
    case editPlaylist(String)
    case newPlaylist
    case show(Podcast)
    case search(SearchScope)
    case settings

    var id: String {
        switch self {
        case .playlist(let id): "playlist:\(id)"
        case .editPlaylist(let id): "edit:\(id)"
        case .newPlaylist: "new-playlist"
        case .show(let podcast): "show:\(podcast.feedURL)"
        case .search(let scope): "search:\(scope)"
        case .settings: "settings"
        }
    }
}

/// The one screen: the pinned playlist's first episodes, the playlists, and
/// the shows. Everything else opens as a sheet over it.
struct HomeView: View {
    @Binding var sheet: HomeSheet?

    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query(filter: #Predicate<Podcast> { $0.isFollowed }) private var podcasts: [Podcast]
    @AppStorage("homeShowsSort") private var showsSort = ShowsSort.name

    private var store: PlaylistStore { PlaylistStore.shared }
    /// Each playlist's episodes, in order. Fetched by hand and refreshed from
    /// saves (debounced), not with @Query: playback checkpoints save every few
    /// seconds and must not refetch the library.
    @State private var lists: [String: [Episode]] = [:]
    @State private var newCounts: [String: Int] = [:]
    @State private var reloadTask: Task<Void, Never>?
    @State private var seenCurrent: (id: PersistentIdentifier, completed: Bool, queued: Bool)?
    @State private var height: CGFloat = 844
    @State private var openEpisode: Episode?

    enum ShowsSort: String { case name, recent }

    /// Three episodes on a typical phone, two on a small one, four on a large one.
    private var pinnedCount: Int { height < 700 ? 2 : height > 900 ? 4 : 3 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                header
                searchField
                if podcasts.isEmpty { followPrompt }
                if let pinned = store.pinned { pinnedSection(pinned) }
                playlistsSection
                if !podcasts.isEmpty { showsSection }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .background(Palette.ground)
        .refreshable {
            await FeedRefresh.refreshAll(podcasts, context: context, app: app, pipeline: pipeline)
            reload()
        }
        .safeAreaInset(edge: .bottom) {
            if player.current != nil {
                HomeMiniPlayer()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .task { reload() }
        .onChange(of: store.playlists) { _, _ in reload() }
        .onChange(of: podcasts.count) { _, _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)) { note in
            if needsReload(note) { scheduleReload() }
        }
        .appSheet(item: $openEpisode) { EpisodeSheet(episode: $0) }
    }

    // MARK: Sections

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Text("ListenArc")
                .font(.brandTitle(31))
                .foregroundStyle(Palette.text)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            CircleIconButton(systemImage: "plus", label: "Follow a show") {
                sheet = .search(.directory)
            }
            CircleIconButton(systemImage: "gearshape", label: "Settings") { sheet = .settings }
        }
    }

    private var searchField: some View {
        Button { sheet = .search(.library) } label: {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Palette.secondary)
                Text("Search shows and episodes")
                    .foregroundStyle(Palette.secondary)
                Spacer()
            }
            .font(.body)
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Palette.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Search")
    }

    private var followPrompt: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Follow a show to start")
                .font(.headline)
                .foregroundStyle(Palette.text)
            Text("Search for one, or bring your subscriptions from another app.")
                .font(.subheadline)
                .foregroundStyle(Palette.secondary)
            HStack(spacing: 8) {
                Button("Find shows") { sheet = .search(.directory) }
                    .buttonStyle(.pill)
                OPMLImportButton(title: "Import")
                    .buttonStyle(.pillSecondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func pinnedSection(_ playlist: Playlist) -> some View {
        let episodes = lists[playlist.id] ?? []
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "pin.fill")
                    .font(.caption)
                    .foregroundStyle(Palette.secondary)
                    .accessibilityHidden(true)
                Button { sheet = .playlist(playlist.id) } label: {
                    Text(playlist.name)
                        .font(.brandTitle(21))
                        .foregroundStyle(Palette.text)
                }
                .buttonStyle(.plain)
                Text(summary(of: episodes))
                    .font(.meta(.caption))
                    .foregroundStyle(Palette.secondary)
                Spacer()
                if !episodes.isEmpty {
                    Button { play(playlist) } label: {
                        Label("Play", systemImage: "play.fill")
                    }
                    .buttonStyle(.pill)
                }
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                if episodes.isEmpty {
                    Text(playlist.kind == .queue
                         ? "Add episodes from a playlist or a show."
                         : "Nothing matches this playlist right now.")
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 14)
                } else {
                    let shown = Array(episodes.prefix(pinnedCount))
                    ForEach(Array(shown.enumerated()), id: \.element.persistentModelID) { index, episode in
                        Button { openEpisode = episode } label: {
                            EpisodeRow(episode: episode, artworkSize: 40,
                                       requested: playlist.kind == .queue && app.autoPrepareQueuedEpisodes)
                                .padding(.vertical, 11)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { EpisodeContextMenu(episode: episode) }
                        if index < shown.count - 1 { Divider().overlay(Palette.rule) }
                    }
                    if episodes.count > shown.count {
                        Divider().overlay(Palette.rule)
                        Button { sheet = .playlist(playlist.id) } label: {
                            Text("See all \(episodes.count)")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Palette.tint)
                    }
                }
            }
            .padding(.horizontal, 14)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var playlistsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel(title: "Playlists") {
                Button { sheet = .newPlaylist } label: {
                    Image(systemName: "plus")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(Palette.text)
                        .frame(width: 28, height: 28)
                        .background(Palette.field, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New playlist")
            }
            VStack(spacing: 0) {
                ForEach(Array(store.playlists.enumerated()), id: \.element.id) { index, playlist in
                    Button { sheet = .playlist(playlist.id) } label: {
                        PlaylistRow(playlist: playlist, episodes: lists[playlist.id] ?? [],
                                    pinned: store.pinnedID == playlist.id)
                    }
                    .buttonStyle(.plain)
                    .contextMenu { playlistMenu(playlist) }
                    if index < store.playlists.count - 1 { Divider().overlay(Palette.rule) }
                }
            }
            .padding(.horizontal, 14)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    @ViewBuilder
    private func playlistMenu(_ playlist: Playlist) -> some View {
        Button { play(playlist) } label: { Label("Play from top", systemImage: "play.fill") }
        if store.pinnedID == playlist.id {
            Button { store.setPinned(nil) } label: { Label("Unpin", systemImage: "pin.slash") }
        } else {
            Button { store.setPinned(playlist.id) } label: {
                Label(store.pinned.map { "Pin to top — replaces \($0.name)" } ?? "Pin to top",
                      systemImage: "pin")
            }
        }
        if playlist.kind != .queue {
            Button { sheet = .editPlaylist(playlist.id) } label: {
                Label("Edit playlist", systemImage: "slider.horizontal.3")
            }
            Button { store.duplicate(playlist.id) } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }
        }
        if !playlist.isBuiltIn {
            Button(role: .destructive) { store.delete(playlist.id) } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private var showsSection: some View {
        let shows = sortedShows
        return VStack(alignment: .leading, spacing: 10) {
            SectionLabel(title: "Shows") {
                Menu {
                    Picker("Sort", selection: $showsSort) {
                        Text("Name").tag(ShowsSort.name)
                        Text("Recently followed").tag(ShowsSort.recent)
                    }
                } label: {
                    Text("Sort").font(.footnote.weight(.semibold))
                }
            }
            LazyVStack(spacing: 0) {
                ForEach(Array(shows.enumerated()), id: \.element.persistentModelID) { index, podcast in
                    Button { sheet = .show(podcast) } label: {
                        ShowRow(podcast: podcast, newCount: newCounts[podcast.feedURL] ?? 0)
                    }
                    .buttonStyle(.plain)
                    if index < shows.count - 1 { Divider().overlay(Palette.rule) }
                }
            }
            .padding(.horizontal, 14)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }

    private var sortedShows: [Podcast] {
        switch showsSort {
        case .name: podcasts.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .recent: podcasts.sorted { $0.addedAt > $1.addedAt }
        }
    }

    // MARK: Actions and data

    private func play(_ playlist: Playlist) {
        let episodes = lists[playlist.id] ?? PlaylistContents.episodes(playlist, in: context)
        guard let first = episodes.first else { return }
        let source: PlaybackSource = playlist.kind == .queue
            ? .queue : .playlist(id: playlist.id, name: playlist.name)
        if player.load(first, from: source, order: episodes) { app.showingPlayer = true }
    }

    private func summary(of episodes: [Episode]) -> String {
        let seconds = episodes.reduce(0.0) { $0 + max(0, $1.duration - $1.playPosition) }
        guard !episodes.isEmpty else { return "" }
        return "\(episodes.count) · \(formatDurationShort(seconds))"
    }

    /// Saves come every few seconds while playing. Only a change to which
    /// episodes exist, which are queued, or which are finished matters here.
    private func needsReload(_ note: Notification) -> Bool {
        func ids(_ key: ModelContext.NotificationKey) -> [PersistentIdentifier] {
            note.userInfo?[key.rawValue] as? [PersistentIdentifier] ?? []
        }
        let inserted = ids(.insertedIdentifiers), deleted = ids(.deletedIdentifiers)
        let updated = ids(.updatedIdentifiers)
        if !inserted.isEmpty || !deleted.isEmpty { return true }
        guard let current = player.current else { return !updated.isEmpty }
        let others = updated.filter { $0 != current.persistentModelID }
        if !others.isEmpty { return true }
        let state = (id: current.persistentModelID, completed: current.isCompleted,
                     queued: current.addedToQueueAt != nil)
        defer { seenCurrent = state }
        guard let seen = seenCurrent, seen.id == state.id else { return true }
        return seen.completed != state.completed || seen.queued != state.queued
    }

    private func scheduleReload() {
        reloadTask?.cancel()
        reloadTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            reload()
        }
    }

    private func reload() {
        let now = Date.now
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.podcast?.isFollowed == true },
            sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
        descriptor.fetchLimit = PlaylistContents.fetchLimit
        let candidates = (try? context.fetch(descriptor)) ?? []
        var result: [String: [Episode]] = [:]
        for playlist in store.playlists {
            result[playlist.id] = playlist.kind == .rules
                ? PlaylistContents.arrange(candidates, rules: playlist.rules, now: now)
                : PlaylistContents.episodes(playlist, in: context, now: now)
        }
        lists = result
        let week = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let fresh = candidates.filter { $0.pubDate >= week && !$0.isCompleted && $0.playPosition <= 30 }
        newCounts = Dictionary(grouping: fresh) { $0.podcast?.feedURL ?? "" }.mapValues(\.count)
    }
}

/// One playlist on Home: its glyph, name, and what it holds.
private struct PlaylistRow: View {
    let playlist: Playlist
    let episodes: [Episode]
    let pinned: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: playlist.kind == .queue ? "text.line.first.and.arrowtriangle.forward"
                  : playlist.kind == .manual ? "music.note.list"
                  : playlist.id == Playlist.allEpisodesID ? "list.bullet" : "line.3.horizontal.decrease")
                .font(.body)
                .foregroundStyle(Palette.text)
                .frame(width: 36, height: 36)
                .background(Palette.field, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(playlist.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.text)
                    if pinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .foregroundStyle(Palette.secondary)
                            .accessibilityLabel("Pinned")
                    }
                }
                Text(detail)
                    .font(.meta(.caption))
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.hatch)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 58)
        .contentShape(Rectangle())
    }

    private var detail: String {
        let count = "\(episodes.count)"
        switch playlist.kind {
        case .queue:
            let seconds = episodes.reduce(0.0) { $0 + max(0, $1.duration - $1.playPosition) }
            return episodes.isEmpty ? "Empty · by hand" : "\(count) · \(formatDurationShort(seconds)) · by hand"
        case .rules:
            return "\(count) · \(PlaylistSummary.text(playlist.rules))"
        case .manual:
            return episodes.isEmpty ? "Empty · by hand" : "\(count) · by hand"
        }
    }
}

enum PlaylistSummary {
    /// "4 shows · last 2 days · newest first"
    static func text(_ rules: Playlist.Rules) -> String {
        var parts: [String] = []
        parts.append(rules.shows.isEmpty ? "all shows" : "\(rules.shows.count) show\(rules.shows.count == 1 ? "" : "s")")
        if rules.include != .unplayed { parts.append(rules.include.label.lowercased()) }
        if let days = rules.releasedWithinDays { parts.append("last \(days) day\(days == 1 ? "" : "s")") }
        if let minimum = rules.minimumMinutes { parts.append("over \(minimum) min") }
        if let maximum = rules.maximumMinutes { parts.append("under \(maximum) min") }
        parts.append(rules.order.label.lowercased())
        return parts.joined(separator: " · ")
    }
}

private struct ShowRow: View {
    let podcast: Podcast
    let newCount: Int

    var body: some View {
        HStack(spacing: 12) {
            Artwork(url: podcast.artworkURL, size: 36, corner: 8)
            Text(podcast.title)
                .font(.body)
                .foregroundStyle(Palette.text)
                .lineLimit(1)
            Spacer(minLength: 0)
            if newCount > 0 {
                Text("\(newCount)")
                    .font(.meta(.caption).weight(.semibold))
                    .foregroundStyle(Palette.secondary)
                    .accessibilityLabel("\(newCount) new")
            }
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.hatch)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }
}

/// A round, quiet icon button for headers.
struct CircleIconButton: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(Palette.text)
                .frame(width: 40, height: 40)
                .background(Palette.surface, in: Circle())
                .shadow(color: .black.opacity(0.08), radius: 4, y: 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Home's floating mini player. Tap to open Now Playing; long-press to stop.
struct HomeMiniPlayer: View {
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app

    var body: some View {
        if let episode = player.current {
            HStack(spacing: 10) {
                Artwork(url: episode.podcast?.artworkURL, size: 40, corner: 9)
                VStack(alignment: .leading, spacing: 6) {
                    Text(episode.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    MiniProgressBar()
                }
                Button { player.toggle() } label: {
                    Image(systemName: player.playbackRequested ? "pause.fill" : "play.fill")
                        .font(.body.weight(.bold))
                        .foregroundStyle(Palette.onFill)
                        .frame(width: 40, height: 40)
                        .background(Palette.fill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.playbackRequested ? "Pause" : "Play")
            }
            .padding(.horizontal, 12)
            .frame(height: 62)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
            .contentShape(Rectangle())
            .onTapGesture { app.showingPlayer = true }
            .contextMenu {
                Button { app.showingPlayer = true } label: { Label("Open player", systemImage: "chevron.up") }
                Button(role: .destructive) { player.stop() } label: {
                    Label("Stop playback", systemImage: "stop.fill")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Open player") { app.showingPlayer = true }
        }
    }
}

/// The only mini-player part that observes the playhead.
private struct MiniProgressBar: View {
    @Environment(PlayerService.self) private var player

    var body: some View {
        let total = max(player.duration, player.current?.duration ?? 0, 1)
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.rule)
                Capsule().fill(Palette.tint)
                    .frame(width: geometry.size.width * min(1, max(0, player.time / total)))
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}
