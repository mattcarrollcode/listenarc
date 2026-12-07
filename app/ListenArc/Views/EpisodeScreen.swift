import AdDetectionCore
import AVKit
import SwiftData
import SwiftUI

/// One screen per episode, with one layout. While the episode is the one
/// loaded in the player, the player (timeline, controls, speed, sleep,
/// transcript, AirPlay) sits under the header and action row; nothing else
/// moves. Play adds it in place rather than opening another screen.
struct EpisodeScreen: View {
    enum Subject {
        /// Follows the player from episode to episode, as the mini player opens it.
        case nowPlaying
        /// One episode, as a list opens it; it stays on that episode.
        case episode(Episode)
    }

    private enum Anchor: Hashable { case chapters }

    let subject: Subject

    init(_ subject: Subject) { self.subject = subject }

    @Environment(PlayerService.self) private var player
    @Environment(Pipeline.self) private var pipeline
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var sortedChapters: [Chapter] = []
    @State private var currentChapter: Chapter?
    @State private var outline = EpisodeOutline.empty
    @State private var showingSpeed = false
    @State private var showingSteps = true
    @State private var markingAds = false
    @State private var openShow: Podcast?
    @State private var confirmingTranscription = false
    @State private var confirmingDownload = false
    @State private var choosingSkips = false

    private var episode: Episode? {
        switch subject {
        case .nowPlaying: player.current
        case .episode(let episode): episode
        }
    }

    private var isCurrent: Bool {
        guard let episode, let current = player.current else { return false }
        return current.episodeID == episode.episodeID
    }

    private var chapterKey: String {
        "\(episode?.episodeID ?? ""):\(episode?.chapters.count ?? 0):\(isCurrent)"
    }

    /// What changes which spans are skipped.
    private var outlineKey: String {
        [episode?.episodeID ?? "", "\(episode?.skipTypes.rawValue ?? 0)", "\(player.skipAdsEnabled)",
         "\(isCurrent ? player.heardSpans.count : -1)", "\(sortedChapters.count)"].joined(separator: ":")
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if let episode {
                    VStack(alignment: .leading, spacing: 24) {
                        header(episode)
                        // While playing, the big play/pause replaces this row and
                        // Queue and Playlist move into ⋯.
                        if !isCurrent { actions(episode) }
                        if isCurrent {
                            playerBlock(episode, proxy: proxy)
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        page(episode)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                    .animation(.spring(duration: 0.4), value: isCurrent)
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Palette.ground)
        // At the top, where it covers the header rather than the controls
        // someone may reach for right after a skip.
        .overlay(alignment: .top) {
            ZStack {
                if isCurrent, let skip = player.lastSkip {
                    SkipToast(event: skip) { player.undoLastSkip() }
                        .padding(.top, 4)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.35), value: player.lastSkip)
        }
        .showsCurrentEpisode(isCurrent)
        .navigationTitle(episode?.podcast?.title ?? "Episode")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isCurrent {
                ToolbarItem(placement: .topBarTrailing) {
                    RoutePicker()
                        .frame(width: 28, height: 28)
                        .accessibilityLabel("AirPlay")
                }
            }
            ToolbarItem(placement: .topBarTrailing) { moreMenu }
        }
        .navigationDestination(isPresented: $markingAds) {
            if let episode { TranscriptView(episode: episode, startsMarking: true) }
        }
        .sheet(isPresented: $showingSpeed) { SpeedSheet() }
        .sheet(isPresented: $choosingSkips) {
            if let episode { EpisodeSkipSheet(episode: episode) }
        }
        .appSheet(item: $openShow) { ShowSheet(podcast: $0) }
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
        .sensoryFeedback(.impact(weight: .light), trigger: player.lastSkip?.id) { _, new in
            isCurrent && new != nil
        }
        .task(id: chapterKey) {
            sortedChapters = episode?.chapters.sorted { $0.start < $1.start } ?? []
            if !isCurrent { currentChapter = nil }
            // Publisher chapters need no preparation, so a streamed episode
            // gets them too. The worker decides whether anything is needed.
            if isCurrent, let episode { pipeline.requestChapters(episode) }
        }
        .task(id: outlineKey) { rebuildOutline() }
        .task(id: episode?.episodeID) {
            // The steps matter while an episode is getting ready, not after.
            if let episode {
                showingSteps = Readiness.of(episode, progress: pipeline.preparationProgress(for: episode)) != .ready
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeChaptersDidChange)) { note in
                guard note.object as? String == episode?.episodeID else { return }
                sortedChapters = episode?.chapters.sorted { $0.start < $1.start } ?? []
                rebuildOutline()
            }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeSegmentsDidChange)) { note in
                guard note.object as? String == episode?.episodeID else { return }
                rebuildOutline()
            }
        // Now Playing with nothing playing has nothing to show.
        .onChange(of: player.current == nil) { _, stopped in
            if stopped, case .nowPlaying = subject { dismiss() }
        }
    }

    private var sourceName: String {
        switch player.source {
        case .queue: "Queue"
        case .playlist(_, let name): name
        case .single: episode?.podcast?.title ?? "Episode"
        }
    }

    // MARK: Player, while this episode is loaded

    private func playerBlock(_ episode: Episode, proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Playing from \(sourceName)").eyebrow().lineLimit(1)
                Spacer(minLength: 8)
                SkippedBadge(spans: outline.spans)
            }

            ArcTimeline(duration: max(player.duration, episode.duration),
                        chapterStarts: sortedChapters.map(\.start),
                        spans: outline.spans) { time in
                // This fires at 4 Hz; assign only on a real change so
                // the screen is not rebuilt with every tick.
                let next = chapter(at: time)
                if next !== currentChapter { currentChapter = next }
            }

            if let chapter = currentChapter {
                currentChapterRow(chapter, proxy: proxy)
                    .padding(.top, -6)
            }

            controls
            notices(episode)
        }
        .frame(maxWidth: .infinity)
    }

    /// The chapter playing, with its type, between previous and next.
    private func currentChapterRow(_ chapter: Chapter, proxy: ScrollViewProxy) -> some View {
        HStack(spacing: 4) {
            Button { player.seekToPreviousChapter() } label: {
                Image(systemName: "chevron.backward").frame(width: 32, height: 32)
            }
            .accessibilityLabel("Previous chapter")
            Spacer(minLength: 0)
            Button {
                withAnimation { proxy.scrollTo(Anchor.chapters, anchor: .top) }
            } label: {
                HStack(spacing: 6) {
                    Text(chapter.displayTitle)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.secondary)
                        .lineLimit(1)
                    if chapter.kind != .content { ChapterKindBadge(kind: chapter.kind) }
                }
            }
            .accessibilityHint("Shows all chapters")
            Spacer(minLength: 0)
            Button { player.seekToNextChapter() } label: {
                Image(systemName: "chevron.forward").frame(width: 32, height: 32)
            }
            .accessibilityLabel("Next chapter")
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(Palette.secondary)
        .buttonStyle(.plain)
    }

    /// Speed and sleep flank the transport, so they cost no height.
    private var controls: some View {
        HStack(spacing: 0) {
            Button { showingSpeed = true } label: {
                Text(SpeedSheet.label(player.rate))
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .frame(minWidth: 34, minHeight: 34)
                    .padding(.horizontal, 2)
                    .overlay(Capsule().stroke(Palette.rule))
                    .contentShape(Capsule())
            }
            .accessibilityLabel("Playback speed, \(SpeedSheet.label(player.rate))")
            Spacer(minLength: 8)
            Button { player.skip(-15) } label: {
                Image(systemName: "gobackward.15").font(.system(size: 26, weight: .medium))
                    .frame(width: 48, height: 48)
            }
            .accessibilityLabel("Back 15 seconds")
            Spacer(minLength: 8)
            Button { player.toggle() } label: {
                Image(systemName: player.playbackRequested ? "pause.fill" : "play.fill")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(Palette.onFill)
                    .frame(width: 72, height: 72)
                    .background(Palette.fill, in: Circle())
            }
            .accessibilityLabel(player.playbackRequested ? "Pause" : "Play")
            Spacer(minLength: 8)
            Button { player.skip(30) } label: {
                Image(systemName: "goforward.30").font(.system(size: 26, weight: .medium))
                    .frame(width: 48, height: 48)
            }
            .accessibilityLabel("Forward 30 seconds")
            Spacer(minLength: 8)
            SleepTimerMenu()
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.text)
    }

    @ViewBuilder private func notices(_ episode: Episode) -> some View {
        if player.isBuffering {
            HStack(spacing: 8) {
                ProgressView()
                Text("Buffering…")
            }
            .font(.footnote)
            .foregroundStyle(Palette.secondary)
        }
        if ProgressiveDownloads.shared.isActive(for: episode.episodeID),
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
    }

    // MARK: Header

    private func header(_ episode: Episode) -> some View {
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
                Text(lengthLine(episode))
                    .font(.meta(.footnote))
                    .foregroundStyle(Palette.secondary)
            }
        }
    }

    /// "38 min · 31 min with skips".
    private func lengthLine(_ episode: Episode) -> String {
        var parts = [formatDurationShort(episode.duration)].filter { !$0.isEmpty }
        if outline.skippedSeconds >= 1, episode.duration > 0 {
            parts.append("\(formatDurationShort(max(0, episode.duration - outline.skippedSeconds))) with skips")
        }
        return parts.joined(separator: " · ")
    }

    private func actions(_ episode: Episode) -> some View {
        HStack(spacing: 8) {
            Button { player.load(episode) } label: {
                Label(playTitle(episode), systemImage: "play.fill")
            }
            .buttonStyle(.pill)

            EpisodeQueueButton(episode: episode) { isQueued in
                Label(isQueued ? "Queued" : "Queue",
                      systemImage: isQueued ? "checkmark" : "text.append")
            }
            .buttonStyle(.pillSecondary)

            AddToPlaylistMenu(episode: episode) {
                Label("Playlist", systemImage: "music.note.list")
            }
            .buttonStyle(.pillSecondary)
            Spacer(minLength: 0)
        }
    }

    private func playTitle(_ episode: Episode) -> String {
        episode.playPosition > 30 && !episode.isCompleted ? "Resume" : "Play"
    }

    // MARK: The page

    private func page(_ episode: Episode) -> some View {
        VStack(alignment: .leading, spacing: 24) {
            readinessCard(episode)
            if !sortedChapters.isEmpty {
                chapterList(episode).id(Anchor.chapters)
            }
            transcriptLink(episode)
            WatchSendRow(episode: episode)
            if !episode.subtitle.isEmpty { notes(episode) }
        }
    }

    private func readinessCard(_ episode: Episode) -> some View {
        let progress = pipeline.preparationProgress(for: episode)
        let readiness = Readiness.of(episode, progress: progress)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                ReadyRing(readiness: readiness, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(readinessTitle(episode, readiness))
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
                    .buttonStyle(.pill)
                }
                if readiness != .notPrepared {
                    Image(systemName: "chevron.down")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.secondary)
                        .rotationEffect(.degrees(showingSteps ? 180 : 0))
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard readiness != .notPrepared else { return }
                withAnimation(.snappy) { showingSteps.toggle() }
            }
            .accessibilityAction(named: showingSteps ? "Hide steps" : "Show steps") {
                showingSteps.toggle()
            }
            if episode.processing == .ready, let degradation = episode.analysisDegradation {
                Text(degradation == "unsupported_language"
                     ? "Chapters and ad skipping need an English transcript."
                     : "Finding chapters and ads stopped early. Find them again from ⋯.")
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
            if showingSteps, readiness != .notPrepared {
                PipelineStepsView(progress: progress)
                if progress.chapters.phase == .failed || progress.chapters.phase == .skipped {
                    ChapterStatusRow(episode: episode)
                }
            }
        }
        .card(padding: EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16))
    }

    private func readinessTitle(_ episode: Episode, _ readiness: Readiness) -> String {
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

    /// One row of the outline: a chapter, or back-to-back ads as one break.
    private struct OutlineRow: Identifiable {
        let chapters: [Chapter]
        let start: Double
        let end: Double
        var id: Double { start }
        var kind: ChapterKind { chapters[0].kind }

        /// An ad break is named by its sponsors: "Ad · U.S. Bank, AT&T".
        var title: String {
            guard kind == .ad else { return chapters[0].displayTitle }
            var seen = Set<String>()
            // An ad whose title is not written yet reads as its type.
            let names = chapters.map(\.title).filter {
                !$0.isEmpty && $0 != ChapterKind.ad.displayName && seen.insert($0).inserted
            }
            return names.isEmpty ? "Ad break" : "Ad · " + names.joined(separator: ", ")
        }
    }

    private func outlineRows(_ episode: Episode) -> [OutlineRow] {
        var groups: [[Chapter]] = []
        for chapter in sortedChapters {
            if chapter.kind == .ad, let last = groups.last?.last, last.kind == .ad {
                groups[groups.count - 1].append(chapter)
            } else {
                groups.append([chapter])
            }
        }
        let duration = max(player.duration, episode.duration)
        return groups.indices.map { index in
            let end = index + 1 < groups.count ? groups[index + 1][0].start : duration
            return OutlineRow(chapters: groups[index], start: groups[index][0].start,
                              end: max(groups[index][0].start, end))
        }
    }

    private func chapterList(_ episode: Episode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Chapters").eyebrow()
            DividedRows(items: outlineRows(episode)) { row in
                let playing = isCurrent && currentChapter.map { current in
                    row.chapters.contains { $0 === current }
                } == true
                let skipped = outline.skips(row.start, row.end)
                Button {
                    if !isCurrent { guard player.load(episode) else { return } }
                    // A skipped row plays to its end, ads included (the player's own
                    // lookup knows only chapter skips).
                    player.seek(to: row.start, suppressSkippingUntil: skipped ? row.end : nil)
                } label: {
                    outlineRowLabel(row, playing: playing, skipped: skipped)
                }
                .buttonStyle(.plain)
                .accessibilityHint(skipped ? "Plays this skipped chapter" : "Plays from this chapter")
                .contextMenu { rowMenu(row, episode: episode, skipped: skipped) }
            }
            .card()
        }
    }

    private func outlineRowLabel(_ row: OutlineRow, playing: Bool, skipped: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(formatTime(row.start))
                .font(.meta(.caption))
                .foregroundStyle(Palette.secondary)
                .frame(minWidth: 44, alignment: .leading)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title)
                    .font(.subheadline.weight(playing ? .semibold : .regular))
                    .foregroundStyle(Palette.text)
                    .multilineTextAlignment(.leading)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if row.kind != .content, row.kind != .ad { ChapterKindBadge(kind: row.kind) }
                    Text(formatTime(row.end - row.start))
                        .font(.meta(.caption))
                        .foregroundStyle(Palette.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            if playing {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.footnote)
                    .foregroundStyle(Palette.tint)
                    .accessibilityLabel("Now playing")
            } else if skipped {
                Image("GlyphArcSkip").renderingMode(.template)
                    .foregroundStyle(Palette.secondary)
                    .accessibilityLabel("Skipped")
            }
        }
        .opacity(skipped && !playing ? 0.55 : 1)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func rowMenu(_ row: OutlineRow, episode: Episode, skipped: Bool) -> some View {
        if skipped, isCurrent {
            Button { player.hear(from: row.start, to: row.end) } label: {
                Label("Don't skip this one", systemImage: "play")
            }
        }
        if row.kind != .content, let podcast = episode.podcast {
            let type = SkipTypes.kind(row.kind.rawValue)
            let name = SkipTypes.pluralName(row.kind.rawValue).lowercased()
            // An episode with its own choices keeps them; change those instead.
            let own = episode.hasOwnSkipTypes
            let types = own ? episode.skipTypes : podcast.skipTypes
            let place = own ? "this episode" : "this show"
            Button {
                var next = types
                if types.contains(type) { next.remove(type) } else { next.insert(type) }
                saveSkipTypes(next, episode: episode, own: own)
            } label: {
                Label(types.contains(type) ? "Don't skip \(name) in \(place)" : "Skip \(name) in \(place)",
                      image: "GlyphArcSkip")
            }
        }
    }

    private func saveSkipTypes(_ types: SkipTypes, episode: Episode, own: Bool) {
        let previous = own ? episode.skipTypesRaw : episode.podcast?.skipTypesRaw
        if own { episode.setSkipTypes(types) } else { episode.podcast?.skipTypes = types }
        if Persistence.save(context, operation: "Skip types from chapter", pipeline: pipeline) {
            WatchSync.shared.sync()
        } else if own {
            episode.skipTypesRaw = previous
        } else {
            episode.podcast?.skipTypesRaw = previous
        }
    }

    private func transcriptLink(_ episode: Episode) -> some View {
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
            .card(padding: EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16))
        }
        .buttonStyle(.plain)
    }

    private func notes(_ episode: Episode) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Show notes").eyebrow()
            Text(episode.subtitle)
                .font(.reading(17))
                .foregroundStyle(Palette.text)
                .lineSpacing(3)
                .textSelection(.enabled)
        }
    }

    // MARK: Menu

    private var isReprocessing: Bool {
        episode.map { pipeline.isRunning($0.episodeID) } ?? false
    }

    private var transcriptionEstimate: String {
        Estimates.format(Estimates.transcriptionSeconds(audioDuration: episode?.duration ?? 0))
            ?? "a few minutes"
    }

    private var playbackWarning: String {
        isCurrent ? " This will stop playback." : ""
    }

    private var moreMenu: some View {
        Menu {
            if let episode {
                if isCurrent {
                    EpisodeQueueButton(episode: episode) { queued in
                        Label(queued ? "Remove from Queue" : "Add to Queue",
                              systemImage: queued ? "minus.circle" : "text.append")
                    }
                    AddToPlaylistMenu(episode: episode) {
                        Label("Add to Playlist", systemImage: "music.note.list")
                    }
                    Divider()
                }
                Button { markingAds = true } label: {
                    Label("Mark a missed ad", image: "GlyphArcSkip")
                }
                if let podcast = episode.podcast {
                    Button { openShow = podcast } label: {
                        Label("Go to show", systemImage: "square.stack")
                    }
                }
                Button { choosingSkips = true } label: {
                    Label("Skip in this episode…", image: "GlyphArcSkip")
                }
                Divider()
                Group {
                    Button {
                        pipeline.reprocess(episode, from: .adDetection)
                    } label: {
                        Label("Find chapters and ads again", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button { confirmingTranscription = true } label: {
                        Label("Transcribe again…", systemImage: "waveform")
                    }
                    if episode.isDownloaded {
                        Button { confirmingDownload = true } label: {
                            Label("Download again…", systemImage: "arrow.down.circle")
                        }
                    }
                }
                .disabled(isReprocessing)
                if isCurrent {
                    Divider()
                    // Now Playing dismisses itself once nothing is loaded.
                    Button(role: .destructive) { player.stop() } label: {
                        Label("Stop playback", systemImage: "stop.fill")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel("Episode actions")
    }

    // MARK: Actions and data

    private func startReprocess(_ stage: ReprocessStage) {
        guard let episode else { return }
        if stage != .adDetection, isCurrent {
            player.stop()
        }
        pipeline.reprocess(episode, from: stage)
    }

    private func rebuildOutline() {
        guard let episode else {
            outline = .empty
            return
        }
        outline = EpisodeOutline.of(episode, skipAdsEnabled: player.skipAdsEnabled,
                                    heard: isCurrent ? player.heardSpans : [])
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

/// Time saved by skips so far, or still to be saved. Observes the
/// playhead, so it is its own view.
private struct SkippedBadge: View {
    let spans: [EpisodeOutline.Span]
    @Environment(PlayerService.self) private var player

    var body: some View {
        let skipped = PlaybackSkipPolicy.merged(spans.filter(\.skipped).map {
            PlaybackSkipPolicy.Segment(start: $0.start, end: $0.end)
        })
        let total = skipped.reduce(0.0) { $0 + $1.duration }
        let saved = skipped.filter { $0.end <= player.time + 0.5 }.reduce(0.0) { $0 + $1.duration }
        if total >= 1 {
            Text(saved > 0 ? "\(formatTime(saved)) saved" : "Skips \(formatTime(total))")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(Palette.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Palette.field, in: Capsule())
                .fixedSize()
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
            Group {
                switch player.sleepTimer {
                case .off: Image(systemName: "moon")
                case .endOfEpisode: Text("End")
                case .at(let date):
                    Text(timerInterval: Date.now...max(date, .now), countsDown: true)
                }
            }
            .font(.footnote.weight(.semibold).monospacedDigit())
            .foregroundStyle(player.sleepTimer == .off ? Palette.text : Palette.tint)
            .frame(minWidth: 34, minHeight: 34)
            .padding(.horizontal, player.sleepTimer == .off ? 0 : 6)
            .overlay(Capsule().stroke(Palette.rule))
            .contentShape(Capsule())
        }
        .accessibilityLabel("Sleep timer")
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
