import SwiftData
import SwiftUI

struct RootView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Query(filter: #Predicate<Podcast> { $0.isFollowed }, sort: \Podcast.addedAt, order: .reverse) private var podcasts: [Podcast]

    @Environment(PlayerService.self) private var player
    @State private var app = AppModel()
    @Environment(Pipeline.self) private var pipeline
    @State private var sampleEpisode: Episode?
    @State private var refreshingStaleFeeds = false
    @State private var lastSweepAt: Date?
    @State private var openedImportProgress: String?
    @State private var openedImportMessage: String?
    @State private var returningFromBackground = false
    @State private var openedBackupURL: URL?
    @State private var showingBackupImport = false
    @State private var pairingCode: String?
    @State private var showingDeviceSync = false
    #if DEBUG
    @State private var debugScreen: DebugScreen?
    #endif

    private var tabs: some View {
        TabView(selection: $app.selectedTab) {
            Tab("Up Next", image: "GlyphUpNext", value: AppTab.upNext) {
                UpNextView()
            }
            Tab("Latest", systemImage: "newspaper", value: AppTab.latest) {
                LatestView()
            }
            Tab("Library", systemImage: "square.grid.2x2", value: AppTab.library) {
                LibraryView()
            }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                NavigationStack { SettingsView() }
            }
        }
        // The bar stays full width: minimizing on scroll collapsed it to one
        // corner, which read as the navigation disappearing.
        .tabBarMinimizeBehavior(.never)
    }

    var body: some View {
        // Keep the tab hierarchy (and its scroll/navigation state) alive as
        // playback starts. The explicit visibility API is available from 26.1.
        Group {
            if #available(iOS 26.1, *) {
                tabs.tabViewBottomAccessory(isEnabled: player.current != nil) {
                    miniPlayer
                }
            } else if player.current != nil {
                tabs.tabViewBottomAccessory { miniPlayer }
            } else {
                tabs
            }
        }
        .environment(player)
        .environment(app)
        .environment(pipeline)
        .tint(Palette.tint)
        .overlay(alignment: .top) { pipelineNotice }
        .animation(.spring(duration: 0.35), value: pipeline.lastError)
        .task {
            player.attach(modelContext: context)
            // Before any catch-up: what did the time away leave ready?
            PreparationScheduler.recordReadinessAtOpen(in: context)
            #if DEBUG
            ScrollBenchmark.seedLibraryIfRequested(in: context)
            ScrollBenchmark.runIfRequested(app: app, pipeline: pipeline)
            ScrollBenchmark.runTabsIfRequested(app: app, pipeline: pipeline)
            seedQueueIfRequested()
            autoPlayIfRequested()
            presentDebugScreenIfRequested()
            #endif
            catchUpForegroundWork()
            UpNextSnapshot.publish(from: context)
            #if DEBUG
            await autoProcessIfRequested()
            #endif
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                player.persistPositionNow()
                // Chapter work is not paused here: a chunk in flight finishes
                // in the leaving grace window, and no new one starts there.
                returningFromBackground = true
                UpNextSnapshot.publish(from: context)
                WatchSync.shared.sync()
            }
            if phase == .active {
                player.checkSleepDeadline()
                if returningFromBackground {
                    returningFromBackground = false
                    PreparationScheduler.recordReadinessAtOpen(in: context)
                }
                pipeline.chapterWork.resume()
                catchUpForegroundWork()
            }
        }
        .onChange(of: player.current?.episodeID) { _, playing in
            guard playing != nil else { return }
            // What is playing is prepared first.
            PreparationScheduler.reconcile(context: context, pipeline: pipeline, reason: "playing")
        }
        .sheet(isPresented: $app.showingPlayer) {
            PlayerView()
                // Sheets are hosted in a separate view hierarchy. Inject the
                // observable services at the presentation boundary.
                .environment(player)
                .environment(app)
                .environment(pipeline)
                .modelContext(context)
                .tint(Palette.tint)
        }
        .sheet(item: $sampleEpisode) { episode in
            NavigationStack { TranscriptView(episode: episode, startsMarking: true) }
                .environment(player)
                .environment(app)
                .environment(pipeline)
                .modelContext(context)
                .tint(Palette.tint)
        }
        .fullScreenCover(isPresented: Binding(
            get: { !app.hasSeenWelcome && podcasts.isEmpty },
            set: { if !$0 { app.hasSeenWelcome = true } }
        )) {
            WelcomeView()
                .environment(player)
                .environment(app)
                .environment(pipeline)
                .modelContext(context)
                .tint(Palette.tint)
        }
        .onOpenURL { url in open(url) }
        .onReceive(NotificationCenter.default.publisher(for: .librarySyncPreferencesChanged)) { _ in app.reloadAfterLibraryImport() }
        .sheet(isPresented: $showingDeviceSync) {
            NavigationStack { LibrarySyncView(initialPairingCode: pairingCode) }
                .environment(app).environment(player).environment(pipeline)
        }
        .sheet(isPresented: $showingBackupImport) {
            NavigationStack { LibraryTransferView(sourceURL: openedBackupURL) }
                .environment(app)
                .environment(player)
                .environment(pipeline)
        }
        #if DEBUG
        .sheet(item: $debugScreen) { screen in
            NavigationStack { debugView(screen) }
                .environment(player)
                .environment(app)
                .environment(pipeline)
                .modelContext(context)
                .tint(Palette.tint)
        }
        #endif
        .overlay {
            if let openedImportProgress {
                // A share-sheet import fetches every feed with a timeout, so
                // it runs for minutes. Blocking interaction is deliberate:
                // subscriptions are appearing underneath.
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
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
    }

    private var miniPlayer: some View {
        MiniPlayer()
            .environment(player)
            .environment(app)
            .environment(pipeline)
            .modelContext(context)
    }

    /// Background problems arrive as a notice, never a modal alert.
    @ViewBuilder private var pipelineNotice: some View {
        if let message = pipeline.lastError {
            Notice(message: message, systemImage: "exclamationmark.circle",
                   onDismiss: { pipeline.clearLastError() })
                .padding(.horizontal, 16)
                .padding(.top, 6)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    /// `listenarc://up-next` opens Up Next; `listenarc://up-next/play` also
    /// resumes or starts the next episode. Anything else is an OPML file.
    private func open(_ url: URL) {
        if url.scheme == "listenarc-pair" {
            pairingCode = url.absoluteString; showingDeviceSync = true; return
        }
        if url.isFileURL, url.pathExtension.lowercased() == "listenarcbackup" {
            openedBackupURL = url
            showingBackupImport = true
            return
        }
        guard url.scheme == "listenarc" else {
            importSharedOPML(url)
            return
        }
        guard url.host == "up-next" else { return }
        app.selectedTab = .upNext
        guard url.path == "/play" else { return }
        if player.current != nil {
            player.play()
            app.showingPlayer = true
            return
        }
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.addedToQueueAt != nil },
            sortBy: [SortDescriptor(\Episode.addedToQueueAt)])
        if let next = try? context.fetch(descriptor).sorted(by: Episode.queuePrecedes).first, player.load(next) {
            app.showingPlayer = true
        }
    }

    /// An OPML file handed over by another app, such as Overcast's "Export
    /// OPML" share sheet.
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

    @MainActor
    private func catchUpForegroundWork() {
        // No context reset here. Foreground and background work share the one
        // main context (see `ListenArcApp.init`).
        BackgroundWork.reconcileDownloads(in: context, pipeline: pipeline)
        // Every activation, not only after the throttle below: restart what
        // leaving paused, in priority order — including chapters for episodes
        // prepared earlier. A few bounded fetches.
        PreparationScheduler.reconcile(context: context, pipeline: pipeline, reason: "foreground")
        WatchSync.shared.sync()

        // The rest is housekeeping over the whole library, and nothing it
        // reads changes second to second, so a quick app switch should not
        // pay for it twice.
        let now = Date.now
        if let lastSweepAt, now.timeIntervalSince(lastSweepAt) < 60 { return }
        lastSweepAt = now

        EpisodeAutomation.cleanupPlayed(context: context,
                                        keeping: player.current?.episodeID,
                                        pipeline: pipeline)
        // After reconciliation above, so a delivered download is referenced
        // before its file could look orphaned.
        DownloadStore.sweepOrphanedAudio(context: context)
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
/// Screens `-debugScreen <name>` opens at launch, for screenshots without taps.
enum DebugScreen: Identifiable {
    case transcript(Episode)
    case episode(Episode)
    case settings
    case deviceSync
    case welcome

    var id: String {
        switch self {
        case .transcript: "transcript"
        case .episode: "episode"
        case .settings: "settings"
        case .deviceSync: "sync"
        case .welcome: "welcome"
        }
    }
}

extension RootView {
    /// Debug hook: `-debugScreen player|transcript|episode|settings|sync|welcome`.
    /// Uses an episode with a transcript when there is one; never plays audio.
    func presentDebugScreenIfRequested() {
        guard let screen = UserDefaults.standard.string(forKey: "debugScreen") else { return }
        var transcribed = FetchDescriptor<Episode>(predicate: #Predicate { $0.transcriptJSON != nil })
        transcribed.fetchLimit = 1
        var queued = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.addedToQueueAt != nil },
            sortBy: [SortDescriptor(\Episode.addedToQueueAt)])
        queued.fetchLimit = 1
        let sample = (try? context.fetch(transcribed))?.first ?? (try? context.fetch(queued))?.first
        switch screen {
        case "player":
            if let sample {
                player.previewForScreenshot(sample)
                app.showingPlayer = true
            }
        case "transcript":
            if let sample { debugScreen = .transcript(sample) }
        case "episode":
            if let sample { debugScreen = .episode(sample) }
        case "settings":
            debugScreen = .settings
        case "sync":
            debugScreen = .deviceSync
        case "welcome":
            debugScreen = .welcome
        default:
            break
        }
    }

    @ViewBuilder
    func debugView(_ screen: DebugScreen) -> some View {
        switch screen {
        case .transcript(let episode): TranscriptView(episode: episode)
        case .episode(let episode): EpisodeDetailView(episode: episode)
        case .settings: SettingsView()
        case .deviceSync: LibrarySyncView()
        case .welcome: WelcomeView()
        }
    }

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
        PreparationScheduler.reconcile(context: context, pipeline: pipeline, reason: "debug_seed")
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
            Diagnostics.emit("automation.speech_unavailable", outcome: "skipped", fields: ["reason": why])
            let openSample = UserDefaults.standard.integer(forKey: "openSample")
            let size: SampleData.Size = openSample == 2 ? .large : .standard
            if let sample = SampleData.install(into: context, size: size) {
                Diagnostics.emit("automation.sample_loaded", fields: ["segments": "\(sample.adSegments.count)"])
                if openSample > 0 {
                    sampleEpisode = sample
                }
            }
            return
        }
        guard let episode = candidates.first else {
            Diagnostics.emit("automation.no_episodes", outcome: "skipped")
            return
        }
        Diagnostics.emit("automation.process", episode: episode.episodeID, fields: ["duration": "\(episode.duration)"])
        pipeline.process(episode)
    }
}
#endif
