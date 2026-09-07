import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query(filter: #Predicate<Episode> { $0.addedToQueueAt != nil })
    private var queuedEpisodes: [Episode]
    // Query annotations directly instead of faulting every episode's
    // relationship. This keeps the export affordance live when an annotation
    // is added elsewhere while Settings remains mounted in the tab view.
    @Query private var annotations: [Annotation]
    @State private var exportURL: URL?
    @State private var showingShare = false
    @State private var exportSummary = ""
    @State private var showingOPMLImporter = false
    @State private var importingOPML = false
    @State private var importedCount = 0
    @State private var importTotal = 0
    @State private var importMessage = ""
    @State private var showingImportResult = false
    @State private var adModelAvailability: AdModelAvailability = .absent
    @State private var adModelConfiguration: AdModelConfig?
    @State private var adEnginePolicyVersion: String?
    @State private var episodeCount = 0
    @State private var downloadedCount = 0
    @State private var backgroundStatus = BackgroundStatusSnapshot.load()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Skip ads automatically", isOn: Binding(
                        get: { player.skipAdsEnabled },
                        set: { player.skipAdsEnabled = $0 }))
                    Toggle("Skip model-detected ads", isOn: Binding(
                        get: { app.skipModelBlocks },
                        set: { app.skipModelBlocks = $0 }))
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
                                    queuedEpisodes, app: app, pipeline: pipeline)
                            }
                        }
                    ))
                    Toggle("Only run background processing while charging",
                           isOn: Binding(
                            get: { app.prepareOnlyWhileCharging },
                            set: { app.prepareOnlyWhileCharging = $0 }))
                    Picker("Add new episodes", selection: Binding(
                        get: { app.addsToQueueTop },
                        set: { app.addsToQueueTop = $0 })) {
                        Text("To the top").tag(true)
                        Text("To the bottom").tag(false)
                    }
                    LabeledContent("Queued episodes", value: "\(queuedEpisodes.count)")
                } header: {
                    Text("Queue")
                } footer: {
                    Text("When automatic preparation is enabled, any episode added to the queue is downloaded, transcribed, and analyzed automatically. New episodes join the queue at the position chosen above; dragging a row still overrides it.")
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
                            showingOPMLImporter = true
                        } label: {
                            Label("Import OPML", systemImage: "square.and.arrow.down")
                        }
                    }
                } header: {
                    Text("Subscriptions")
                } footer: {
                    Text("Import subscriptions from another podcast app. ListenArc validates each feed and reports any unavailable subscriptions without adding empty shows.")
                }

                Section {
                    Picker("Remove played episodes", selection: Binding(
                        get: { app.playedRetention },
                        set: { app.playedRetention = $0 })) {
                        ForEach(PlayedRetention.allCases, id: \.self) { retention in
                            Text(retention.label).tag(retention)
                        }
                    }
                    LabeledContent("Episodes", value: "\(episodeCount)")
                    LabeledContent("Downloaded",
                                   value: "\(downloadedCount)")
                } header: { Text("Storage") } footer: {
                    Text("Played episodes stay at the bottom of your feed for this long. After that, their download and transcript are removed to free space. Your ad corrections are kept.")
                }

                Section("About") {
                    LabeledContent("Version", value: AppVersion.display)
                    LabeledContent("Commit", value: AppVersion.commit)
                    LabeledContent("Source", value: AppVersion.sourceHash)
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
                    .disabled(annotations.isEmpty)
                    LabeledContent(
                        "Annotated episodes", value: "\(annotatedEpisodeCount)")
                } header: {
                    Text("Developer")
                } footer: {
                    Text("Exports your ad corrections, detector predictions, and nearby transcript excerpts. Nothing is sent anywhere; the file is shared only when you choose to.")
                }
                DiagnosticSettingsSection()
            }
            .navigationTitle("Settings")
            .task {
                await refreshAdModelStatus()
                refreshStorageCounts()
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
                isPresented: $showingOPMLImporter,
                // The app now declares `org.opml.opml` itself, but a file
                // that reached the device before that declaration existed can
                // still resolve as plain XML or beneath public.data, so all
                // three stay listed.
                allowedContentTypes: [.opml, .xml, .data]
            ) { result in
                importOPML(result)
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
            let releaseGate: String
            if adModelConfiguration?.gatePassed == false {
                let criteria = adModelConfiguration?.failedCriteria.joined(separator: ", ") ?? ""
                releaseGate = criteria.isEmpty
                    ? " · release gate failed"
                    : " · release gate failed: \(criteria)"
            } else {
                releaseGate = ""
            }
            return "\(version) · \(calibration)\(policy)\(suffix)\(releaseGate)"
        case .failed(let reason):
            return "Failed: \(reason)"
        }
    }

    private var annotatedEpisodeCount: Int {
        Set(annotations.compactMap { $0.episode?.episodeID }).count
    }

    private func prepareExport() {
        let episodes = fetchEpisodes()
        let annotated = episodes.filter { !$0.annotations.isEmpty }
        do {
            let contents = try AnnotationExport.buildChecked(episodes: annotated)
            let count = annotated.reduce(0) { $0 + $1.annotations.count }
            exportSummary = "\(annotated.count) episodes · \(count) annotations"
            exportURL = try AnnotationExport.write(contents)
            showingShare = true
        } catch {
            exportURL = nil
            importMessage = "The annotation export failed. \(error.localizedDescription)"
            showingImportResult = true
        }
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
            do {
                let summary = try await OPMLImport.run(
                    OPMLImport.read(url), context: context, app: app,
                    pipeline: pipeline
                ) { completed, total in
                    importedCount = completed
                    importTotal = total
                }
                refreshStorageCounts()
                importMessage = summary.message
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

    private func fetchEpisodes() -> [Episode] {
        (try? context.fetch(FetchDescriptor<Episode>())) ?? []
    }

    private func refreshStorageCounts() {
        episodeCount = (try? context.fetchCount(FetchDescriptor<Episode>())) ?? 0
        let downloaded = FetchDescriptor<Episode>(predicate: #Predicate {
            $0.localFileName != nil
        })
        downloadedCount = (try? context.fetchCount(downloaded)) ?? 0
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
