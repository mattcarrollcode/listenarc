import Foundation
import Observation
import SwiftData

/// A list you can play from. The Queue is built by hand (its members are
/// episodes with `addedToQueueAt`); other playlists are built by hand
/// (`episodeIDs`, in order) or by rules evaluated on demand, so they never
/// change on their own except as episodes arrive, are played, or the rules
/// change.
struct Playlist: Codable, Identifiable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case queue, rules, manual }

    /// Which episodes a rules playlist takes, by how much has been played.
    enum Include: String, Codable, CaseIterable, Sendable {
        case unplayed, inProgress, notStarted

        var label: String {
            switch self {
            case .unplayed: "New and in progress"
            case .inProgress: "In progress"
            case .notStarted: "Not started"
            }
        }
    }

    enum Order: String, Codable, CaseIterable, Sendable {
        case newestFirst, oldestFirst, byShow

        var label: String {
            switch self {
            case .newestFirst: "Newest first"
            case .oldestFirst: "Oldest first"
            case .byShow: "Grouped by show"
            }
        }
    }

    struct Rules: Equatable, Sendable {
        /// Feed URLs; empty means every followed show.
        var shows: [String] = []
        var include: Include = .unplayed
        /// Days since release; nil means any age.
        var releasedWithinDays: Int? = nil
        var minimumMinutes: Int? = nil
        var maximumMinutes: Int? = nil
        var downloadedOnly = false
        /// Shows whose episodes always sort first, in the playlist's order.
        var priorityShows: [String] = []
        var order: Order = .newestFirst

        /// "4 shows · last 2 days · newest first".
        var summary: String {
            var parts = [shows.isEmpty ? "all shows" : "\(shows.count) show\(shows.count == 1 ? "" : "s")"]
            if include != .unplayed { parts.append(include.label.lowercased()) }
            if let releasedWithinDays {
                parts.append("last \(releasedWithinDays) day\(releasedWithinDays == 1 ? "" : "s")")
            }
            if let minimumMinutes { parts.append("over \(minimumMinutes) min") }
            if let maximumMinutes { parts.append("under \(maximumMinutes) min") }
            parts.append(order.label.lowercased())
            return parts.joined(separator: " · ")
        }
    }

    static let queueID = "queue"
    static let allEpisodesID = "all"

    var id: String
    var name: String
    var kind: Kind
    var rules = Rules()
    /// A hand-built playlist's episodes, in order.
    var episodeIDs: [String] = []
    /// After an episode ends: play the next one in this playlist, or stop.
    var continuesAfterEpisode = true
    /// How many of the first episodes to prepare ahead of time.
    var prepareAhead = 0
    /// Listed in CarPlay.
    var inCarPlay = true
    /// How many of the first episodes to keep on Apple Watch (0: none).
    /// The Queue instead uses each episode's own Watch selection.
    var watchCount = 0

    init(id: String, name: String, kind: Kind, rules: Rules = Rules(), episodeIDs: [String] = [],
         continuesAfterEpisode: Bool = true, prepareAhead: Int = 0, inCarPlay: Bool = true,
         watchCount: Int = 0) {
        self.id = id
        self.name = name
        self.kind = kind
        self.rules = rules
        self.episodeIDs = episodeIDs
        self.continuesAfterEpisode = continuesAfterEpisode
        self.prepareAhead = prepareAhead
        self.inCarPlay = inCarPlay
        self.watchCount = watchCount
    }

    /// Fields added later decode as their defaults, so stored and synced
    /// playlists from older builds keep working.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        kind = try container.decode(Kind.self, forKey: .kind)
        rules = try container.decodeIfPresent(Rules.self, forKey: .rules) ?? Rules()
        episodeIDs = try container.decodeIfPresent([String].self, forKey: .episodeIDs) ?? []
        continuesAfterEpisode = try container.decodeIfPresent(Bool.self, forKey: .continuesAfterEpisode) ?? true
        prepareAhead = try container.decodeIfPresent(Int.self, forKey: .prepareAhead) ?? 0
        inCarPlay = try container.decodeIfPresent(Bool.self, forKey: .inCarPlay) ?? true
        watchCount = try container.decodeIfPresent(Int.self, forKey: .watchCount) ?? 0
    }

    var isBuiltIn: Bool { id == Self.queueID || id == Self.allEpisodesID }

    /// Where playback continues after an episode started from this playlist.
    var playbackSource: PlaybackSource {
        kind == .queue ? .queue : .playlist(id: id, name: name)
    }

    var symbolName: String {
        switch kind {
        case .queue: "text.line.first.and.arrowtriangle.forward"
        case .manual: "music.note.list"
        case .rules: id == Self.allEpisodesID ? "list.bullet" : "line.3.horizontal.decrease"
        }
    }

    static let queue = Playlist(id: queueID, name: "Queue", kind: .queue)
    static let allEpisodes = Playlist(
        id: allEpisodesID, name: "All Episodes", kind: .rules,
        rules: Rules(releasedWithinDays: 30), prepareAhead: 3)

    static func newRules(name: String = "New playlist") -> Playlist {
        Playlist(id: UUID().uuidString, name: name, kind: .rules)
    }

    static func newManual(name: String = "New playlist") -> Playlist {
        Playlist(id: UUID().uuidString, name: name, kind: .manual)
    }
}

/// Starting points for a new playlist.
enum PlaylistTemplate: CaseIterable, Identifiable {
    case inProgress, short, oneShowInOrder, recentNews, downloaded, long

    var id: Self { self }

    var title: String {
        switch self {
        case .inProgress: "In progress"
        case .short: "Short"
        case .oneShowInOrder: "One show, in order"
        case .recentNews: "Last two days"
        case .downloaded: "Downloaded"
        case .long: "Long listens"
        }
    }

    var subtitle: String {
        switch self {
        case .inProgress: "Started, not finished"
        case .short: "Under 30 minutes"
        case .oneShowInOrder: "Oldest first, to catch up"
        case .recentNews: "Released in the last 2 days"
        case .downloaded: "Ready offline"
        case .long: "Over 45 minutes"
        }
    }

    func playlist() -> Playlist {
        var playlist = Playlist.newRules(name: title)
        switch self {
        case .inProgress: playlist.rules.include = .inProgress
        case .short: playlist.rules.maximumMinutes = 30
        case .oneShowInOrder: playlist.rules.order = .oldestFirst
        case .recentNews: playlist.rules.releasedWithinDays = 2
        case .downloaded: playlist.rules.downloadedOnly = true
        case .long: playlist.rules.minimumMinutes = 45
        }
        return playlist
    }
}

/// The playlists, their order and the one pinned to the top of Home, kept in
/// preferences. They are small settings, not library content.
@MainActor
@Observable
final class PlaylistStore {
    static let shared = PlaylistStore()
    static let playlistsKey = "playlists.v1"
    static let pinnedKey = "pinnedPlaylist"

    private let defaults: UserDefaults
    private(set) var playlists: [Playlist]
    /// At most one playlist is pinned; pinning another replaces it.
    private(set) var pinnedID: String?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        playlists = Self.load(defaults: defaults)
        // The Queue is pinned until someone pins something else or unpins it.
        let stored = defaults.string(forKey: Self.pinnedKey)
        pinnedID = stored == nil ? Playlist.queueID : (stored!.isEmpty ? nil : stored)
    }

    /// Stored as JSON text so it travels with backups and sync as a string
    /// preference.
    private static func load(defaults: UserDefaults) -> [Playlist] {
        var stored = defaults.string(forKey: playlistsKey)
            .flatMap { try? JSONDecoder().decode([Playlist].self, from: Data($0.utf8)) } ?? []
        // The built-ins always exist, at the front unless moved.
        if !stored.contains(where: { $0.id == Playlist.allEpisodesID }) { stored.insert(.allEpisodes, at: 0) }
        if !stored.contains(where: { $0.id == Playlist.queueID }) { stored.insert(.queue, at: 0) }
        return stored
    }

    var pinned: Playlist? { pinnedID.flatMap(playlist) }
    var manualPlaylists: [Playlist] { playlists.filter { $0.kind == .manual } }

    /// After a restore or a sync changed the stored playlists.
    func reload() {
        playlists = Self.load(defaults: defaults)
        let stored = defaults.string(forKey: Self.pinnedKey)
        pinnedID = stored == nil ? Playlist.queueID : (stored!.isEmpty ? nil : stored)
    }

    func add(_ episode: Episode, to id: String) {
        guard var playlist = playlist(id), playlist.kind == .manual,
              !playlist.episodeIDs.contains(episode.episodeID) else { return }
        playlist.episodeIDs.append(episode.episodeID)
        save(playlist)
    }

    func remove(_ episodeID: String, from id: String) {
        guard var playlist = playlist(id), playlist.kind == .manual else { return }
        playlist.episodeIDs.removeAll { $0 == episodeID }
        save(playlist)
    }

    func reorder(_ id: String, to episodeIDs: [String]) {
        guard var playlist = playlist(id), playlist.kind == .manual else { return }
        playlist.episodeIDs = episodeIDs
        save(playlist)
    }

    func playlist(_ id: String) -> Playlist? { playlists.first { $0.id == id } }

    func save(_ playlist: Playlist) {
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            playlists[index] = playlist
        } else {
            playlists.append(playlist)
        }
        persist()
    }

    func delete(_ id: String) {
        guard let playlist = playlist(id), !playlist.isBuiltIn else { return }
        playlists.removeAll { $0.id == id }
        if pinnedID == id { pinnedID = Playlist.queueID }
        persist()
    }

    @discardableResult
    func duplicate(_ id: String) -> Playlist? {
        guard var copy = playlist(id), copy.kind != .queue else { return nil }
        copy.id = UUID().uuidString
        copy.name += " copy"
        save(copy)
        return copy
    }

    /// Pinning replaces whatever was pinned; unpinning leaves nothing pinned.
    func setPinned(_ id: String?) {
        pinnedID = id
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(playlists) {
            defaults.set(String(decoding: data, as: UTF8.self), forKey: Self.playlistsKey)
        }
        defaults.set(pinnedID ?? "", forKey: Self.pinnedKey)
        Diagnostics.emit("settings.playlists", fields: ["count": "\(playlists.count)", "pinned": pinnedID ?? "none"])
    }
}

/// What a playlist contains, in order.
@MainActor
enum PlaylistContents {
    /// Bounded: a rules playlist reads at most this many recent episodes.
    static let fetchLimit = 2_000

    static func episodes(_ playlist: Playlist, in context: ModelContext, now: Date = .now) -> [Episode] {
        switch playlist.kind {
        case .queue:
            let descriptor = FetchDescriptor<Episode>(
                predicate: #Predicate { $0.addedToQueueAt != nil },
                sortBy: [SortDescriptor(\Episode.addedToQueueAt)])
            return ((try? context.fetch(descriptor)) ?? []).sorted(by: Episode.queuePrecedes)
        case .manual:
            return members(playlist.episodeIDs, in: context).filter { !$0.isCompleted }
        case .rules:
            var descriptor: FetchDescriptor<Episode>
            if let days = playlist.rules.releasedWithinDays {
                let cutoff = now.addingTimeInterval(-Double(days) * 24 * 60 * 60)
                descriptor = FetchDescriptor<Episode>(
                    predicate: #Predicate { $0.pubDate >= cutoff && $0.podcast?.isFollowed == true },
                    sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
            } else {
                descriptor = FetchDescriptor<Episode>(
                    predicate: #Predicate { $0.podcast?.isFollowed == true },
                    sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
            }
            descriptor.fetchLimit = fetchLimit
            return arrange((try? context.fetch(descriptor)) ?? [], rules: playlist.rules, now: now)
        }
    }

    /// The first `count` episodes, for preparing ahead and Apple Watch. These
    /// run on every scheduler pass and Watch sync, so a playlist ordered by
    /// date with no priority shows reads a small window first and the full
    /// list only if that window falls short.
    static func first(_ count: Int, of playlist: Playlist, in context: ModelContext,
                      now: Date = .now) -> [Episode] {
        guard count > 0 else { return [] }
        let rules = playlist.rules
        guard playlist.kind == .rules, rules.order != .byShow, rules.priorityShows.isEmpty else {
            return Array(episodes(playlist, in: context, now: now).prefix(count))
        }
        let cutoff = rules.releasedWithinDays.map { now.addingTimeInterval(-Double($0) * 24 * 60 * 60) }
            ?? .distantPast
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.pubDate >= cutoff && $0.podcast?.isFollowed == true },
            sortBy: [SortDescriptor(\Episode.pubDate, order: rules.order == .oldestFirst ? .forward : .reverse)])
        descriptor.fetchLimit = max(200, count * 20)
        let window = arrange((try? context.fetch(descriptor)) ?? [], rules: rules, now: now)
        if window.count >= count { return Array(window.prefix(count)) }
        return Array(episodes(playlist, in: context, now: now).prefix(count))
    }

    /// Episodes by ID, in the given order; IDs no longer in the library drop out.
    static func members(_ ids: [String], in context: ModelContext) -> [Episode] {
        guard !ids.isEmpty else { return [] }
        let wanted: [String?] = ids
        let plain = ids
        // Two fetches: the store cannot evaluate `internalID ?? guid`.
        let byInternal = (try? context.fetch(FetchDescriptor<Episode>(
            predicate: #Predicate { wanted.contains($0.internalID) }))) ?? []
        let legacy = (try? context.fetch(FetchDescriptor<Episode>(
            predicate: #Predicate { $0.internalID == nil && plain.contains($0.guid) }))) ?? []
        let index = Dictionary((byInternal + legacy).map { ($0.episodeID, $0) },
                               uniquingKeysWith: { first, _ in first })
        return ids.compactMap { index[$0] }
    }

    /// The pure part: filter and order already-fetched episodes.
    static func arrange(_ candidates: [Episode], rules: Playlist.Rules, now: Date = .now) -> [Episode] {
        let shows = Set(rules.shows)
        let cutoff = rules.releasedWithinDays.map { now.addingTimeInterval(-Double($0) * 24 * 60 * 60) }
        let kept = candidates.filter { episode in
            guard let feed = episode.podcast?.feedURL, episode.podcast?.isFollowed == true else { return false }
            if !shows.isEmpty, !shows.contains(feed) { return false }
            if let cutoff, episode.pubDate < cutoff { return false }
            if episode.isCompleted { return false }
            let started = episode.playPosition > 30
            switch rules.include {
            case .unplayed: break
            case .inProgress: if !started { return false }
            case .notStarted: if started { return false }
            }
            let minutes = episode.duration / 60
            if let minimum = rules.minimumMinutes, episode.duration > 0, minutes < Double(minimum) { return false }
            if let maximum = rules.maximumMinutes, episode.duration > 0, minutes > Double(maximum) { return false }
            if rules.downloadedOnly, episode.localFileName == nil { return false }
            return true
        }
        let ordered: [Episode]
        switch rules.order {
        case .newestFirst:
            ordered = kept.sorted { ($0.pubDate, $0.episodeID) > ($1.pubDate, $1.episodeID) }
        case .oldestFirst:
            ordered = kept.sorted { ($0.pubDate, $0.episodeID) < ($1.pubDate, $1.episodeID) }
        case .byShow:
            ordered = kept.sorted {
                let left = $0.podcast?.title ?? "", right = $1.podcast?.title ?? ""
                if left != right { return left.localizedStandardCompare(right) == .orderedAscending }
                return ($0.pubDate, $0.episodeID) > ($1.pubDate, $1.episodeID)
            }
        }
        guard !rules.priorityShows.isEmpty else { return ordered }
        let priority = Set(rules.priorityShows)
        let first = ordered.filter { priority.contains($0.podcast?.feedURL ?? "") }
        return first + ordered.filter { !priority.contains($0.podcast?.feedURL ?? "") }
    }
}

extension Playlist.Rules: Codable {
    private enum CodingKeys: String, CodingKey {
        case shows, include, releasedWithinDays, minimumMinutes, maximumMinutes, downloadedOnly, priorityShows, order
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        shows = try container.decodeIfPresent([String].self, forKey: .shows) ?? []
        include = try container.decodeIfPresent(Playlist.Include.self, forKey: .include) ?? .unplayed
        releasedWithinDays = try container.decodeIfPresent(Int.self, forKey: .releasedWithinDays)
        minimumMinutes = try container.decodeIfPresent(Int.self, forKey: .minimumMinutes)
        maximumMinutes = try container.decodeIfPresent(Int.self, forKey: .maximumMinutes)
        downloadedOnly = try container.decodeIfPresent(Bool.self, forKey: .downloadedOnly) ?? false
        priorityShows = try container.decodeIfPresent([String].self, forKey: .priorityShows) ?? []
        order = try container.decodeIfPresent(Playlist.Order.self, forKey: .order) ?? .newestFirst
    }
}

extension Collection where Element == Episode {
    /// Listening time left across these episodes.
    var remainingSeconds: Double {
        reduce(0) { $0 + ($1.isCompleted ? 0 : Swift.max(0, $1.duration - $1.playPosition)) }
    }
}
