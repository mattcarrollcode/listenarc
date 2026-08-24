import SwiftUI
import SwiftData

@MainActor
@Observable
final class AppModel {
    var showingPlayer = false
    var searchSeeded = false
}

struct RootView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \Podcast.addedAt, order: .reverse) private var podcasts: [Podcast]

    @State private var player = PlayerService()
    @State private var app = AppModel()
    @State private var pipeline: Pipeline?
    @State private var tab = UserDefaults.standard.integer(forKey: "startTab")
    @State private var sampleEpisode: Episode?

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("Library", systemImage: "square.stack.fill", value: 0) {
                LibraryView()
            }
            Tab("Queue", systemImage: "list.bullet", value: 1) {
                QueueView()
            }
            Tab("Search", systemImage: "magnifyingglass", value: 2) {
                SearchView()
            }
            Tab("Settings", systemImage: "gearshape.fill", value: 3) {
                SettingsView()
            }
        }
    }

    var body: some View {
        Group {
            if player.current != nil {
                tabs.tabViewBottomAccessory { MiniPlayer() }
            } else {
                tabs
            }
        }
        .environment(player)
        .environment(app)
        .environment(pipeline ?? Pipeline(context: context))
        .task {
            if pipeline == nil { pipeline = Pipeline(context: context) }
            await seedIfEmpty()
            seedQueueIfRequested()
            await autoProcessIfRequested()
        }
        .sheet(isPresented: $app.showingPlayer) {
            PlayerView()
                // Sheets are hosted in a separate view hierarchy. Inject the
                // observable services at the presentation boundary instead
                // of relying on the presenting hierarchy to forward them.
                // Without this, @Environment(PlayerService.self) traps while
                // SwiftUI is building the player sheet.
                .environment(player)
                .environment(app)
                .environment(pipeline ?? Pipeline(context: context))
                .modelContext(context)
        }
        .sheet(item: $sampleEpisode) { episode in
            NavigationStack { AnnotationView(episode: episode) }
        }
    }

    /// First-run convenience so the app is useful immediately instead of
    /// showing an empty library. Remove once onboarding exists.
    private func seedIfEmpty() async {
        guard podcasts.isEmpty, !app.searchSeeded else { return }
        app.searchSeeded = true
        let names = [
            "The Indicator from Planet Money",
            "The Economics of Everyday Things",
            "Waveform: The MKBHD Podcast",
            "Search Engine"
        ]
        for name in names {
            guard let hit = try? await PodcastSearch.search(name).first,
                  let parsed = try? await FeedService.fetch(hit.feedURL),
                  !parsed.items.isEmpty else { continue }
            var feed = parsed
            if feed.title.isEmpty { feed.title = hit.title }
            if feed.author.isEmpty { feed.author = hit.author }
            let resolved = feed
            await MainActor.run {
                addPodcast(feed: hit.feedURL, parsed: resolved, context: context,
                           artworkFallback: hit.artworkURL)
            }
        }
    }
}

extension RootView {
    /// Debug hook: `-seedQueue 1` queues a few undownloaded episodes so the
    /// queue and forecast UI can be inspected without tapping through.
    func seedQueueIfRequested() {
        guard UserDefaults.standard.bool(forKey: "seedQueue") else { return }
        let candidates = podcasts.flatMap(\.episodes)
            .filter { $0.addedToQueueAt == nil && $0.duration > 60 }
            .sorted { $0.pubDate > $1.pubDate }
        for episode in candidates.prefix(4) { episode.addedToQueueAt = .now }
        try? context.save()
    }

    /// Debug hook: `-autoProcess 1` runs the full pipeline on the shortest
    /// available episode so the ad path can be exercised without tapping.
    func autoProcessIfRequested() async {
        guard UserDefaults.standard.bool(forKey: "autoProcess") else { return }
        guard let pipeline else { return }
        try? await Task.sleep(for: .seconds(1))
        let candidates = podcasts.flatMap(\.episodes)
            .filter { $0.duration > 60 }
            .sorted { $0.duration < $1.duration }
        // The Simulator ships no speech models, so fall back to the bundled
        // real transcript rather than failing the demo path.
        if case .unavailable(let why) = await TranscriptionService.availability() {
            NSLog("ListenArc autoProcess: transcription unavailable — %@", why)
            if let sample = SampleData.install(into: context) {
                NSLog("ListenArc autoProcess: sample loaded, %d ad segments",
                      sample.adSegments.count)
                if UserDefaults.standard.bool(forKey: "openSample") {
                    sampleEpisode = sample
                }
            }
            return
        }
        guard let episode = candidates.first else {
            NSLog("ListenArc autoProcess: no episodes available")
            return
        }
        NSLog("ListenArc autoProcess: %@ (%.0fs)", episode.title, episode.duration)
        pipeline.process(episode)
    }
}

@MainActor
func addPodcast(feed: String, parsed: ParsedFeed, context: ModelContext,
                artworkFallback: String? = nil) {
    // A feed with no playable items is almost always an error page that
    // happened to parse as XML. Never let one become a subscription.
    guard !parsed.items.isEmpty else { return }
    let existing = try? context.fetch(
        FetchDescriptor<Podcast>(predicate: #Predicate { $0.feedURL == feed }))
    let podcast: Podcast
    if let found = existing?.first {
        podcast = found
    } else {
        podcast = Podcast(feedURL: feed, title: parsed.title, author: parsed.author,
                          artworkURL: parsed.artworkURL ?? artworkFallback,
                          summary: parsed.summary)
        context.insert(podcast)
    }
    if podcast.artworkURL == nil { podcast.artworkURL = parsed.artworkURL ?? artworkFallback }

    let known = Set(podcast.episodes.map(\.guid))
    for item in parsed.items.prefix(50) where !known.contains(item.guid) {
        let episode = Episode(guid: item.guid, title: item.title, subtitle: item.subtitle,
                              pubDate: item.pubDate, duration: item.duration,
                              enclosureURL: item.enclosureURL,
                              enclosureLength: item.enclosureLength)
        episode.podcast = podcast
        context.insert(episode)
    }
    try? context.save()
}
