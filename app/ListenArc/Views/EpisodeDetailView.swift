import SwiftUI

struct EpisodeDetailView: View {
    let episode: Episode
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @State private var showingTranscriptionConfirmation = false
    @State private var showingDownloadConfirmation = false

    private var live: EpisodeProgress? { pipeline.progress(for: episode.episodeID) }
    private var isQueued: Bool { episode.addedToQueueAt != nil }
    private var isReprocessing: Bool { pipeline.isRunning(episode.episodeID) }
    private var transcriptionEstimate: String {
        Estimates.format(Estimates.transcriptionSeconds(audioDuration: episode.duration))
            ?? "a few minutes"
    }
    private var playbackWarning: String {
        player.current?.episodeID == episode.episodeID ? " This will stop playback." : ""
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(episode.title).font(.headline)
                    Text(episode.pubDate, format: .dateTime.year().month().day())
                        .font(.caption).foregroundStyle(.secondary)
                    if !episode.subtitle.isEmpty {
                        Text(episode.subtitle).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                if episode.processing == .ready {
                    if episode.analysisDegradation != nil || episode.analysisModelVersion == "model-none" {
                        Text("Playable · limited ad detection. Re-run ad detection to retry full analysis.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let outcome = episode.chapterOutcome, outcome != "complete" {
                        Text("Chapters: \(outcome.replacingOccurrences(of: "_", with: " "))")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Retry chapters") {
                            Task { await pipeline.generateChaptersIfNeeded(episode, retry: true) }
                        }
                    }
                    Text("Ready · \(episode.activeAdSegments.count) ads · \(episode.chapters.count) chapters · \(episode.isDownloaded ? "Downloaded" : "Streaming")")
                        .font(.subheadline.weight(.medium))
                } else {
                    if (episode.preparationRetryNotBefore ?? .distantPast) > .now {
                        Text("Waiting for speech assets. Automatic preparation will retry later; Prepare retries now.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    let progress = live?.value ?? Pipeline.forecast(for: episode)
                    PipelineStepsView(progress: progress)
                        .padding(.vertical, 4)
                    if progress.failure != nil {
                        PipelineInlineStatus(progress: progress)
                    }
                    PrepareEpisodeButton(episode: episode) {
                        Label("Prepare episode", systemImage: "wand.and.sparkles")
                    }
                }
            } header: {
                Text("Preparation")
            } footer: {
                if episode.processing != .ready {
                    Text("Each episode is downloaded, transcribed on device, then scanned for ads. Times before a step starts are estimates.")
                }
            }

            Section {
                Button {
                    if player.load(episode) { app.showingPlayer = true }
                } label: { Label("Play", systemImage: "play.fill") }

                EpisodeQueueButton(episode: episode) { isQueued in
                    Label(isQueued ? "Remove from queue" : "Add to queue",
                          systemImage: isQueued ? "minus.circle" : "text.append")
                }

                NavigationLink {
                    AnnotationView(episode: episode)
                } label: { Label("Ads and transcript", systemImage: "scissors") }

                NavigationLink {
                    TranscriptView(episode: episode)
                } label: { Label("Transcript & chapters", systemImage: "text.quote") }
            }

            Section {
                Button {
                    pipeline.reprocess(episode, from: .adDetection)
                } label: {
                    Label("Re-run ad detection", systemImage: "arrow.triangle.2.circlepath")
                }

                Button {
                    showingTranscriptionConfirmation = true
                } label: {
                    Label("Re-transcribe episode",
                          systemImage: "waveform.badge.magnifyingglass")
                }

                if episode.isDownloaded {
                    Button {
                        showingDownloadConfirmation = true
                    } label: {
                        Label("Re-download audio", systemImage: "arrow.down.circle")
                    }
                }
            } header: {
                Text("Reprocess")
            } footer: {
                Text("Your ad corrections are kept.")
            }
            .disabled(isReprocessing)
        }
        .navigationTitle("Episode")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Re-transcribe episode?",
            isPresented: $showingTranscriptionConfirmation,
            titleVisibility: .visible
        ) {
            Button("Re-transcribe", role: .destructive) {
                startReprocess(.transcription)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The transcript, ad detections, and chapters will be rebuilt. It takes about \(transcriptionEstimate).\(playbackWarning)")
        }
        .confirmationDialog(
            "Re-download audio?",
            isPresented: $showingDownloadConfirmation,
            titleVisibility: .visible
        ) {
            Button("Re-download", role: .destructive) {
                startReprocess(.download)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The downloaded audio and derived transcript data will be removed, then rebuilt.\(playbackWarning)")
        }
    }

    private func startReprocess(_ stage: ReprocessStage) {
        if stage != .adDetection, player.current?.episodeID == episode.episodeID {
            player.stop()
        }
        pipeline.reprocess(episode, from: stage)
    }
}
