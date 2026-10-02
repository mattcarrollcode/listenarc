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
/// the shows, with Search and Settings floating over them. Everything else
/// opens as a sheet over it.
struct HomeView: View {
    @Binding var sheet: HomeSheet?

    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query(filter: #Predicate<Podcast> { $0.isFollowed }) private var podcasts: [Podcast]
    @AppStorage("homeShowsSort") private var showsSort = ShowsSort.name

    /// Each playlist's episodes, in order, fetched by hand (see `onLibraryChange`).
    @State private var lists: [String: [Episode]] = [:]
    /// Unplayed, unstarted episodes from the last week, by feed.
    @State private var newCounts: [String: Int] = [:]
    @State private var height: CGFloat = 844
    @State private var openEpisode: Episode?

    private var store: PlaylistStore { PlaylistStore.shared }

    enum ShowsSort: String { case name, recent }

    /// Three episodes on a typical phone, two on a small one, four on a large one.
    private var pinnedCount: Int { height < 700 ? 2 : height > 900 ? 4 : 3 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if podcasts.isEmpty { followPrompt }
                if let pinned = store.pinned { pinnedSection(pinned) }
                playlistsSection
                if !podcasts.isEmpty { showsSection }
            }
            .padding(.horizontal, 18)
            // Clear of the floating buttons until the content scrolls under them.
            .padding(.top, 52)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .overlay(alignment: .topTrailing) { floatingButtons }
        .background(Palette.ground)
        .refreshable {
            await FeedRefresh.refreshAll(podcasts, context: context, app: app, pipeline: pipeline)
            reload()
        }
        .safeAreaInset(edge: .bottom) {
            if player.current != nil {
                MiniPlayer()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .task { reload() }
        .onChange(of: store.playlists) { _, _ in reload() }
        .onChange(of: podcasts.count) { _, _ in reload() }
        .onLibraryChange { reload() }
        .appSheet(item: $openEpisode) { EpisodeSheet(episode: $0) }
    }

    // MARK: Sections

    private var floatingButtons: some View {
        HStack(spacing: 10) {
            CircleIconButton(systemImage: "magnifyingglass", label: "Search") {
                sheet = .search(podcasts.isEmpty ? .directory : .library)
            }
            CircleIconButton(systemImage: "gearshape", label: "Settings") { sheet = .settings }
        }
        .padding(.trailing, 18)
        .padding(.top, 4)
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
        .frame(maxWidth: .infinity, alignment: .leading)
        .card(padding: EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16))
    }

    private func pinnedSection(_ playlist: Playlist) -> some View {
        let episodes = lists[playlist.id] ?? []
        let shown = Array(episodes.prefix(pinnedCount))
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
                if !episodes.isEmpty {
                    Text("\(episodes.count) · \(formatDurationShort(episodes.remainingSeconds))")
                        .font(.meta(.caption))
                        .foregroundStyle(Palette.secondary)
                }
                Spacer()
                if !episodes.isEmpty {
                    Button { play(playlist) } label: { Label("Play", systemImage: "play.fill") }
                        .buttonStyle(.pill)
                }
            }
            .padding(.horizontal, 4)

            VStack(spacing: 0) {
                if episodes.isEmpty {
                    Text(playlist.kind == .rules
                         ? "Nothing matches this playlist right now."
                         : "Add episodes from a playlist or a show.")
                        .font(.subheadline)
                        .foregroundStyle(Palette.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 14)
                } else {
                    DividedRows(items: shown) { episode in
                        Button { openEpisode = episode } label: {
                            EpisodeRow(episode: episode, artworkSize: 40,
                                       requested: playlist.kind == .queue && app.autoPrepareQueuedEpisodes)
                                .padding(.vertical, 11)
                        }
                        .buttonStyle(.plain)
                        .contextMenu { EpisodeContextMenu(episode: episode) }
                    }
                    if episodes.count > shown.count {
                        Divider().overlay(Palette.rule)
                        Button { sheet = .playlist(playlist.id) } label: {
                            Text("See all \(episodes.count)")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Palette.tint)
                    }
                }
            }
            .card()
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
            DividedRows(items: store.playlists) { playlist in
                Button { sheet = .playlist(playlist.id) } label: {
                    PlaylistRow(playlist: playlist, episodes: lists[playlist.id] ?? [],
                                pinned: store.pinnedID == playlist.id)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button { play(playlist) } label: { Label("Play from top", systemImage: "play.fill") }
                    PlaylistActions(playlist: playlist) { sheet = .editPlaylist(playlist.id) }
                }
            }
            .card()
        }
    }

    private var showsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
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
            DividedRows(items: sortedShows) { podcast in
                Button { sheet = .show(podcast) } label: {
                    ShowRow(podcast: podcast, newCount: newCounts[podcast.feedURL] ?? 0)
                }
                .buttonStyle(.plain)
            }
            .card()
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
        if player.load(first, from: playlist.playbackSource, order: episodes) { app.showingPlayer = true }
    }

    /// One fetch of recent episodes serves every rules playlist and the
    /// shows' new counts; the Queue and hand-built playlists fetch their own.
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

/// Pin, edit, duplicate and delete: shared by Home's long-press menu and a
/// playlist's own menu.
struct PlaylistActions: View {
    let playlist: Playlist
    let edit: () -> Void

    private var store: PlaylistStore { PlaylistStore.shared }

    var body: some View {
        if store.pinnedID == playlist.id {
            Button { store.setPinned(nil) } label: { Label("Unpin from Home", systemImage: "pin.slash") }
        } else {
            Button { store.setPinned(playlist.id) } label: {
                Label(store.pinned.map { "Pin to Home — replaces \($0.name)" } ?? "Pin to Home",
                      systemImage: "pin")
            }
        }
        if playlist.kind != .queue {
            Button(action: edit) { Label("Edit playlist", systemImage: "slider.horizontal.3") }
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
}

/// One playlist on Home: its glyph, name, and what it holds.
private struct PlaylistRow: View {
    let playlist: Playlist
    let episodes: [Episode]
    let pinned: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: playlist.symbolName)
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
        switch playlist.kind {
        case .rules:
            return "\(episodes.count) · \(playlist.rules.summary)"
        case .queue, .manual:
            guard !episodes.isEmpty else { return "Empty · by hand" }
            return "\(episodes.count) · \(formatDurationShort(episodes.remainingSeconds)) · by hand"
        }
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
