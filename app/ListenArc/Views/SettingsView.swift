import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The settings people change, grouped by what they recognize. Detector and
/// model switches, diagnostics, and background history live in Advanced.
struct SettingsView: View {
    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @State private var episodeCount = 0
    @State private var downloadedCount = 0
    @AppStorage(WatchSync.keepsUpNextKey) private var watchKeepsUpNext = true
    @AppStorage(WatchSync.upNextCountKey) private var watchUpNextCount = 3

    var body: some View {
        Form {
            Section {
                Picker("Speed", selection: Binding(
                    get: { player.rate },
                    set: { player.rate = $0 })) {
                    ForEach([0.8, 1.0, 1.2, 1.5, 1.8, 2.0, 2.5, 3.0], id: \.self) {
                        Text(SpeedSheet.label($0)).tag($0)
                    }
                }
                Toggle("Skip ads", isOn: Binding(
                    get: { player.skipAdsEnabled },
                    set: { player.skipAdsEnabled = $0 }))
            } header: {
                Text("Playback")
            } footer: {
                Text("Skipped ads show on the timeline and in the transcript, and every skip can be undone.")
            }

            Section {
                Toggle("Prepare Up Next automatically", isOn: Binding(
                    get: { app.autoPrepareQueuedEpisodes },
                    set: { value in
                        app.autoPrepareQueuedEpisodes = value
                        if value {
                            PreparationScheduler.reconcile(
                                context: context, pipeline: pipeline, reason: "setting")
                        }
                    }))
                Toggle("Only in the background while charging", isOn: Binding(
                    get: { app.prepareOnlyWhileCharging },
                    set: {
                        app.prepareOnlyWhileCharging = $0
                        BackgroundWork.submitProcessingRequests()
                    }))
                Picker("New episodes join Up Next", selection: Binding(
                    get: { app.addsToQueueTop },
                    set: { app.addsToQueueTop = $0 })) {
                    Text("At the top").tag(true)
                    Text("At the bottom").tag(false)
                }
                NavigationLink {
                    PodcastSettingsListView()
                } label: {
                    Text("Show settings")
                }
            } header: {
                Text("Preparation")
            } footer: {
                Text("Episodes in Up Next are downloaded, transcribed, and given chapters with their ads found — while ListenArc is open, and in the background when iOS allows, usually while charging. Nothing is shown while it works.")
            }

            if WatchSync.shared.isAvailable {
                Section {
                    Toggle("Keep Up Next on Apple Watch", isOn: Binding(
                        get: { watchKeepsUpNext },
                        set: {
                            watchKeepsUpNext = $0
                            WatchSync.shared.sync()
                        }))
                    if watchKeepsUpNext {
                        Picker("Episodes", selection: Binding(
                            get: { watchUpNextCount },
                            set: {
                                watchUpNextCount = $0
                                WatchSync.shared.sync()
                            })) {
                            ForEach([1, 3, 5, 10], id: \.self) { Text("\($0)").tag($0) }
                        }
                    }
                    LabeledContent("On your watch",
                                   value: "\(WatchSync.shared.onWatch.count) episode\(WatchSync.shared.onWatch.count == 1 ? "" : "s")")
                } header: {
                    Text("Apple Watch")
                } footer: {
                    Text("The first ready episodes in Up Next are copied to your watch with their ads, so they play offline and skip the same ads. They leave the watch when they leave Up Next.")
                }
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
                LabeledContent("Downloaded", value: "\(downloadedCount)")
            } header: {
                Text("Storage")
            } footer: {
                Text("Played episodes stay in Latest for this long. After that, their audio and transcript are removed to free space. Your ad corrections are kept.")
            }

            Section("Appearance") {
                NavigationLink {
                    AppIconPicker()
                } label: {
                    Text("App icon")
                }
            }

            Section {
                OPMLImportButton(title: "Import from another app")
            } header: {
                Text("Subscriptions")
            } footer: {
                Text("Bring your shows from another podcast app with its OPML export. Each feed is checked before it is added.")
            }

            Section("About") {
                LabeledContent("Version", value: AppVersion.display)
                LabeledContent("Commit") {
                    Text(AppVersion.commit).font(.meta(.footnote))
                }
                NavigationLink {
                    AcknowledgementsView()
                } label: {
                    Text("Acknowledgements")
                }
            }

            Section {
                NavigationLink {
                    AdvancedSettingsView()
                } label: {
                    Text("Advanced")
                }
            } footer: {
                Text("Ad detection models, diagnostics, and background history.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .navigationTitle("Settings")
        .task { refreshStorageCounts() }
    }

    private func refreshStorageCounts() {
        episodeCount = (try? context.fetchCount(FetchDescriptor<Episode>())) ?? 0
        let downloaded = FetchDescriptor<Episode>(predicate: #Predicate {
            $0.localFileName != nil
        })
        downloadedCount = (try? context.fetchCount(downloaded)) ?? 0
    }
}

/// Detector and model switches, diagnostics, background history, and the
/// annotation export.
struct AdvancedSettingsView: View {
    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    // Query annotations directly instead of faulting every episode's
    // relationship, so the export stays current while this screen is open.
    @Query private var annotations: [Annotation]
    @State private var exportURL: URL?
    @State private var showingShare = false
    @State private var exportSummary = ""
    @State private var message = ""
    @State private var showingMessage = false
    @State private var adModelAvailability: AdModelAvailability = .absent
    @State private var adModelConfiguration: AdModelConfig?
    @State private var adEnginePolicyVersion: String?
    @State private var lastReadiness = PreparationScheduler.lastReadiness()
    @AppStorage(AppDefaults.prepareWhilePlayingKey) private var prepareWhilePlaying = false

    var body: some View {
        Form {
            Section {
                Toggle("Skip ads found only by the model", isOn: Binding(
                    get: { app.skipModelBlocks },
                    set: { app.skipModelBlocks = $0 }))
                Toggle("Run the ad model on the Neural Engine", isOn: Binding(
                    get: { app.adModelUsesNeuralEngine },
                    set: { app.adModelUsesNeuralEngine = $0 }))
                LabeledContent("Detector") { Text(AdDetector.version).font(.meta(.footnote)) }
                LabeledContent("Ad model") {
                    Text(adModelStatus).font(.meta(.footnote)).multilineTextAlignment(.trailing)
                }
            } header: {
                Text("Ad detection")
            } footer: {
                Text("Takes effect when an episode is prepared or its ads are found again.")
            }

            Section {
                NavigationLink("Background history") { BackgroundHistoryView() }
                LabeledContent("Ready at last open", value: readinessText)
                Toggle("Prepare next episode while playing", isOn: $prepareWhilePlaying)
                    .onChange(of: prepareWhilePlaying) { _, _ in
                        PreparationScheduler.updatePlaybackWindow()
                    }
            } header: {
                Text("Background")
            } footer: {
                Text("Background history lists the last 20 windows iOS gave ListenArc and what each achieved. Preparing while playing is an experiment: while audio plays in the background it prepares the next episode in Up Next, at a battery cost.")
            }

            Section {
                Button {
                    prepareExport()
                } label: {
                    Label("Export ad corrections", systemImage: "square.and.arrow.up")
                }
                .disabled(annotations.isEmpty)
                LabeledContent("Episodes with corrections", value: "\(annotatedEpisodeCount)")
            } header: {
                Text("Your corrections")
            } footer: {
                Text("Exports your ad corrections, detector predictions, and nearby transcript excerpts. Nothing is sent anywhere; the file is shared only when you choose to.")
            }

            DiagnosticSettingsSection()
        }
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await refreshAdModelStatus()
            lastReadiness = PreparationScheduler.lastReadiness()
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
        .alert("Export", isPresented: $showingMessage) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message)
        }
    }

    private var readinessText: String {
        guard let lastReadiness else { return "Not measured yet" }
        let when = lastReadiness.date.formatted(date: .abbreviated, time: .shortened)
        return "\(lastReadiness.ready) of \(lastReadiness.total) · \(when)"
    }

    private var annotatedEpisodeCount: Int {
        Set(annotations.compactMap { $0.episode?.episodeID }).count
    }

    private var adModelStatus: String {
        switch adModelAvailability {
        case .absent:
            return "Missing from app"
        case .ready(let version, let experimental):
            let calibration = adModelConfiguration?.calibration == nil ? "uncalibrated" : "calibrated"
            let policy = adEnginePolicyVersion.map { " · policy \($0)" } ?? ""
            let suffix = experimental ? " · experimental" : ""
            var gate = ""
            if adModelConfiguration?.gatePassed == false {
                let criteria = adModelConfiguration?.failedCriteria.joined(separator: ", ") ?? ""
                gate = criteria.isEmpty ? " · release gate failed" : " · release gate failed: \(criteria)"
            }
            return "\(version) · \(calibration)\(policy)\(suffix)\(gate)"
        case .failed(let reason):
            return "Failed: \(reason)"
        }
    }

    private func prepareExport() {
        let episodes = (try? context.fetch(FetchDescriptor<Episode>())) ?? []
        let annotated = episodes.filter { !$0.annotations.isEmpty }
        do {
            let contents = try AnnotationExport.buildChecked(episodes: annotated)
            let count = annotated.reduce(0) { $0 + $1.annotations.count }
            exportSummary = "\(annotated.count) episodes · \(count) corrections"
            exportURL = try AnnotationExport.write(contents)
            showingShare = true
        } catch {
            exportURL = nil
            message = "The export failed. \(error.localizedDescription)"
            showingMessage = true
        }
    }

    private func refreshAdModelStatus() async {
        adModelAvailability = await AdModelStore.shared.availability()
        adModelConfiguration = try? await AdModelStore.shared.configuration()
        if let policy = try? await AdEnginePolicyStore.shared.load() {
            adEnginePolicyVersion = policy.policyVersion
        } else if let bundled = try? AdEnginePolicy.loadBundled() {
            // Detection uses the same bundled fallback, so report the policy
            // that will actually run.
            adEnginePolicyVersion = bundled.policyVersion
        } else {
            adEnginePolicyVersion = nil
        }
    }
}

/// The app icon: the arc on ink, on paper, on highlighter, or the original.
struct AppIconPicker: View {
    @State private var current = UIApplication.shared.alternateIconName

    private struct Option: Identifiable {
        let name: String?
        let title: String
        let preview: String
        var id: String { title }
    }

    private let options = [
        Option(name: nil, title: "Arc", preview: "IconPreviewDefault"),
        Option(name: "AppIconPaper", title: "Paper", preview: "IconPreviewPaper"),
        Option(name: "AppIconHighlighter", title: "Highlighter", preview: "IconPreviewHighlighter"),
        Option(name: "AppIconClassic", title: "Classic", preview: "IconPreviewClassic"),
    ]

    var body: some View {
        List(options) { option in
            Button {
                Task {
                    try? await UIApplication.shared.setAlternateIconName(option.name)
                    current = UIApplication.shared.alternateIconName
                }
            } label: {
                HStack(spacing: 16) {
                    Image(option.preview)
                        .resizable()
                        .frame(width: 60, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 13.4, style: .continuous))
                        .accessibilityHidden(true)
                    Text(option.title)
                        .foregroundStyle(Palette.text)
                    Spacer()
                    if current == option.name {
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                            .foregroundStyle(Palette.tint)
                            .accessibilityLabel("Selected")
                    }
                }
            }
            .disabled(!UIApplication.shared.supportsAlternateIcons)
        }
        .navigationTitle("App icon")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Licenses for what ships inside the app.
struct AcknowledgementsView: View {
    private var literataLicense: String {
        Bundle.main.url(forResource: "Literata-OFL", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            ?? "SIL Open Font License, Version 1.1"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Literata")
                    .font(.brandTitle(22))
                    .foregroundStyle(Palette.text)
                Text("ListenArc's titles and transcripts are set in Literata, by the Literata Project Authors, used under the SIL Open Font License.")
                    .font(.subheadline)
                    .foregroundStyle(Palette.secondary)
                Text(literataLicense)
                    .font(.meta(.caption2))
                    .foregroundStyle(Palette.secondary)
                    .textSelection(.enabled)
            }
            .padding(20)
        }
        .background(Palette.ground)
        .navigationTitle("Acknowledgements")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The last windows of runtime iOS gave the app and what each achieved.
private struct BackgroundHistoryView: View {
    @State private var records = BackgroundRunHistory.load()

    var body: some View {
        List {
            if records.isEmpty {
                Text("No background windows recorded yet.")
                    .foregroundStyle(Palette.secondary)
            }
            ForEach(records) { record in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(Self.label(record.kind)).font(.subheadline.weight(.semibold))
                        Spacer()
                        Text(record.startedAt.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption)
                            .foregroundStyle(Palette.secondary)
                    }
                    Text("\(record.outcome) · \(Int(record.seconds.rounded())) s · CPU \(Int(record.cpuSeconds.rounded())) s · \(record.onPower ? "on power" : "on battery")")
                        .font(.meta(.caption))
                        .foregroundStyle(Palette.secondary)
                    Text("\(record.stagesCompleted) stages · \(record.chaptersCompleted) chapter runs · \(record.episodesAdvanced) episodes advanced")
                        .font(.meta(.caption))
                        .foregroundStyle(Palette.secondary)
                }
            }
        }
        .navigationTitle("Background history")
        .refreshable { records = BackgroundRunHistory.load() }
    }

    private static func label(_ kind: String) -> String {
        switch PreparationWindow(rawValue: kind) {
        case .leavingGrace?: "Leaving the app"
        case .processingOnPower?: "Processing on power"
        case .processingOnBattery?: "Processing on battery"
        case .refresh?: "Feed refresh"
        case .downloadDelivery?: "Download delivery"
        case .playback?: "While playing"
        default: kind
        }
    }
}
