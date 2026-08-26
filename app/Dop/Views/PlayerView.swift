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
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                }
                .buttonStyle(.plain)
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
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0

    private var episode: Episode? { player.current }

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

                    scrubber

                    if let episode, let chapter = currentChapter(for: episode) {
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
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if let episode {
                        NavigationLink {
                            AnnotationView(episode: episode)
                        } label: { Image(systemName: "scissors") }
                        NavigationLink {
                            TranscriptView(episode: episode)
                        } label: { Image(systemName: "text.quote") }
                    }
                }
            }
            .overlay(alignment: .bottom) { skipToast }
        }
    }

    @ViewBuilder
    private func statusBlock(for episode: Episode) -> some View {
        let live = pipeline.progress(for: episode.guid)
        let progress = live ?? Pipeline.forecast(for: episode)

        VStack(alignment: .leading, spacing: 10) {
            if episode.processing != .ready {
                PipelineStepsView(progress: progress)
                if progress.failure != nil {
                    PipelineInlineStatus(progress: progress)
                }
                if !(live?.isWorking ?? false) {
                    Button {
                        pipeline.process(episode)
                    } label: {
                        Label("Prepare now", systemImage: "wand.and.sparkles")
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.bordered)
                }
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

    private var scrubber: some View {
        VStack(spacing: 6) {
            AdTimeline(episode: episode,
                       time: scrubbing ? scrubValue : player.time,
                       duration: max(player.duration, episode?.duration ?? 0))
                .frame(height: 26)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let total = max(player.duration, episode?.duration ?? 1)
                            scrubbing = true
                            scrubValue = max(0, min(total,
                                total * value.location.x / max(1, timelineWidth)))
                        }
                        .onEnded { _ in
                            player.seek(to: scrubValue)
                            scrubbing = false
                        }
                )
                .background { GeometryReader { g in
                    Color.clear.onAppear { timelineWidth = g.size.width }
                        .onChange(of: g.size.width) { _, w in timelineWidth = w }
                } }

            HStack {
                Text(formatTime(scrubbing ? scrubValue : player.time))
                Spacer()
                Text(formatTime(max(player.duration, episode?.duration ?? 0)))
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }

    @State private var timelineWidth: CGFloat = 1

    private var controls: some View {
        HStack(spacing: 36) {
            Button { player.skip(-15) } label: {
                Image(systemName: "gobackward.15").font(.title2)
            }
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 64))
            }
            Button { player.skip(30) } label: {
                Image(systemName: "goforward.30").font(.title2)
            }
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

    private func currentChapter(for episode: Episode) -> Chapter? {
        let sorted = episode.chapters.sorted { $0.start < $1.start }
        return sorted.last(where: { $0.start <= player.time }) ?? sorted.first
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

/// The scrubber, with ad segments drawn in place. Seeing where the ads are is
/// most of what makes the feature trustworthy.
struct AdTimeline: View {
    let episode: Episode?
    let time: Double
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

                Capsule()
                    .fill(.tint)
                    .frame(width: max(0, w * min(time, total) / total), height: 6)
                    .allowsHitTesting(false)

                Circle()
                    .fill(.tint)
                    .frame(width: 14, height: 14)
                    .offset(x: max(0, w * min(time, total) / total - 7))
                    .shadow(radius: 2)
            }
            .frame(maxHeight: .infinity, alignment: .center)
        }
    }
}
