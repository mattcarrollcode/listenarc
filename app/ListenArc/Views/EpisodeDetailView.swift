import SwiftUI

struct EpisodeDetailView: View {
    let episode: Episode
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var confirmingTranscription = false
    @State private var confirmingDownload = false
    @State private var showingSteps = true

    private var isReprocessing: Bool { pipeline.isRunning(episode.episodeID) }
    private var isCurrent: Bool { player.current?.episodeID == episode.episodeID }
    private var transcriptionEstimate: String {
        Estimates.format(Estimates.transcriptionSeconds(audioDuration: episode.duration))
            ?? "a few minutes"
    }
    private var playbackWarning: String {
        isCurrent ? " This will stop playback." : ""
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                actions
                readinessCard
                transcriptLink
                WatchSendRow(episode: episode)
                if !episode.subtitle.isEmpty { notes }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .background(Palette.ground)
        .navigationTitle(episode.podcast?.title ?? "Episode")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        pipeline.reprocess(episode, from: .adDetection)
                    } label: {
                        Label("Find ads again", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button {
                        confirmingTranscription = true
                    } label: {
                        Label("Transcribe again…", systemImage: "waveform")
                    }
                    if episode.isDownloaded {
                        Button {
                            confirmingDownload = true
                        } label: {
                            Label("Download again…", systemImage: "arrow.down.circle")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .disabled(isReprocessing)
                .accessibilityLabel("Reprocess")
            }
        }
        .confirmationDialog(
            "Transcribe this episode again?",
            isPresented: $confirmingTranscription,
            titleVisibility: .visible
        ) {
            Button("Transcribe again", role: .destructive) { startReprocess(.transcription) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The transcript, ads, and chapters will be rebuilt. Your ad corrections are kept. It takes about \(transcriptionEstimate).\(playbackWarning)")
        }
        .confirmationDialog(
            "Download the audio again?",
            isPresented: $confirmingDownload,
            titleVisibility: .visible
        ) {
            Button("Download again", role: .destructive) { startReprocess(.download) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The audio and everything built from it are removed, then rebuilt. Your ad corrections are kept.\(playbackWarning)")
        }
    }

    private var header: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
        return layout {
            Artwork(url: episode.podcast?.artworkURL, size: 92, corner: 16)
            VStack(alignment: .leading, spacing: 6) {
                if let show = episode.podcast?.title {
                    Text(show).eyebrow()
                }
                Text(episode.title)
                    .font(.brandTitle(23))
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text(dateAndLength)
                    .font(.meta(.footnote))
                    .foregroundStyle(Palette.secondary)
            }
        }
    }

    private var dateAndLength: String {
        let date = episode.pubDate.formatted(.dateTime.year().month(.abbreviated).day())
        let length = formatDurationShort(episode.duration)
        return length.isEmpty ? date : "\(date) · \(length)"
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button {
                if isCurrent {
                    player.toggle()
                } else if player.load(episode) {
                    app.showingPlayer = true
                }
            } label: {
                Label(playTitle, systemImage: isCurrent && player.playbackRequested
                      ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.brandFilled)

            EpisodeQueueButton(episode: episode) { isQueued in
                Label(isQueued ? "In Up Next" : "Up Next",
                      systemImage: isQueued ? "checkmark" : "text.append")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.glass)
        }
    }

    private var playTitle: String {
        if isCurrent { return player.playbackRequested ? "Pause" : "Play" }
        if episode.playPosition > 30, !episode.isCompleted { return "Resume" }
        return "Play"
    }

    private var readinessCard: some View {
        let progress = pipeline.preparationProgress(for: episode)
        let readiness = Readiness.of(episode, progress: progress)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ReadyRing(readiness: readiness, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(readinessTitle(readiness))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.text)
                    Text(EpisodeMetaLine.text(episode: episode, readiness: readiness,
                                              progress: progress))
                        .font(.meta(.caption))
                        .foregroundStyle(readiness == .needsRetry ? Palette.attention
                                                                  : Palette.secondary)
                }
                Spacer(minLength: 0)
                if readiness != .ready {
                    PrepareEpisodeButton(episode: episode) {
                        Text(readiness == .needsRetry ? "Retry" : "Prepare")
                    }
                    .buttonStyle(.brandFilledSmall)
                }
            }
            if episode.processing == .ready,
               episode.analysisDegradation != nil || episode.analysisModelVersion == "model-none" {
                Text("Ads were found with the transcript alone. Find ads again from ⋯ to retry the full pass.")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
            }
            if (episode.preparationRetryNotBefore ?? .distantPast) > .now {
                Notice(message: "Waiting for Apple's speech models. Preparation retries on its own; Prepare retries now.",
                       systemImage: "arrow.down.circle")
            }
            if let failure = progress.failure, readiness != .ready {
                Text(failure)
                    .font(.footnote)
                    .foregroundStyle(Palette.attention)
            }
            if readiness != .notPrepared {
                DisclosureGroup("Steps", isExpanded: $showingSteps) {
                    PipelineStepsView(progress: progress)
                        .padding(.top, 8)
                    if progress.chapters.phase == .failed || progress.chapters.phase == .skipped {
                        ChapterStatusRow(episode: episode)
                    }
                }
                .font(.footnote.weight(.semibold))
                .tint(Palette.secondary)
            }
        }
        .padding(16)
        .background(Palette.surface,
                    in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
            .strokeBorder(Palette.rule.opacity(0.7)))
    }

    private func readinessTitle(_ readiness: Readiness) -> String {
        switch readiness {
        case .ready:
            return episode.isDownloaded ? "Ready · downloaded" : "Ready · streaming"
        case .preparing(_, let paused):
            return paused ? "Paused — continues while charging or when you open ListenArc"
                          : "Preparing"
        case .queued:
            return "Waiting to prepare"
        case .notPrepared:
            return "Not prepared — ads won’t be skipped yet"
        case .needsRetry:
            return "Couldn’t prepare"
        }
    }

    private var transcriptLink: some View {
        NavigationLink {
            TranscriptView(episode: episode)
        } label: {
            HStack(spacing: 14) {
                Image("GlyphTranscript")
                    .renderingMode(.template)
                    .foregroundStyle(Palette.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Transcript")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.text)
                    Text("Read along, see each ad, mark one we missed")
                        .font(.footnote)
                        .foregroundStyle(Palette.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Palette.hatch)
            }
            .padding(16)
            .background(Palette.surface,
                        in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                .strokeBorder(Palette.rule.opacity(0.7)))
        }
        .buttonStyle(.plain)
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Show notes").eyebrow()
            Text(episode.subtitle)
                .font(.reading(17))
                .foregroundStyle(Palette.text)
                .lineSpacing(3)
                .textSelection(.enabled)
        }
    }

    private func startReprocess(_ stage: ReprocessStage) {
        if stage != .adDetection, isCurrent {
            player.stop()
        }
        pipeline.reprocess(episode, from: stage)
    }
}
