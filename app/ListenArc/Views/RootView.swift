import SwiftUI
import SwiftData

@MainActor
@Observable
final class AppModel {
    var showingPlayer = false

    var autoPrepareQueuedEpisodes = UserDefaults.standard.bool(
        forKey: AppDefaults.autoPrepareQueuedEpisodesKey) {
        didSet {
            UserDefaults.standard.set(autoPrepareQueuedEpisodes,
                                       forKey: AppDefaults.autoPrepareQueuedEpisodesKey)
        }
    }

    var skipModelBlocks = AdModelSettings.skipModelBlocks {
        didSet { AdModelSettings.skipModelBlocks = skipModelBlocks }
    }

    var playedRetention = PlayedRetention.current {
        didSet { PlayedRetention.current = playedRetention }
    }

    var prepareOnlyWhileCharging = UserDefaults.standard.bool(
        forKey: AppDefaults.prepareOnlyWhileChargingKey) {
        didSet {
            UserDefaults.standard.set(
                prepareOnlyWhileCharging,
                forKey: AppDefaults.prepareOnlyWhileChargingKey)
        }
    }

    var addsToQueueTop = UserDefaults.standard.bool(
        forKey: AppDefaults.addToQueueTopKey) {
        didSet {
            UserDefaults.standard.set(addsToQueueTop,
                                      forKey: AppDefaults.addToQueueTopKey)
        }
    }
}

struct RootView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \Podcast.addedAt, order: .reverse) private var podcasts: [Podcast]

    @State private var player = PlayerService()
    @State private var app = AppModel()
    @Environment(Pipeline.self) private var pipeline
    @AppStorage("startTab") private var tab = 0
    @State private var sampleEpisode: Episode?
    @State private var refreshingStaleFeeds = false
    @State private var lastSweepAt: Date?
    @State private var openedImportProgress: String?
    @State private var openedImportMessage: String?

    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("Library", systemImage: "square.stack.fill", value: 0) {
                LibraryView()
            }
            Tab("Feed", systemImage: "newspaper.fill", value: 1) {
                FeedView()
            }
            Tab("Queue", systemImage: "list.bullet", value: 2) {
                QueueView()
            }
            // Search is no longer a tab; it is the search field at the top of
            // Library. Settings deliberately keeps tag 4 rather than sliding
            // down to 3 — `startTab` is persisted, and renumbering would send
            // anyone whose last tab was Settings to a tab that no longer
            // exists. `migrateStartTab` handles the people who were left on 3.
            Tab("Settings", systemImage: "gearshape.fill", value: 4) {
                SettingsView()
            }
        }
    }

    var body: some View {
        // `safeAreaInset` on a TabView lays the accessory out *below* the tab
        // bar, covering it. `tabViewBottomAccessory` is the API that docks
        // above the bar. Branching the whole TabView (rather than making the
        // accessory content conditional) is deliberate: a conditional accessory
        // leaves an empty container docked when nothing is playing.
        Group {
            if player.current != nil {
                tabs.tabViewBottomAccessory {
                    MiniPlayer()
                        // Accessory content resolves outside the chain the
                        // `.environment` calls below establish, exactly like a
                        // sheet, so inject at the boundary.
                        .environment(player)
                        .environment(app)
                        .environment(pipeline)
                        .modelContext(context)
                }
            } else {
                tabs
            }
        }
        .environment(player)
        .environment(app)
        .environment(pipeline)
        .task {
            migrateStartTab()
            player.attach(modelContext: context)
            #if DEBUG
            seedQueueIfRequested()
            autoPlayIfRequested()
            #endif
            catchUpForegroundWork()
            #if DEBUG
            await autoProcessIfRequested()
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { player.persistPositionNow() }
            if phase == .active {
                catchUpForegroundWork()
            }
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
                .environment(pipeline)
                .modelContext(context)
        }
        .sheet(item: $sampleEpisode) { episode in
            NavigationStack { AnnotationView(episode: episode) }
                .environment(player)
                .environment(app)
                .environment(pipeline)
                .modelContext(context)
        }
        .onOpenURL { url in importSharedOPML(url) }
        .overlay {
            if let openedImportProgress {
                // A share-sheet import fetches every feed with a timeout, so
                // it runs for minutes. Blocking interaction is deliberate:
                // subscriptions are appearing underneath, and letting someone
                // drive the app through that is how you get two importers.
                ZStack {
                    Color.black.opacity(0.35).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(openedImportProgress)
                            .font(.callout)
                            .multilineTextAlignment(.center)
                    }
                    .padding(24)
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: 16,
                                                     style: .continuous))
                }
                .transition(.opacity)
            }
        }
        .alert("Import subscriptions", isPresented: Binding(
            get: { openedImportMessage != nil },
            set: { if !$0 { openedImportMessage = nil } }
        )) {
            Button("OK", role: .cancel) { openedImportMessage = nil }
        } message: {
            Text(openedImportMessage ?? "")
        }
        .alert("ListenArc couldn't save a change", isPresented: Binding(
            get: { pipeline.lastError != nil },
            set: { if !$0 { pipeline.clearLastError() } }
        )) {
            Button("OK", role: .cancel) { pipeline.clearLastError() }
        } message: {
            Text(pipeline.lastError ?? "Please try again.")
        }
    }

    /// An OPML file handed to us by another app — Overcast's "Export OPML"
    /// share sheet is the case this exists for. The Info.plist claims
    /// `org.opml.opml`, which is what puts ListenArc in that sheet; this is
    /// where the file actually arrives.
    private func importSharedOPML(_ url: URL) {
        guard url.isFileURL, openedImportProgress == nil else { return }
        openedImportProgress = "Reading subscriptions…"
        Task { @MainActor in
            defer { openedImportProgress = nil }
            do {
                let summary = try await OPMLImport.run(
                    OPMLImport.read(url), context: context, app: app,
                    pipeline: pipeline
                ) { completed, total in
                    openedImportProgress = total > 0
                        ? "Importing \(completed) of \(total)…"
                        : "Reading subscriptions…"
                }
                openedImportMessage = summary.message
            } catch {
                openedImportMessage = error.localizedDescription
            }
        }
    }

    /// The Search tab was tag 3 and is gone. Anyone whose last session ended
    /// there would otherwise launch into a `TabView` whose selection matches
    /// nothing. Library is where search now lives, so that is where they land.
    private func migrateStartTab() {
        if tab == 3 { tab = 0 }
    }

    @MainActor
    private func catchUpForegroundWork() {
        // No context reset here. Foreground and background work share the one
        // main context (see `ListenArcApp.init`), so there is no stale view to
        // discard — and a `rollback()` would throw away an in-flight episode's
        // unsaved transcript rather than adopting anything.
        BackgroundWork.reconcileDownloads(in: context, pipeline: pipeline)

        // Reconciliation above runs on every activation — it is what makes a
        // download that finished while we were away appear. The rest is
        // housekeeping over the whole library, and nothing it reads changes
        // second to second, so a quick app switch should not pay for it twice.
        let now = Date.now
        if let lastSweepAt, now.timeIntervalSince(lastSweepAt) < 60 { return }
        lastSweepAt = now

        EpisodeAutomation.cleanupPlayed(context: context,
                                        keeping: player.current?.guid,
                                        pipeline: pipeline)
        // `pendingEpisodes` already answers "what needs work", queue rules
        // included. Faulting `podcasts.flatMap(\.episodes)` in first pulled the
        // entire library into memory to compute a subset of the same answer.
        let pending = BackgroundWork.pendingEpisodes(in: context)
        EpisodeAutomation.preparePendingEpisodes(pending, pipeline: pipeline)
        refreshStaleFeedsIfNeeded()
    }

    private func refreshStaleFeedsIfNeeded() {
        guard !refreshingStaleFeeds else { return }
        let cutoff = Date.now.addingTimeInterval(-30 * 60)
        let stale = podcasts
            .filter { ($0.lastRefreshedAt ?? .distantPast) < cutoff }
            .sorted {
                ($0.lastRefreshedAt ?? .distantPast) <
                    ($1.lastRefreshedAt ?? .distantPast)
            }
            .prefix(8)
        guard !stale.isEmpty else { return }

        refreshingStaleFeeds = true
        // URLSession and parsing yield away from the UI actor; apply each
        // completed feed on the shared context so @Query views update live.
        Task { @MainActor in
            defer { refreshingStaleFeeds = false }
            await FeedRefresh.refreshAll(
                Array(stale), context: context, app: app, pipeline: pipeline)
        }
    }
}

#if DEBUG
extension RootView {
    /// Debug hook: `-autoPlay 1` starts playback immediately so the crash
    /// path can be reproduced without tapping.
    func autoPlayIfRequested() {
        guard UserDefaults.standard.bool(forKey: "autoPlay") else { return }
        let candidates = podcasts.flatMap(\.episodes)
            .filter { !$0.enclosureURL.isEmpty }
            .sorted { $0.pubDate > $1.pubDate }
        guard let episode = candidates.first else {
            return
        }
        // Deliberately does not present the player sheet: this hook exists to
        // exercise playback, and the mini player is what needs inspecting.
        player.load(episode)
    }

    /// Debug hook: `-seedQueue 1` queues a few undownloaded episodes so the
    /// queue and forecast UI can be inspected without tapping through.
    func seedQueueIfRequested() {
        guard UserDefaults.standard.bool(forKey: "seedQueue") else { return }
        let candidates = podcasts.flatMap(\.episodes)
            .filter { $0.addedToQueueAt == nil && $0.duration > 60 }
            .sorted { $0.pubDate > $1.pubDate }
        for episode in candidates.prefix(4) { episode.addedToQueueAt = .now }
        Persistence.save(context, operation: "Seed debug queue", pipeline: pipeline)
        EpisodeAutomation.prepareQueuedEpisodes(
            candidates.prefix(4).map { $0 }, app: app, pipeline: pipeline)
    }

    /// Debug hook: `-autoProcess 1` runs the full pipeline on the shortest
    /// available episode so the ad path can be exercised without tapping.
    func autoProcessIfRequested() async {
        guard UserDefaults.standard.bool(forKey: "autoProcess") else { return }
        try? await Task.sleep(for: .seconds(1))
        let candidates = podcasts.flatMap(\.episodes)
            .filter { $0.duration > 60 }
            .sorted { $0.duration < $1.duration }
        // The Simulator ships no speech models, so fall back to the bundled
        // real transcript rather than failing the demo path.
        if case .unavailable(let why) = await TranscriptionService.availability() {
            NSLog("ListenArc autoProcess: transcription unavailable — %@", why)
            let openSample = UserDefaults.standard.integer(forKey: "openSample")
            let size: SampleData.Size = openSample == 2 ? .large : .standard
            if let sample = SampleData.install(into: context, size: size) {
                NSLog("ListenArc autoProcess: sample loaded, %d ad segments",
                      sample.adSegments.count)
                if openSample > 0 {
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
#endif
