import SwiftUI
import SwiftData

struct QueueView: View {
    @Environment(\.modelContext) private var context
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
                            try? context.save()
                        }
                        .onMove { _, _ in }
                    }
                    .listStyle(.plain)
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

    private var live: PipelineProgress? { pipeline.progress(for: episode.guid) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Artwork(url: episode.podcast?.artworkURL, size: 44, corner: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(episode.title).font(.subheadline).lineLimit(2)
                    Text(episode.podcast?.title ?? "")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    player.load(episode)
                    app.showingPlayer = true
                } label: { Image(systemName: "play.circle") }
                    .buttonStyle(.plain)
            }
            if episode.processing != .ready {
                PipelineStepsView(progress: live ?? Pipeline.forecast(for: episode),
                                  compact: true)
                if !(live?.isWorking ?? false) {
                    Button("Prepare now") { pipeline.process(episode) }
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
    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Query private var episodes: [Episode]
    @State private var exportURL: URL?
    @State private var showingShare = false
    @State private var exportSummary = ""

    private var annotated: [Episode] { episodes.filter { !$0.annotations.isEmpty } }

    var body: some View {
        NavigationStack {
            Form {
                Section("Ad skipping") {
                    Toggle("Skip ads automatically", isOn: Binding(
                        get: { player.skipAdsEnabled },
                        set: { player.skipAdsEnabled = $0 }))
                    LabeledContent("Detector", value: AdDetector.version)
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
                    Button {
                        prepareExport()
                    } label: {
                        Label("Export annotation data", systemImage: "square.and.arrow.up")
                    }
                    .disabled(annotated.isEmpty)
                    LabeledContent("Annotated episodes", value: "\(annotated.count)")
                } header: {
                    Text("Training data")
                } footer: {
                    Text("Exports your ad corrections along with every detector prediction for those episodes, plus transcript excerpts around each one. Nothing is sent anywhere — the file is shared only when you choose to.")
                }

                Section {
                    Button {
                        SampleData.install(into: context)
                    } label: {
                        Label("Load sample episode", systemImage: "text.badge.checkmark")
                    }
                } header: {
                    Text("Developer")
                } footer: {
                    Text("Adds a real benchmark transcript and runs the shipping detector over it. Useful in the Simulator, which ships no on-device speech models.")
                }

                Section {
                    LabeledContent("Episodes", value: "\(episodes.count)")
                    LabeledContent("Downloaded",
                                   value: "\(episodes.filter(\.isDownloaded).count)")
                } header: { Text("Storage") }
            }
            .navigationTitle("Settings")
            .sheet(isPresented: $showingShare) {
                if let exportURL {
                    ShareLink(item: exportURL) {
                        Label("Share \(exportSummary)", systemImage: "square.and.arrow.up")
                    }
                    .padding()
                    .presentationDetents([.height(180)])
                }
            }
        }
    }

    private func prepareExport() {
        let contents = AnnotationExport.build(episodes: annotated)
        let count = annotated.reduce(0) { $0 + $1.annotations.count }
        exportSummary = "\(annotated.count) episodes · \(count) annotations"
        exportURL = AnnotationExport.write(contents)
        showingShare = exportURL != nil
    }
}
