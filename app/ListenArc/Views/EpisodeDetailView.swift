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
                if !chapters.isEmpty { chapterList }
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
            Artwork(url: episode.podcast?.artworkURL, size: 76, corner: 14)
            VStack(alignment: .leading, spacing: 4) {
                Text([episode.podcast?.title, episode.pubDate.formatted(.dateTime.month(.abbreviated).day())]
                    .compactMap { $0 }.joined(separator: " · "))
                    .eyebrow()
                Text(episode.title)
                    .font(.brandTitle(22))
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text(lengthLine)
                    .font(.meta(.footnote))
                    .foregroundStyle(Palette.secondary)
            }
        }
    }

    /// "38 min · 2 ads · 34 min without".
    private var lengthLine: String {
        var parts = [formatDurationShort(episode.duration)].filter { !$0.isEmpty }
        let ads = episode.activeAdSegments
        if !ads.isEmpty {
            parts.append("\(ads.count) ad\(ads.count == 1 ? "" : "s")")
            let skipped = ads.reduce(0.0) { $0 + max(0, $1.end - $1.start) }
            parts.append("\(formatDurationShort(max(0, episode.duration - skipped))) without")
        }
        return parts.joined(separator: " · ")
    }

    private var chapters: [Chapter] { episode.chapters.sorted { $0.start < $1.start } }

    private var chapterList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Chapters").eyebrow()
            VStack(spacing: 0) {
                ForEach(Array(chapters.enumerated()), id: \.offset) { index, chapter in
                    Button {
                        if !isCurrent, player.load(episode) { app.showingPlayer = true }
                        player.seek(to: chapter.start)
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(formatTime(chapter.start))
                                .font(.meta(.caption))
                                .foregroundStyle(Palette.secondary)
                                .frame(minWidth: 44, alignment: .leading)
                            Text(chapter.title)
                                .font(.subheadline)
                                .foregroundStyle(Palette.text)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Plays from this chapter")
                    if index < chapters.count - 1 { Divider().overlay(Palette.rule) }
                }
            }
            .padding(.horizontal, 14)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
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
            .buttonStyle(.pill)

            EpisodeQueueButton(episode: episode) { isQueued in
                Label(isQueued ? "Queued" : "Queue",
                      systemImage: isQueued ? "checkmark" : "text.append")
            }
            .buttonStyle(.pillSecondary)

            let manual = PlaylistStore.shared.manualPlaylists
            if !manual.isEmpty {
                Menu {
                    ForEach(manual) { playlist in
                        Button(playlist.name) { PlaylistStore.shared.add(episode, to: playlist.id) }
                            .disabled(playlist.episodeIDs.contains(episode.episodeID))
                    }
                } label: {
                    Label("Playlist", systemImage: "music.note.list")
                }
                .buttonStyle(.pillSecondary)
            }
            Spacer(minLength: 0)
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
                    .foregroundStyle(Palette.text)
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
