import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct QueueView: View {
    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Query(filter: #Predicate<Episode> { $0.addedToQueueAt != nil },
           sort: \Episode.addedToQueueAt) private var queued: [Episode]

    var body: some View {
        NavigationStack {
            Group {
                if queued.isEmpty {
                    ContentUnavailableView {
                        Label("Queue is empty", systemImage: "list.bullet")
                    } description: {
                        Text("Add episodes from a show to build a playlist.")
                    }
                } else {
                    List {
                        ForEach(queued) { episode in
                            QueueRow(episode: episode)
                        }
                        .onDelete { indexes in
                            for i in indexes { queued[i].addedToQueueAt = nil }
                            Persistence.save(context, operation: "Remove queued episodes", pipeline: pipeline)
                        }
                        .onMove { fromOffsets, toOffset in
                            var reordered = queued
                            reordered.move(fromOffsets: fromOffsets, toOffset: toOffset)
                            // Spread the rewritten stamps backwards from now so
                            // the last row still sorts ahead of whatever the
                            // user queues next. Stamping forward from now would
                            // put future dates on every row and send the next
                            // episode added straight to the top of the queue.
                            let base = Date.now
                            for (index, episode) in reordered.enumerated() {
                                episode.addedToQueueAt = base.addingTimeInterval(
                                    Double(index - reordered.count))
                            }
                            Persistence.save(context, operation: "Reorder queue", pipeline: pipeline)
                        }
                    }
                    .listStyle(.plain)
                    .navigationDestination(for: Episode.self) {
                        EpisodeDetailView(episode: $0)
                    }
                }
            }
            .navigationTitle("Queue")
            .toolbar { EditButton() }
        }
    }
}

private struct QueueRow: View {
    let episode: Episode
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app

    private var live: EpisodeProgress? { pipeline.progress(for: episode.guid) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                NavigationLink(value: episode) {
                    HStack(spacing: 12) {
                        Artwork(url: episode.podcast?.artworkURL, size: 44, corner: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(episode.title).font(.subheadline).lineLimit(2)
                            Text(episode.podcast?.title ?? "")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
                Button {
                    if player.load(episode) { app.showingPlayer = true }
                } label: { Image(systemName: "play.circle") }
                    .buttonStyle(.plain)
            }
            if episode.processing != .ready {
                PipelineStepsView(progress: live?.value ?? Pipeline.forecast(for: episode),
                                  compact: true)
                if episode.processing != .queued &&
                    !(live?.value.isWorking ?? false) {
                    Button("Prepare now") {
                        BackgroundWork.prepareNow(episode, pipeline: pipeline)
                    }
                        .font(.caption2.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

struct SettingsView: View {
    /// One `.fileImporter` for the whole screen, dispatched by kind. Two
    /// `isPresented` importers on one view make SwiftUI silently drop the
    /// inner one — that is what broke OPML import — so a new import adds a
    /// case here rather than a second modifier.
    private enum ImportKind: Identifiable, Hashable {
        case opml
        var id: Self { self }

        /// `.opml` has no system UTI; it resolves to a dynamic type beneath
        /// `public.data`, so `.data` is load-bearing rather than over-broad.
        var contentTypes: [UTType] {
            switch self {
            case .opml: return [.xml, .data]
            }
        }
    }

    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query private var episodes: [Episode]
    @Query(filter: #Predicate<Episode> { $0.addedToQueueAt != nil })
    private var queuedEpisodes: [Episode]
    @State private var exportURL: URL?
    @State private var showingShare = false
    @State private var exportSummary = ""
    // Split deliberately: SwiftUI owns `showingImporter` and clears it on
    // dismissal, `importing` is ours and survives long enough for the
    // completion handler to know which import it is finishing.
    @State private var importing: ImportKind?
    @State private var showingImporter = false
    @State private var importingOPML = false
    @State private var importedCount = 0
    @State private var importTotal = 0
    @State private var importMessage = ""
    @State private var showingImportResult = false
    @State private var adModelAvailability: AdModelAvailability = .absent
    @State private var adModelConfiguration: AdModelConfig?
    @State private var adEnginePolicyVersion: String?
    @State private var annotatedCount = 0
    @State private var backgroundStatus = BackgroundStatusSnapshot.load()
    @AppStorage("skipModelBlocks") private var skipModelBlocks = true
    @AppStorage(AppDefaults.prepareOnlyWhileChargingKey)
    private var prepareOnlyWhileCharging = true
    // Same key and raw values as PlayedRetention.current. @AppStorage makes
    // the picker row re-render on change; a Binding straight into UserDefaults
    // gives SwiftUI nothing observable and the selection goes stale.
    @AppStorage("playedRetention") private var playedRetentionRaw =
        PlayedRetention.threeDays.rawValue

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Skip ads automatically", isOn: Binding(
                        get: { player.skipAdsEnabled },
                        set: { player.skipAdsEnabled = $0 }))
                    Toggle("Skip model-detected ads", isOn: Binding(
                        get: { AdModelSettings.skipModelBlocks },
                        set: { value in
                            AdModelSettings.skipModelBlocks = value
                            skipModelBlocks = value
                        }))
                    LabeledContent("Detector", value: AdDetector.version)
                } header: {
                    Text("Ad skipping")
                } footer: {
                    Text("Applies when an episode is processed or re-run. The active experimental model can add model-only skips; turn this off and re-run detection to keep lexical skips only.")
                }

                Section("Playback") {
                    Picker("Default speed", selection: Binding(
                        get: { player.rate },
                        set: { player.rate = $0 })) {
                        ForEach([0.8, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0], id: \.self) {
                            Text(String(format: "%.2g×", $0)).tag($0)
                        }
                    }
                }

                Section {
                    NavigationLink {
                        PodcastSettingsListView()
                    } label: {
                        Label("Podcast specific settings", systemImage: "gearshape.2")
                    }
                }

                Section {
                    Toggle("Automatically prepare queued episodes", isOn: Binding(
                        get: { app.autoPrepareQueuedEpisodes },
                        set: { value in
                            app.autoPrepareQueuedEpisodes = value
                            if value {
                                EpisodeAutomation.prepareQueuedEpisodes(
                                    episodes, app: app, pipeline: pipeline)
                            }
                        }
                    ))
                    Toggle("Prepare episodes only while charging",
                           isOn: $prepareOnlyWhileCharging)
                    LabeledContent("Queued episodes", value: "\(queuedEpisodes.count)")
                } header: {
                    Text("Queue")
                } footer: {
                    Text("When enabled, any episode added to the queue is downloaded, transcribed, and analyzed automatically.")
                }

                Section {
                    if importingOPML {
                        // Each feed is fetched with a 10s timeout, so a large
                        // export takes minutes. Without a count on screen a
                        // working import is indistinguishable from a dead one.
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(importTotal > 0
                                 ? "Importing \(importedCount) of \(importTotal)…"
                                 : "Reading file…")
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Button {
                            importing = .opml
                            showingImporter = true
                        } label: {
                            Label("Import OPML", systemImage: "square.and.arrow.down")
                        }
                    }
                } header: {
                    Text("Subscriptions")
                } footer: {
                    Text("Import subscriptions from another podcast app. ListenArc will refresh each feed and keep subscriptions whose feeds are temporarily unavailable.")
                }

                Section {
                    Picker("Remove played episodes", selection: Binding(
                        get: { PlayedRetention(rawValue: playedRetentionRaw) ?? .threeDays },
                        set: {
                            playedRetentionRaw = $0.rawValue
                            PlayedRetention.current = $0
                        })) {
                        ForEach(PlayedRetention.allCases, id: \.self) { retention in
                            Text(retention.label).tag(retention)
                        }
                    }
                    LabeledContent("Episodes", value: "\(episodes.count)")
                    LabeledContent("Downloaded",
                                   value: "\(episodes.filter(\.isDownloaded).count)")
                } header: { Text("Storage") } footer: {
                    Text("Played episodes stay at the bottom of your feed for this long. After that, their download and transcript are removed to free space. Your ad corrections are kept.")
                }

                Section("About") {
                    LabeledContent("Version", value: AppVersion.display)
                    LabeledContent("Commit", value: AppVersion.commit)
                        .textSelection(.enabled)
                    LabeledContent("Background refresh",
                                   value: backgroundStatus.refresh)
                    LabeledContent("Background processing",
                                   value: backgroundStatus.processing)
                }

                Section {
                    LabeledContent("Ad model", value: adModelStatus)
                    Button {
                        prepareExport()
                    } label: {
                        Label("Export annotation data", systemImage: "square.and.arrow.up")
                    }
                    .disabled(annotatedCount == 0)
                    LabeledContent("Annotated episodes", value: "\(annotatedCount)")
                } header: {
                    Text("Developer")
                } footer: {
                    Text("Exports your ad corrections, detector predictions, and nearby transcript excerpts. Nothing is sent anywhere; the file is shared only when you choose to.")
                }
            }
            .navigationTitle("Settings")
            .task {
                await refreshAdModelStatus()
                annotatedCount = episodes.reduce(into: 0) {
                    if !$1.annotations.isEmpty { $0 += 1 }
                }
                backgroundStatus = .load()
            }
            .sheet(isPresented: $showingShare) {
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("Share \(exportSummary)", systemImage: "square.and.arrow.up")
                    }
                    .padding()
                    .presentationDetents([.height(180)])
                }
            }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: (importing ?? .opml).contentTypes
            ) { result in
                // Read the kind from `importing`, never from the presentation
                // binding: SwiftUI sets `isPresented` back to false *before* it
                // delivers this result, so a kind stored in that binding is
                // already gone by the time the file has been picked.
                let kind = importing
                importing = nil
                switch kind {
                case .opml: importOPML(result)
                case nil: break
                }
            }
            .alert("Import subscriptions", isPresented: $showingImportResult) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(importMessage)
            }
        }
    }

    private var adModelStatus: String {
        switch adModelAvailability {
        case .absent:
            // Should not happen now that a model ships with the app; if it does,
            // the bundle is missing a resource rather than the user skipping a step.
            return "Missing from app"
        case .ready(let version, let experimental):
            let calibration = adModelConfiguration?.calibration == nil
                ? "uncalibrated"
                : "calibrated"
            let policy = adEnginePolicyVersion.map { " · policy \($0)" } ?? ""
            let suffix = experimental ? " · experimental" : ""
            return "\(version) · \(calibration)\(policy)\(suffix)"
        case .failed(let reason):
            return "Failed: \(reason)"
        }
    }

    private func prepareExport() {
        let annotated = episodes.filter { !$0.annotations.isEmpty }
        let contents = AnnotationExport.build(episodes: annotated)
        let count = annotated.reduce(0) { $0 + $1.annotations.count }
        exportSummary = "\(annotated.count) episodes · \(count) annotations"
        exportURL = AnnotationExport.write(contents)
        showingShare = exportURL != nil
    }

    private func importOPML(_ result: Result<URL, Error>) {
        let url: URL
        switch result {
        case .success(let picked):
            url = picked
        case .failure(let error):
            // Dismissing the picker is not a failure worth an alert; anything
            // else is, or the button just appears not to work.
            if (error as? CocoaError)?.code != .userCancelled {
                importMessage = error.localizedDescription
                showingImportResult = true
            }
            return
        }
        importingOPML = true
        importedCount = 0
        importTotal = 0

        Task { @MainActor in
            defer {
                importingOPML = false
                importedCount = 0
                importTotal = 0
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }

            do {
                let subscriptions = OPMLParser.parse(try Data(contentsOf: url))
                guard !subscriptions.isEmpty else {
                    throw OPMLImportError.noSubscriptions
                }

                var added = 0
                var refreshed = 0
                var unavailable = 0
                importTotal = subscriptions.count

                for subscription in subscriptions {
                    importedCount += 1
                    let feedURL = subscription.feedURL
                    let existing = try? context.fetch(
                        FetchDescriptor<Podcast>(predicate: #Predicate {
                            $0.feedURL == feedURL
                        })).first

                    if var parsed = try? await FeedService.fetch(feedURL),
                       !parsed.items.isEmpty {
                        if parsed.title.isEmpty { parsed.title = subscription.title }
                        let podcast = addPodcast(
                            feed: feedURL, parsed: parsed, context: context,
                            app: app, pipeline: pipeline)
                        if podcast != nil {
                            if existing == nil { added += 1 } else { refreshed += 1 }
                            continue
                        }
                    }

                    if existing == nil {
                        let title = subscription.title.isEmpty ? feedURL : subscription.title
                        context.insert(Podcast(feedURL: feedURL, title: title))
                        added += 1
                    } else {
                        unavailable += 1
                    }
                }

                Persistence.save(context, operation: "Import subscriptions", pipeline: pipeline)
                importMessage = "Added \(added) subscription\(added == 1 ? "" : "s"), refreshed \(refreshed), unavailable \(unavailable)."
            } catch {
                importMessage = error.localizedDescription
            }
            showingImportResult = true
        }
    }

    private func refreshAdModelStatus() async {
        adModelAvailability = await AdModelStore.shared.availability()
        adModelConfiguration = try? await AdModelStore.shared.configuration()
        if let policy = try? await AdEnginePolicyStore.shared.load() {
            adEnginePolicyVersion = policy.policyVersion
        } else if let bundled = try? AdEnginePolicy.loadBundled() {
            // A malformed imported policy must not make Settings claim that
            // no engine policy exists. Detection uses the same bundled
            // fallback, so report the policy that will actually run.
            adEnginePolicyVersion = bundled.policyVersion
        } else {
            adEnginePolicyVersion = nil
        }
    }
}

private struct BackgroundStatusSnapshot {
    let refresh: String
    let processing: String

    static func load(defaults: UserDefaults = .standard) -> Self {
        Self(
            refresh: value(
                date: defaults.object(forKey: BackgroundRunHistory.refreshDateKey) as? Date,
                outcome: defaults.string(
                    forKey: BackgroundRunHistory.refreshOutcomeKey),
                count: defaults.integer(
                    forKey: BackgroundRunHistory.refreshCountKey),
                unit: "feed"),
            processing: value(
                date: defaults.object(
                    forKey: BackgroundRunHistory.processingDateKey) as? Date,
                outcome: defaults.string(
                    forKey: BackgroundRunHistory.processingOutcomeKey),
                count: defaults.integer(
                    forKey: BackgroundRunHistory.processingCountKey),
                unit: "episode"))
    }

    private static func value(date: Date?, outcome: String?, count: Int,
                              unit: String) -> String {
        guard let date else { return "Never" }
        let when = date.formatted(date: .abbreviated, time: .shortened)
        return "\(outcome ?? "Unknown") · \(count) \(unit)\(count == 1 ? "" : "s") · \(when)"
    }
}

struct PodcastSettingsListView: View {
    @Query(sort: \Podcast.title) private var podcasts: [Podcast]

    var body: some View {
        Group {
            if podcasts.isEmpty {
                ContentUnavailableView {
                    Label("No subscriptions", systemImage: "dot.radiowaves.left.and.right")
                } description: {
                    Text("Subscribe to a podcast to configure its episode automation.")
                }
            } else {
                List(podcasts) { podcast in
                    NavigationLink {
                        PodcastSettingsView(podcast: podcast)
                    } label: {
                        HStack(spacing: 12) {
                            Artwork(url: podcast.artworkURL, size: 44, corner: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(podcast.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(2)
                                if !podcast.author.isEmpty {
                                    Text(podcast.author)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Podcast settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private enum OPMLImportError: LocalizedError {
    case noSubscriptions

    var errorDescription: String? {
        "The selected file does not contain any podcast subscriptions."
    }
}

struct PodcastSettingsView: View {
    let podcast: Podcast
    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline

    private let preparationChoices = [0, 1, 3, 5, 10, 20]

    var body: some View {
        Form {
            Section {
                Toggle("Add new episodes to queue", isOn: Binding(
                    get: { podcast.queuesNewEpisodes },
                    set: { value in
                        podcast.autoQueueNewEpisodes = value
                        save()
                    }))
            } header: {
                Text("Queue")
            } footer: {
                Text("New episodes from this podcast will be added to the end of your queue when the feed refreshes.")
            }

            Section {
                Picker("Prepare latest episodes", selection: Binding(
                    get: { podcast.preparesLatestCount },
                    set: { value in
                        podcast.autoPrepareEpisodeCount = value == 0 ? nil : value
                        save()
                        EpisodeAutomation.applyPodcastRules(
                            to: podcast, newEpisodes: [], context: context,
                            app: app, pipeline: pipeline)
                    })) {
                    ForEach(preparationChoices, id: \.self) { count in
                        Text(count == 0 ? "Off" : "Latest \(count)")
                            .tag(count)
                    }
                }
            } header: {
                Text("Automatic preparation")
            } footer: {
                Text("Downloads and processes the newest episodes on this show. Preparation runs on the device and may use significant storage and battery.")
            }

            Section("Podcast") {
                LabeledContent("Episodes", value: "\(podcast.episodes.count)")
                LabeledContent("Feed URL", value: podcast.feedURL)
                    .lineLimit(2)
            }
        }
        .navigationTitle("Podcast settings")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func save() {
        Persistence.save(context, operation: "Save podcast settings", pipeline: pipeline)
    }
}
