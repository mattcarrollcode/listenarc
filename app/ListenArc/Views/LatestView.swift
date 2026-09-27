import SwiftData
import SwiftUI

/// The last 30 days from every show, by day. Played episodes gather in one
/// collapsed group at the end instead of fading in place.
struct LatestView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query(filter: #Predicate<Podcast> { $0.isFollowed }) private var podcasts: [Podcast]
    /// Fetched by hand, not with @Query: a query refetches all of these after
    /// every save, including the playback checkpoint every few seconds, which
    /// stalled scrolling. Rows and grouping follow each episode's own changes.
    @State private var episodes: [Episode] = []
    /// Lookups for save handling; a plain reference so updating it never
    /// re-renders the list.
    @State private var index = Index()
    @State private var days: [DayGroup] = []
    @State private var played: [Episode] = []
    @State private var showsPlayed = false

    final class Index {
        var byID: [PersistentIdentifier: Episode] = [:]
        var completed: Set<PersistentIdentifier> = []
        var day: [PersistentIdentifier: Date] = [:]
    }

    struct DayGroup: Identifiable {
        let id: Date
        let title: String
        let episodes: [Episode]

        var signature: [PersistentIdentifier] { episodes.map(\.persistentModelID) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if podcasts.isEmpty {
                    ScrollView {
                        EmptyState(title: "Follow a show",
                                   message: "Search for a show, or import your subscriptions from another app.") {
                            Button("Find a show") { app.selectedTab = .library }
                                .buttonStyle(.brandFilledCompact)
                        }
                        .padding(.top, 60)
                    }
                } else if days.isEmpty && played.isEmpty {
                    ScrollView {
                        EmptyState(title: "No new episodes",
                                   message: "New episodes from your shows appear here for 30 days.")
                            .padding(.top, 60)
                    }
                } else {
                    list
                }
            }
            .background(Palette.ground)
            .navigationTitle("Latest")
            .navigationDestination(for: Episode.self) { EpisodeDetailView(episode: $0) }
            .refreshable {
                await FeedRefresh.refreshAll(podcasts, context: context, app: app,
                                             pipeline: pipeline)
            }
            .task { appeared() }
            // Regroup from saves, not by reading every episode in `body`: that
            // made this view depend on all of them, so any change to any
            // episode re-ran the whole list.
            .onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)) { note in
                if Self.changesMembership(note) { reload() }
                else if playedStateChanged(note) { rebuild() }
            }
            .onChange(of: app.playedRetention) { _, _ in rebuild() }
        }
    }

    private var list: some View {
        List {
            ForEach(days) { day in
                Section {
                    ForEach(day.episodes) { episode in row(episode) }
                } header: {
                    Text(day.title).eyebrow()
                }
            }
            if !played.isEmpty {
                Section {
                    DisclosureGroup(isExpanded: $showsPlayed) {
                        ForEach(played) { episode in row(episode) }
                    } label: {
                        Text("Played · \(played.count)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Palette.secondary)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func row(_ episode: Episode) -> some View {
        NavigationLink(value: episode) {
            EpisodeRow(episode: episode)
        }
        .listRowBackground(Color.clear)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 64 }
        .swipeActions(edge: .leading) {
            Button {
                EpisodeAutomation.toggleQueue(episode, context: context, app: app,
                                              pipeline: pipeline)
            } label: {
                if episode.addedToQueueAt == nil {
                    Label("Up Next", systemImage: "text.append")
                } else {
                    Label("Remove", systemImage: "minus.circle")
                }
            }
            .tint(episode.addedToQueueAt == nil ? Palette.tint : Palette.secondary)
        }
        .contextMenu { EpisodeContextMenu(episode: episode) }
    }

    private static func descriptor() -> FetchDescriptor<Episode> {
        let cutoff = Date.now.addingTimeInterval(-31 * 24 * 60 * 60)
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.pubDate >= cutoff && $0.podcast?.isFollowed == true },
            sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
        descriptor.fetchLimit = 2_000
        return descriptor
    }

    /// Switching to this tab should not refetch a month of episodes: saves
    /// keep the list current. A count confirms nothing was missed meanwhile.
    private func appeared() {
        let count = (try? context.fetchCount(Self.descriptor())) ?? -1
        if index.byID.isEmpty || count != episodes.count { reload() } else { rebuild() }
    }

    private func reload() {
        episodes = (try? context.fetch(Self.descriptor())) ?? []
        let calendar = Calendar.current
        index.byID = Dictionary(episodes.map { ($0.persistentModelID, $0) }, uniquingKeysWith: { first, _ in first })
        index.day = index.byID.mapValues { calendar.startOfDay(for: $0.pubDate) }
        rebuild()
    }

    /// Episodes or shows added or removed, or a show followed or unfollowed.
    /// Everything else (positions, preparation, played state) changes objects
    /// this view already holds and observes.
    static func changesMembership(_ note: Notification) -> Bool {
        func entities(_ key: ModelContext.NotificationKey) -> [String] {
            (note.userInfo?[key.rawValue] as? [PersistentIdentifier])?.map(\.entityName) ?? []
        }
        let added = entities(.insertedIdentifiers) + entities(.deletedIdentifiers)
        return added.contains { $0 == "Episode" || $0 == "Podcast" }
            || entities(.updatedIdentifiers).contains("Podcast")
    }

    /// Only the episodes a save touched, and only whether one of them moved
    /// between the day groups and Played. Saves happen every few seconds
    /// during playback and preparation, and run inside the save call.
    private func playedStateChanged(_ note: Notification) -> Bool {
        let updated = note.userInfo?[ModelContext.NotificationKey.updatedIdentifiers.rawValue] as? [PersistentIdentifier] ?? []
        return updated.contains { id in
            guard let episode = index.byID[id] else { return false }
            return episode.isCompleted != index.completed.contains(id)
        }
    }

    private func rebuild() {
        let cutoff = Date.now.addingTimeInterval(-30 * 24 * 60 * 60)
        let retention = app.playedRetention
        let now = Date.now
        let visible = episodes.filter {
            $0.pubDate >= cutoff && $0.podcast?.isFollowed == true && $0.podcast != nil &&
                !EpisodeAutomation.retentionLapsed($0, now: now, retention: retention)
        }
        let newPlayed = visible.filter(\.isCompleted)
        index.completed = Set(newPlayed.map(\.persistentModelID))
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: visible.filter { !$0.isCompleted }) {
            index.day[$0.persistentModelID] ?? calendar.startOfDay(for: $0.pubDate)
        }
        let newDays = grouped.keys.sorted(by: >).map { day in
            DayGroup(id: day, title: Self.title(for: day, now: now, calendar: calendar),
                     episodes: (grouped[day] ?? []).sorted { $0.pubDate > $1.pubDate })
        }
        // Most saves change no grouping; leave the list untouched for those.
        if newPlayed.map(\.persistentModelID) != played.map(\.persistentModelID) { played = newPlayed }
        if newDays.map(\.signature) != days.map(\.signature) || newDays.map(\.title) != days.map(\.title) {
            days = newDays
        }
    }

    static func title(for day: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(day, inSameDayAs: now) { return "Today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(day, inSameDayAs: yesterday) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: day,
                                              to: calendar.startOfDay(for: now)).day,
           days < 7 {
            return day.formatted(.dateTime.weekday(.wide))
        }
        return day.formatted(.dateTime.month(.wide).day())
    }
}
