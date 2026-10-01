import AVKit
import SwiftData
import SwiftUI

enum PlayerRoute: Hashable {
    case transcript
    case markAds
    case details
}

/// Now Playing, in a sheet over Home: where it is playing from, the artwork,
/// the timeline with its skipped ads, three controls, and a fixed bar of
/// speed, sleep, transcript and output.
struct PlayerView: View {
    @Environment(PlayerService.self) private var player
    @Environment(Pipeline.self) private var pipeline
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var sortedChapters: [Chapter] = []
    @State private var currentChapter: Chapter?
    @State private var ads: [TimelineAd] = []
    @State private var showingSpeed = false
    @State private var showingChapters = false
    @State private var size = CGSize(width: 390, height: 780)

    private var episode: Episode? { player.current }
    private var chapterKey: String {
        "\(episode?.episodeID ?? ""):\(episode?.chapters.count ?? 0)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    // Everything below the artwork must fit above the fixed bar
                    // without scrolling, so the artwork gives way on short screens.
                    Artwork(url: episode?.podcast?.artworkURL,
                            size: max(140, min(320, size.width - 64, size.height - 440)), corner: 22)
                        .shadow(color: .black.opacity(0.22), radius: 22, y: 12)
                        .padding(.top, 4)

                    titleRow

                    ArcTimeline(duration: max(player.duration, episode?.duration ?? 0),
                                chapterStarts: sortedChapters.map(\.start),
                                ads: ads) { time in
                        // This fires at 4 Hz; assign only on a real change so
                        // the player body is not rebuilt with every tick.
                        let next = chapter(at: time)
                        if next !== currentChapter { currentChapter = next }
                    }

                    if let chapter = currentChapter {
                        Button { showingChapters = true } label: {
                            Text(chapter.title)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Palette.secondary)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows all chapters")
                        .padding(.top, -8)
                    }

                    controls
                    notices
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(Palette.ground)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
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
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Playing from").eyebrow()
                        Text(sourceName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Palette.text)
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                }
                ToolbarItem(placement: .topBarTrailing) { moreMenu }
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
        .sensoryFeedback(.impact(weight: .light), trigger: player.lastSkip?.id) { _, new in
            new != nil
        }
        .task(id: chapterKey) {
            sortedChapters = episode?.chapters.sorted { $0.start < $1.start } ?? []
            // Publisher chapters need no preparation, so a streamed episode
            // gets them too. The worker decides whether anything is needed.
            if let episode { pipeline.requestChapters(episode) }
        }
        .task(id: episode?.episodeID) { rebuildAds() }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeChaptersDidChange)) { note in
                guard note.object as? String == episode?.episodeID else { return }
                sortedChapters = episode?.chapters.sorted { $0.start < $1.start } ?? []
            }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeSegmentsDidChange)) { note in
                guard note.object as? String == episode?.episodeID else { return }
                rebuildAds()
            }
    }

    private var sourceName: String {
        switch player.source {
        case .queue: "Queue"
        case .playlist(_, let name): name
        case .single: episode?.podcast?.title ?? "Episode"
        }
    }

    private var titleRow: some View {
        HStack(alignment: .lastTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(episode?.title ?? "")
                    .font(.brandTitle(22))
                    .foregroundStyle(Palette.text)
                    .lineLimit(2)
                Text(episode?.podcast?.title ?? "")
                    .font(.subheadline)
                    .foregroundStyle(Palette.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            SkippedBadge(ads: ads)
        }
    }

    private var controls: some View {
        HStack(spacing: 36) {
            Button { player.skip(-15) } label: {
                Image(systemName: "gobackward.15").font(.system(size: 30, weight: .medium))
                    .frame(width: 56, height: 56)
            }
            .accessibilityLabel("Back 15 seconds")
            Button { player.toggle() } label: {
                Image(systemName: player.playbackRequested ? "pause.fill" : "play.fill")
                    .font(.system(size: 30, weight: .bold))
                    .foregroundStyle(Palette.onFill)
                    .frame(width: 80, height: 80)
                    .background(Palette.fill, in: Circle())
            }
            .accessibilityLabel(player.playbackRequested ? "Pause" : "Play")
            Button { player.skip(30) } label: {
                Image(systemName: "goforward.30").font(.system(size: 30, weight: .medium))
                    .frame(width: 56, height: 56)
            }
            .accessibilityLabel("Forward 30 seconds")
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.text)
    }

    @ViewBuilder private var notices: some View {
        if player.isBuffering {
            HStack(spacing: 8) {
                ProgressView()
                Text("Buffering…")
            }
            .font(.footnote)
            .foregroundStyle(Palette.secondary)
        }
        if let episode, ProgressiveDownloads.shared.isActive(for: episode.episodeID),
           let fraction = ProgressiveDownloads.shared.fraction {
            // Playing from the download as it arrives; ads can be found once
            // the whole file is here.
            HStack(spacing: 8) {
                ProgressView(value: fraction).frame(width: 60)
                Text("Downloading · \(Int(fraction * 100))%")
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(Palette.secondary)
            .accessibilityElement(children: .combine)
        }
        if let playbackError = player.playbackError {
            Notice(message: playbackError, systemImage: "exclamationmark.triangle",
                   tint: Palette.problem, actionTitle: "Try again",
                   action: { player.play() })
        }
        if let episode { PlayerReadiness(episode: episode) }
    }

    private var moreMenu: some View {
        Menu {
            NavigationLink(value: PlayerRoute.details) {
                Label("Episode details", systemImage: "info.circle")
            }
            NavigationLink(value: PlayerRoute.markAds) {
                Label("Mark a missed ad", image: "GlyphArcSkip")
            }
            if !sortedChapters.isEmpty {
                Button { showingChapters = true } label: {
                    Label("Chapters", image: "GlyphChapterTicks")
                }
            }
            if let podcast = episode?.podcast {
                Toggle(isOn: Binding(
                    get: { podcast.skipsAdsEnabled },
                    set: { value in
                        let previous = podcast.skipsAds
                        podcast.skipsAds = value ? nil : false
                        if Persistence.save(context, operation: "Skip ads for show", pipeline: pipeline) {
                            WatchSync.shared.sync()
                        } else {
                            podcast.skipsAds = previous
                        }
                    })) {
                    Label("Skip ads for this show", systemImage: "forward")
                }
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

    /// Always visible: speed, sleep timer, transcript and output.
    private var bottomBar: some View {
        HStack(spacing: 0) {
            Button { showingSpeed = true } label: {
                BarItem(title: SpeedSheet.label(player.rate)) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                }
            }
            .accessibilityLabel("Playback speed, \(SpeedSheet.label(player.rate))")
            SleepTimerMenu()
            NavigationLink(value: PlayerRoute.transcript) {
                BarItem(title: "Transcript") {
                    Image("GlyphTranscript").renderingMode(.template)
                }
            }
            .accessibilityLabel("Transcript")
            VStack(spacing: 3) {
                RoutePicker().frame(width: 28, height: 24)
                Text("AirPlay").font(.caption2.weight(.semibold)).foregroundStyle(Palette.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.text)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .background(Palette.surface)
        .overlay(alignment: .top) { Divider().overlay(Palette.rule) }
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

/// One item of the fixed bar: a glyph over a short label.
private struct BarItem<Icon: View>: View {
    let title: String
    @ViewBuilder var icon: Icon

    var body: some View {
        VStack(spacing: 3) {
            icon.font(.title3).frame(height: 24)
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(Palette.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 52)
        .contentShape(Rectangle())
    }
}

/// "2 ads skipped" so far, or how many are still ahead. Observes the playhead,
/// so it is its own view.
private struct SkippedBadge: View {
    let ads: [TimelineAd]
    @Environment(PlayerService.self) private var player

    var body: some View {
        let skippable = ads.filter(\.skipped)
        let passed = skippable.filter { $0.end <= player.time + 0.5 }.count
        if !skippable.isEmpty {
            Text(passed > 0 ? "\(passed) ad\(passed == 1 ? "" : "s") skipped"
                            : "\(skippable.count) ad\(skippable.count == 1 ? "" : "s") to skip")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Palette.field, in: Capsule())
                .fixedSize()
        }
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
                        .foregroundStyle(Palette.text)
                    Text(EpisodeMetaLine.text(episode: episode, readiness: readiness,
                                              progress: progress))
                        .font(.meta(.caption))
                        .foregroundStyle(Palette.secondary)
                }
                Spacer(minLength: 0)
                PrepareEpisodeButton(episode: episode) {
                    Text(readiness == .needsRetry ? "Retry" : "Prepare")
                }
                .buttonStyle(.brandFilledSmall)
            }
            .padding(14)
            .background(Palette.surface,
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
            VStack(spacing: 3) {
                Image(systemName: player.sleepTimer == .off ? "moon" : "moon.fill")
                    .font(.title3).frame(height: 24)
                Group {
                    switch player.sleepTimer {
                    case .off: Text("Sleep")
                    case .endOfEpisode: Text("End")
                    case .at(let date):
                        Text(timerInterval: Date.now...max(date, .now), countsDown: true).monospacedDigit()
                    }
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Palette.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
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
        view.tintColor = UIColor(named: "TextPrimary")
        view.activeTintColor = UIColor(named: "Highlighter")
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}
