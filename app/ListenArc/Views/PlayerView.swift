import AVKit
import SwiftData
import SwiftUI

/// The accessory above the tab bar. Tap to open the player; long-press for
/// Stop. It no longer stops playback on a swipe.
struct MiniPlayer: View {
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app

    var body: some View {
        if let episode = player.current {
            HStack(spacing: 10) {
                Artwork(url: episode.podcast?.artworkURL, size: 32, corner: 8)
                VStack(alignment: .leading, spacing: 4) {
                    Text(episode.title)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    MiniProgress()
                }
                Spacer(minLength: 0)
                Button { player.toggle() } label: {
                    Image(systemName: player.playbackRequested ? "pause.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.text)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.playbackRequested ? "Pause" : "Play")
            }
            .padding(.horizontal, 12)
            .contentShape(Rectangle())
            .onTapGesture { app.showingPlayer = true }
            .contextMenu {
                Button { app.showingPlayer = true } label: {
                    Label("Open player", systemImage: "chevron.up")
                }
                Button(role: .destructive) { player.stop() } label: {
                    Label("Stop playback", systemImage: "stop.fill")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Open player") { app.showingPlayer = true }
        }
    }
}

/// The only mini-player part that observes the playhead.
private struct MiniProgress: View {
    @Environment(PlayerService.self) private var player

    var body: some View {
        let total = max(player.duration, player.current?.duration ?? 0, 1)
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.hatch)
                Capsule().fill(Palette.ringDone)
                    .frame(width: geometry.size.width * min(1, max(0, player.time / total)))
            }
        }
        .frame(height: 2.5)
        .accessibilityHidden(true)
    }
}

enum PlayerRoute: Hashable {
    case transcript
    case markAds
    case details
}

struct PlayerView: View {
    @Environment(PlayerService.self) private var player
    @Environment(Pipeline.self) private var pipeline
    @Environment(\.dismiss) private var dismiss
    @State private var sortedChapters: [Chapter] = []
    @State private var currentChapter: Chapter?
    @State private var chapterRevision = 0
    @State private var ads: [TimelineAd] = []
    @State private var ground: Color = ArtworkTint.fallback
    @State private var showingSpeed = false
    @State private var showingChapters = false

    private var episode: Episode? { player.current }
    private var chapterKey: String {
        "\(episode?.episodeID ?? ""):\(episode?.chapters.count ?? 0)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    Artwork(url: episode?.podcast?.artworkURL, size: 264, corner: 22)
                        .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
                        .padding(.top, 8)

                    VStack(spacing: 6) {
                        Text(episode?.title ?? "")
                            .font(.brandTitle(22))
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                        Text(episode?.podcast?.title ?? "")
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.7))
                    }

                    ArcTimeline(duration: max(player.duration, episode?.duration ?? 0),
                                chapterStarts: sortedChapters.map(\.start),
                                ads: ads) { time in
                        // This fires at 4 Hz; assign only on a real change so
                        // the player body is not rebuilt with every tick.
                        let next = chapter(at: time)
                        if next !== currentChapter { currentChapter = next }
                    }

                    if let chapter = currentChapter { chapterChip(chapter) }

                    controls

                    if player.isBuffering {
                        HStack(spacing: 8) {
                            ProgressView().tint(.white)
                            Text("Buffering…")
                        }
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.7))
                    }
                    if let episode, ProgressiveDownloads.shared.isActive(for: episode.episodeID),
                       let fraction = ProgressiveDownloads.shared.fraction {
                        // Playing from the download as it arrives; ads can be
                        // found once the whole file is here.
                        HStack(spacing: 8) {
                            ProgressView(value: fraction).tint(.white).frame(width: 60)
                            Text("Downloading · \(Int(fraction * 100))%")
                        }
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.7))
                        .accessibilityElement(children: .combine)
                    }
                    if let playbackError = player.playbackError {
                        Notice(message: playbackError, systemImage: "exclamationmark.triangle",
                               tint: Palette.problem, actionTitle: "Try again",
                               action: { player.play() })
                    }

                    if let episode {
                        PlayerReadiness(episode: episode)
                        LiveTranscriptCard(episode: episode)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.bottom, 110)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background {
                LinearGradient(colors: [ground, ArtworkTint.fallback],
                               startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
            }
            .overlay(alignment: .bottom) { bottomBar }
            // At the top, where it covers artwork rather than the controls
            // someone may reach for right after a skip.
            .overlay(alignment: .top) {
                ZStack {
                    if let skip = player.lastSkip {
                        SkipToast(event: skip) { player.undoLastSkip() }
                            .padding(.top, 4)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .animation(.spring(duration: 0.35), value: player.lastSkip)
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "chevron.down") }
                        .accessibilityLabel("Close player")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        NavigationLink(value: PlayerRoute.details) {
                            Label("Episode details", systemImage: "info.circle")
                        }
                        NavigationLink(value: PlayerRoute.transcript) {
                            Label("Transcript", image: "GlyphTranscript")
                        }
                        NavigationLink(value: PlayerRoute.markAds) {
                            Label("Mark a missed ad", image: "GlyphArcSkip")
                        }
                        Divider()
                        Button(role: .destructive) {
                            dismiss()
                            player.stop()
                        } label: {
                            Label("Stop playback", systemImage: "stop.fill")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("Player actions")
                }
            }
            .navigationDestination(for: PlayerRoute.self) { route in
                if let episode {
                    switch route {
                    case .transcript: TranscriptView(episode: episode)
                    case .markAds: TranscriptView(episode: episode, startsMarking: true)
                    case .details: EpisodeDetailView(episode: episode)
                    }
                }
            }
            .sheet(isPresented: $showingSpeed) { SpeedSheet() }
            .sheet(isPresented: $showingChapters) {
                ChapterListSheet(chapters: sortedChapters, current: currentChapter)
            }
        }
        .environment(\.colorScheme, .dark)
        .sensoryFeedback(.impact(weight: .light), trigger: player.lastSkip?.id) { _, new in
            new != nil
        }
        .task(id: chapterKey) {
            sortedChapters = episode?.chapters.sorted { $0.start < $1.start } ?? []
            chapterRevision += 1
            // Publisher chapters need no preparation, so a streamed episode
            // gets them too. The worker decides whether anything is needed.
            if let episode { pipeline.requestChapters(episode) }
        }
        .task(id: episode?.episodeID) { rebuildAds() }
        .task(id: episode?.podcast?.artworkURL) {
            ground = await ArtworkTint.color(for: episode?.podcast?.artworkURL)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeChaptersDidChange)) { note in
                guard note.object as? String == episode?.episodeID else { return }
                sortedChapters = episode?.chapters.sorted { $0.start < $1.start } ?? []
                chapterRevision += 1
            }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeSegmentsDidChange)) { note in
                guard note.object as? String == episode?.episodeID else { return }
                rebuildAds()
            }
    }

    private func chapterChip(_ chapter: Chapter) -> some View {
        HStack(spacing: 4) {
            Button { player.seekToPreviousChapter() } label: {
                Image(systemName: "chevron.left").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Previous chapter")
            Button { showingChapters = true } label: {
                Text(chapter.title).lineLimit(1)
            }
            .accessibilityHint("Shows all chapters")
            Button { player.seekToNextChapter() } label: {
                Image(systemName: "chevron.right").frame(width: 28, height: 28)
            }
            .accessibilityLabel("Next chapter")
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .glassEffect(.regular.interactive(), in: .capsule)
    }

    private var controls: some View {
        HStack(spacing: 40) {
            Button { player.skip(-15) } label: {
                Image(systemName: "gobackward.15").font(.system(size: 30, weight: .medium))
            }
            .accessibilityLabel("Back 15 seconds")
            Button { player.toggle() } label: {
                Image(systemName: player.playbackRequested ? "pause.fill" : "play.fill")
                    .font(.system(size: 32, weight: .bold))
                    .frame(width: 84, height: 84)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .accessibilityLabel(player.playbackRequested ? "Pause" : "Play")
            Button { player.skip(30) } label: {
                Image(systemName: "goforward.30").font(.system(size: 30, weight: .medium))
            }
            .accessibilityLabel("Forward 30 seconds")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
    }

    private var bottomBar: some View {
        HStack(spacing: 0) {
            Button { showingSpeed = true } label: {
                Text(SpeedSheet.label(player.rate))
                    .font(.meta(.subheadline).weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityLabel("Playback speed, \(SpeedSheet.label(player.rate))")
            SleepTimerMenu()
                .frame(maxWidth: .infinity, minHeight: 44)
            RoutePicker()
                .frame(width: 44, height: 44)
                .frame(maxWidth: .infinity)
            if !sortedChapters.isEmpty {
                Button { showingChapters = true } label: {
                    Image("GlyphChapterTicks").renderingMode(.template)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .accessibilityLabel("Chapters")
            }
            NavigationLink(value: PlayerRoute.transcript) {
                Image("GlyphTranscript").renderingMode(.template)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityLabel("Transcript")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .frame(height: 52)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private func rebuildAds() {
        guard let episode else {
            ads = []
            return
        }
        let active = Set(episode.activeAdSegments.map(\.persistentModelID))
        ads = episode.adSegments
            .filter { $0.override != .notAnAd && $0.start.isFinite && $0.end > $0.start }
            .sorted { $0.start < $1.start }
            .map { TimelineAd(start: $0.start, end: $0.end,
                              skipped: active.contains($0.persistentModelID)) }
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
}

/// What still stands between this episode and skipped ads.
private struct PlayerReadiness: View {
    let episode: Episode
    @Environment(Pipeline.self) private var pipeline

    var body: some View {
        let progress = pipeline.preparationProgress(for: episode)
        let readiness = Readiness.of(episode, progress: progress)
        if readiness != .ready {
            HStack(spacing: 12) {
                ReadyRing(readiness: readiness, size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(readiness == .needsRetry ? "Couldn’t prepare this episode"
                                                  : progress.analyze.isDone ? "Finishing chapters" : "Ads aren’t found yet")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text(EpisodeMetaLine.text(episode: episode, readiness: readiness,
                                              progress: progress))
                        .font(.meta(.caption))
                        .foregroundStyle(.white.opacity(0.7))
                }
                Spacer(minLength: 0)
                PrepareEpisodeButton(episode: episode) {
                    Text(readiness == .needsRetry ? "Retry" : "Prepare")
                }
                .buttonStyle(.brandFilledSmall)
            }
            .padding(14)
            .background(.white.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }
}

/// A few transcript lines around the playhead, like lyrics. Scroll the player
/// up to read along; open for the full transcript.
private struct LiveTranscriptCard: View {
    let episode: Episode
    @Environment(PlayerService.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var document = TranscriptDocument()

    var body: some View {
        Group {
            if !document.isEmpty {
                let index = min(document.lines.count - 1,
                                max(0, document.nearestLineIndex(at: player.time) ?? 0))
                let range = max(0, index - 1)...min(document.lines.count - 1, index + 3)
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("Transcript").eyebrow()
                        Spacer()
                        NavigationLink(value: PlayerRoute.transcript) {
                            Text("Open").font(.footnote.weight(.semibold))
                        }
                    }
                    ForEach(range, id: \.self) { lineIndex in
                        let line = document.lines[lineIndex]
                        Text(line.text)
                            .font(.reading(17))
                            .foregroundStyle(lineIndex == index ? Palette.onHighlight
                                : .white.opacity(lineIndex < index ? 0.45 : 0.82))
                            .padding(.horizontal, lineIndex == index ? 4 : 0)
                            .background(lineIndex == index ? Palette.highlighter : .clear,
                                        in: RoundedRectangle(cornerRadius: 4))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture { player.seek(to: line.start) }
                    }
                }
                .padding(16)
                .background(.white.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: index)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Transcript: \(document.lines[index].text)")
            }
        }
        .task(id: "\(episode.episodeID):\(episode.transcriptJSON?.count ?? 0)") {
            document = await TranscriptDocument.make(episode: episode)
        }
    }
}

/// Speed in 0.1× steps, with the common ones one tap away.
struct SpeedSheet: View {
    @Environment(PlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss

    static func label(_ rate: Double) -> String {
        String(format: rate == rate.rounded() ? "%.0f×" : "%.1f×", rate)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                Text(Self.label(player.rate))
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Palette.text)
                Slider(value: Binding(
                    get: { player.rate },
                    set: { player.rate = ($0 * 10).rounded() / 10 }),
                       in: 0.5...3.0, step: 0.1) {
                    Text("Speed")
                } minimumValueLabel: {
                    Text("0.5×").font(.meta(.caption))
                } maximumValueLabel: {
                    Text("3×").font(.meta(.caption))
                }
                HStack(spacing: 10) {
                    ForEach([1.0, 1.2, 1.5, 1.8, 2.0], id: \.self) { rate in
                        Button(Self.label(rate)) { player.rate = rate }
                            .font(.meta(.subheadline).weight(.semibold))
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .tint(abs(player.rate - rate) < 0.05 ? Palette.tint : Palette.secondary)
                    }
                }
            }
            .padding(24)
            .navigationTitle("Speed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(Palette.tint)
        .presentationDetents([.height(320)])
    }
}

/// Off, a number of minutes, or the end of the episode.
private struct SleepTimerMenu: View {
    @Environment(PlayerService.self) private var player

    var body: some View {
        Menu {
            Button("Off") { player.sleepTimer = .off }
            ForEach([5, 15, 30, 45, 60], id: \.self) { minutes in
                Button("\(minutes) minutes") {
                    player.sleepTimer = .at(.now.addingTimeInterval(Double(minutes) * 60))
                }
            }
            Button("End of episode") { player.sleepTimer = .endOfEpisode }
        } label: {
            switch player.sleepTimer {
            case .off:
                Image(systemName: "moon")
            case .endOfEpisode:
                Label("End", systemImage: "moon.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.meta(.caption).weight(.semibold))
            case .at(let date):
                HStack(spacing: 4) {
                    Image(systemName: "moon.fill")
                    Text(timerInterval: Date.now...max(date, .now), countsDown: true)
                        .font(.meta(.caption).weight(.semibold))
                        .monospacedDigit()
                }
            }
        }
        .accessibilityLabel("Sleep timer")
    }
}

private struct ChapterListSheet: View {
    let chapters: [Chapter]
    let current: Chapter?
    @Environment(PlayerService.self) private var player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(chapters) { chapter in
                Button {
                    player.seek(to: chapter.start)
                    dismiss()
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(formatTime(chapter.start))
                            .font(.meta(.caption))
                            .foregroundStyle(Palette.secondary)
                            .frame(minWidth: 48, alignment: .leading)
                        Text(chapter.title)
                            .font(.subheadline.weight(chapter === current ? .semibold : .regular))
                            .foregroundStyle(Palette.text)
                        Spacer(minLength: 0)
                        if chapter === current {
                            Image("GlyphArcSkip").renderingMode(.template)
                                .foregroundStyle(Palette.tint)
                                .accessibilityLabel("Now playing")
                        }
                    }
                }
            }
            .navigationTitle("Chapters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .tint(Palette.tint)
        .presentationDetents([.medium, .large])
    }
}

/// AirPlay and other outputs.
private struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = UIColor(named: "Highlighter")
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
