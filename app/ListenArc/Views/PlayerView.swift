import SwiftUI
import SwiftData

struct MiniPlayer: View {
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app

    var body: some View {
        if let episode = player.current {
            HStack(spacing: 10) {
                Button { app.showingPlayer = true } label: {
                    HStack(spacing: 10) {
                        Artwork(url: episode.podcast?.artworkURL, size: 30, corner: 6)
                        Text(episode.title)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button { player.toggle() } label: {
                    Image(systemName: player.playbackRequested ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.playbackRequested ? "Pause" : "Play")
            }
            .padding(.horizontal, 12)
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { value in
                        let vertical = value.translation.height
                        let horizontal = abs(value.translation.width)
                        guard vertical > 56, vertical > horizontal else { return }
                        app.showingPlayer = false
                        player.stop()
                    }
            )
        }
    }
}

struct PlayerView: View {
    @Environment(PlayerService.self) private var player
    @Environment(Pipeline.self) private var pipeline
    @Environment(\.dismiss) private var dismiss
    @State private var sortedChapters: [Chapter] = []
    @State private var currentChapter: Chapter?
    @State private var chapterRevision = 0

    private var episode: Episode? { player.current }
    private var chapterKey: String {
        "\(episode?.episodeID ?? ""):\(episode?.chapters.count ?? 0)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    Artwork(url: episode?.podcast?.artworkURL, size: 260, corner: 18)
                        .shadow(radius: 18, y: 8)
                        .padding(.top, 12)

                    VStack(spacing: 6) {
                        Text(episode?.title ?? "")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                        Text(episode?.podcast?.title ?? "")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal)

                    PlaybackScrubber(episode: episode, chapterRevision: chapterRevision) { time in
                        // Assign only on a real change: this fires at 4 Hz, and
                        // an unconditional write would rebuild the whole player
                        // body — exactly what isolating the scrubber prevents.
                        let next = chapter(at: time)
                        if next !== currentChapter { currentChapter = next }
                    }

                    if let episode, let chapter = currentChapter {
                        NavigationLink {
                            TranscriptView(episode: episode)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "text.quote")
                                Text(chapter.title)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.forward")
                                    .font(.caption2)
                            }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }

                    controls

                    if player.isBuffering {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Buffering…")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if let playbackError = player.playbackError {
                        VStack(spacing: 8) {
                            Text(playbackError)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .multilineTextAlignment(.center)
                            Button("Try again") { player.play() }
                                .buttonStyle(.bordered)
                        }
                    }

                    speedRow

                    if let episode {
                        statusBlock(for: episode)
                        navigationRows(for: episode)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "chevron.down") }
                        .accessibilityLabel("Dismiss player")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let episode {
                        NavigationLink {
                            AnnotationView(episode: episode)
                        } label: { Image(systemName: "scissors") }
                        .accessibilityLabel("Ads and transcript")
                        NavigationLink {
                            TranscriptView(episode: episode)
                        } label: { Image(systemName: "text.quote") }
                        .accessibilityLabel("Transcript and chapters")
                    }
                }
            }
            .overlay(alignment: .bottom) { skipToast }
        }
        .task(id: chapterKey) {
            sortedChapters = episode?.chapters.sorted { $0.start < $1.start } ?? []
            chapterRevision += 1
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeChaptersDidChange)) { note in
                guard note.object as? String == episode?.episodeID else { return }
                sortedChapters = episode?.chapters.sorted { $0.start < $1.start } ?? []
                chapterRevision += 1
            }
    }

    @ViewBuilder
    private func statusBlock(for episode: Episode) -> some View {
        let live = pipeline.progress(for: episode.episodeID)
        let progress = live?.value ?? Pipeline.forecast(for: episode)

        VStack(alignment: .leading, spacing: 10) {
            if episode.processing != .ready {
                PipelineStepsView(progress: progress)
                if progress.failure != nil {
                    PipelineInlineStatus(progress: progress)
                }
                PrepareEpisodeButton(episode: episode) {
                        Label("Prepare now", systemImage: "wand.and.sparkles")
                }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.bordered)
            } else {
                Text("Ready · \(episode.activeAdSegments.count) ads · \(episode.chapters.count) chapters · \(episode.isDownloaded ? "Downloaded" : "Streaming")")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity, alignment: .leading)
                if progress.failure != nil {
                    PipelineInlineStatus(progress: progress)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func navigationRows(for episode: Episode) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationLink {
                TranscriptView(episode: episode)
            } label: {
                Label("Transcript & chapters", systemImage: "text.quote")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            NavigationLink {
                AnnotationView(episode: episode)
            } label: {
                Label("Ads and transcript", systemImage: "scissors")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            NavigationLink {
                EpisodeDetailView(episode: episode)
            } label: {
                Label("Episode details", systemImage: "info.circle")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.subheadline)
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var controls: some View {
        HStack(spacing: 36) {
            Button { player.skip(-15) } label: {
                Image(systemName: "gobackward.15").font(.title2)
            }
            .accessibilityLabel("Go back 15 seconds")
            Button { player.toggle() } label: {
                Image(systemName: player.playbackRequested ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 64))
            }
            .accessibilityLabel(player.playbackRequested ? "Pause" : "Play")
            Button { player.skip(30) } label: {
                Image(systemName: "goforward.30").font(.title2)
            }
            .accessibilityLabel("Go forward 30 seconds")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
    }

    private var speedRow: some View {
        HStack(spacing: 14) {
            Image(systemName: "speedometer").foregroundStyle(.secondary)
            ForEach([1.0, 1.25, 1.5, 2.0], id: \.self) { rate in
                Button {
                    player.rate = rate
                } label: {
                    Text(rate == floor(rate) ? "\(Int(rate))×" : String(format: "%.2g×", rate))
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: 34)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(abs(player.rate - rate) < 0.01 ? .accentColor : .secondary)
            }
        }
    }

    private func chapter(at time: Double) -> Chapter? {
        guard !sortedChapters.isEmpty else { return nil }
        var lower = 0
        var upper = sortedChapters.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if sortedChapters[middle].start <= time {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return sortedChapters[max(0, lower - 1)]
    }

    @ViewBuilder private var skipToast: some View {
        if let skip = player.lastSkip {
            HStack(spacing: 12) {
                Image(systemName: "scissors").font(.caption)
                Text("Skipped \(Int(skip.duration.rounded()))s of ads")
                    .font(.caption.weight(.medium))
                Button("Undo") { player.undoLastSkip() }
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .shadow(radius: 8, y: 3)
            .padding(.bottom, 20)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .animation(.spring(duration: 0.3), value: player.lastSkip)
        }
    }
}

/// This is the only player-screen subtree that observes the 0.25 s playhead.
/// Keeping the time-dependent layer here prevents artwork, controls, and the
/// status block from rebuilding with every tick.
private struct PlaybackScrubber: View {
    let episode: Episode?
    let chapterRevision: Int
    let onTimeChange: (Double) -> Void

    @Environment(PlayerService.self) private var player
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var timelineWidth: CGFloat = 1

    private var duration: Double {
        max(player.duration, episode?.duration ?? 0)
    }
    private var displayedTime: Double {
        scrubbing ? scrubValue : player.time
    }

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                AdTimeline(episode: episode, duration: duration)
                AdTimelinePlayhead(time: displayedTime, duration: duration)
            }
            .frame(height: 26)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let total = max(duration, 1)
                        scrubbing = true
                        scrubValue = max(0, min(total,
                            total * value.location.x / max(1, timelineWidth)))
                    }
                    .onEnded { _ in
                        player.seek(to: scrubValue)
                        scrubbing = false
                    }
            )
            .background {
                GeometryReader { geometry in
                    Color.clear
                        .onAppear { timelineWidth = geometry.size.width }
                        .onChange(of: geometry.size.width) { _, width in
                            timelineWidth = width
                        }
                }
            }

            HStack {
                Text(formatTime(displayedTime))
                Spacer()
                Text(formatTime(duration))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .onAppear { onTimeChange(player.time) }
        .task(id: chapterRevision) { onTimeChange(player.time) }
        .onChange(of: player.time) { _, time in
            onTimeChange(time)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(formatTime(displayedTime)) of \(formatTime(duration))")
        .accessibilityAdjustableAction { direction in
            let step = max(15, duration / 100)
            switch direction {
            case .increment: player.seek(to: displayedTime + step)
            case .decrement: player.seek(to: displayedTime - step)
            @unknown default: break
            }
        }
    }
}

/// The static scrubber layer. Seeing where the ads are is most of what makes
/// the feature trustworthy, and this layer does not observe the playhead.
private struct AdTimeline: View {
    let episode: Episode?
    let duration: Double

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let total = max(duration, 1)
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary).frame(height: 6)

                if let episode {
                    ForEach(episode.adSegments.filter { $0.override != .notAnAd }
                        .sorted { $0.start < $1.start }) { segment in
                        let x = w * segment.start / total
                        let width = max(2, w * segment.duration / total)
                        Capsule()
                            .fill(segment.source == .model
                                  ? AnyShapeStyle(Color.secondary.opacity(0.45))
                                  : AnyShapeStyle(Color.orange.opacity(0.85)))
                            .frame(width: width, height: 6)
                            .offset(x: x)
                    }
                }

            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
    }
}

private struct AdTimelinePlayhead: View {
    let time: Double
    let duration: Double

    var body: some View {
        GeometryReader { geometry in
            let total = max(duration, 1)
            let position = max(0, geometry.size.width * min(time, total) / total)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.tint)
                    .frame(width: position, height: 6)
                    .allowsHitTesting(false)
                Circle()
                    .fill(.tint)
                    .frame(width: 14, height: 14)
                    .offset(x: position - 7)
                    .shadow(radius: 2)
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
    }
}
