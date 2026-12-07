import AdDetectionCore
import SwiftData
import SwiftUI

/// One screen for the transcript: chapters as headings, the current line in a
/// highlighter wash, and ads collapsed into hatched bands you can correct in
/// place. Select turns on line selection, to mark an ad the detector missed
/// or to share a quote.
///
/// Marking happens on the transcript, not the timeline: tapping the first and
/// last line of an ad is faster and more accurate than dragging time handles,
/// and it lands on the segment granularity the detector reasons about.
struct TranscriptView: View {
    let episode: Episode
    var startsMarking = false

    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(Pipeline.self) private var pipeline
    @State private var selecting = false
    @State private var selection: Set<Int> = []
    @State private var query = ""
    @State private var matchingLines: [TranscriptDocument.Line] = []
    @State private var documentGeneration = 0
    private struct SearchKey: Equatable { let query: String; let generation: Int }
    @State private var document = TranscriptDocument()
    @State private var currentLineIndex: Int?
    @State private var adSegmentRevision = 0
    @State private var sortedChapters: [Chapter] = []
    @State private var sections: [TranscriptSection] = []
    @State private var bandForLine: [Int: Int] = [:]
    @State private var expandedBands: Set<Int> = []
    /// Skipped chapters start folded; these sections were opened.
    @State private var openedSections: Set<Int> = []
    @State private var outline = EpisodeOutline.empty
    @State private var sortedSegments: [AdSegment] = []
    @State private var viewport = TranscriptViewport()
    @State private var capturedPlayhead: Double?
    @State private var didRestoreScroll = false
    @State private var showingChapters = false
    @State private var correctingSegment: AdSegment?
    @State private var scrollRequest: Int?
    @State private var quote: QuoteImage?

    private var searching: Bool { !query.isEmpty }
    private var documentKey: String {
        "\(episode.episodeID):\(episode.transcriptRevision ?? "legacy"):\(episode.transcriptJSON?.count ?? 0):\(adSegmentRevision)"
    }

    var body: some View {
        Group {
            if document.isEmpty {
                ScrollView {
                    EmptyState(
                        title: "No transcript yet",
                        message: episode.processing == .ready
                            ? "This episode was prepared without a transcript."
                            : "Prepare this episode to read along, see its ads, and find its chapters."
                    ) {
                        if episode.processing != .ready {
                            PrepareEpisodeButton(episode: episode) { Text("Prepare") }
                                .buttonStyle(.pill)
                        }
                    }
                    .padding(.top, 40)
                }
            } else {
                ScrollViewReader { proxy in
                    List {
                        if searching {
                            ForEach(matchingLines) { line in
                                lineRow(line).id(TranscriptScrollID.line(line.id))
                            }
                        } else {
                            content
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .onAppear { restoreScrollIfNeeded(using: proxy) }
                    .onChange(of: document) { _, _ in restoreScrollIfNeeded(using: proxy) }
                    .onChange(of: scrollRequest) { _, request in
                        guard let request else { return }
                        scrollToLine(request, using: proxy)
                        scrollRequest = nil
                    }
                    .onScrollTargetVisibilityChange(idType: TranscriptScrollID.self) { ids in
                        viewport.lines = Set(ids.compactMap(\.lineIndex))
                    }
                    .overlay(alignment: .bottomTrailing) { jumpButton(using: proxy) }
                    .safeAreaInset(edge: .bottom) {
                        if selecting { selectionBar }
                    }
                }
            }
        }
        .background(Palette.ground)
        .navigationTitle(selecting ? "Select lines" : "Transcript")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search transcript")
        .toolbar { toolbar }
        .sheet(isPresented: $showingChapters) { chapterSheet }
        .sheet(item: $correctingSegment) { segment in
            AdBoundaryCorrectionSheet(episode: episode, segment: segment)
        }
        .onAppear {
            if startsMarking { selecting = true }
            if capturedPlayhead == nil, player.current?.episodeID == episode.episodeID {
                capturedPlayhead = player.time
            }
            updateCurrentLine()
        }
        .task(id: documentKey) {
            let built = await TranscriptDocument.make(episode: episode)
            guard !Task.isCancelled else { return }
            document = built
            documentGeneration &+= 1
            rebuild()
            updateCurrentLine()
        }
        .task(id: SearchKey(query: query, generation: documentGeneration)) {
            guard !query.isEmpty else { matchingLines = []; return }
            let text = query, lines = document.lines
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            let matches = await Task.detached(priority: .userInitiated) {
                lines.filter { $0.text.localizedStandardContains(text) }
            }.value
            guard !Task.isCancelled else { return }
            matchingLines = matches
        }
        .task(id: episode.episodeID) {
            refreshChapters()
            // Hand the work to the pipeline's chapter worker. Nothing here
            // awaits it, so leaving this screen cannot cancel a run.
            pipeline.requestChapters(episode)
        }
        .background(TranscriptPlaybackObserver { updateCurrentLine(at: $0) })
        .onChange(of: selecting) { _, _ in
            selection = []
            rebuild()
        }
        .onChange(of: episode.skipTypes) { _, _ in rebuild() }
        .onChange(of: player.heardSpans) { _, _ in rebuild() }
        .onChange(of: selection) { _, _ in renderQuote() }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeSegmentsDidChange)) { note in
                guard note.object as? String == episode.episodeID else { return }
                adSegmentRevision &+= 1
            }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeChaptersDidChange)) { note in
                guard note.object as? String == episode.episodeID else { return }
                refreshChapters()
            }
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        if showsChapterStatus {
            Section {
                ChapterStatusRow(episode: episode)
                    .listRowBackground(Color.clear)
            }
        }
        if selecting {
            Section {
                ForEach(sortedSegments) { segment in
                    DetectedAdRow(segment: segment, onToggle: { toggle(segment) },
                                  onAdjust: { correctingSegment = segment })
                        .listRowBackground(Color.clear)
                }
            } header: {
                Text("Ads we found").eyebrow().textCase(nil)
            } footer: {
                Text("Tap the first and last line of an ad we missed, then Mark as ad.")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
            }
        }
        ForEach(sections) { section in
            let folded = section.skipped && !selecting && !openedSections.contains(section.id)
            Section {
                ForEach(folded ? [] : section.rows) { row in
                    switch row {
                    case .line(let line):
                        lineRow(line).id(TranscriptScrollID.line(line.id))
                    case .band(let band):
                        AdBandRow(band: band, expanded: expandedBands.contains(band.id),
                                  skipping: episode.skipsAdsEnabled) {
                            if expandedBands.contains(band.id) {
                                expandedBands.remove(band.id)
                            } else {
                                expandedBands.insert(band.id)
                            }
                        } onNotAnAd: {
                            reject(band)
                        }
                        .id(TranscriptScrollID.line(band.id))
                    }
                }
            } header: {
                if let chapter = section.chapter {
                    ChapterHeading(chapter: chapter, skipped: section.skipped, folded: folded,
                                   toggle: section.skipped ? {
                                       if openedSections.contains(section.id) {
                                           openedSections.remove(section.id)
                                       } else {
                                           openedSections.insert(section.id)
                                       }
                                   } : nil) { play(at: chapter.start) }
                }
            }
        }
    }

    private var showsChapterStatus: Bool {
        pipeline.chapterWork.status(for: episode.episodeID) != nil
            || ChapterStatusText.idle(for: episode,
                                      notice: pipeline.chapterWork.notices[episode.episodeID]) != nil
    }

    private func lineRow(_ line: TranscriptDocument.Line) -> some View {
        TranscriptLineRow(line: line, isCurrent: line.id == currentLineIndex,
                          isSelected: selection.contains(line.id), selecting: selecting) {
            if selecting { tap(line.id) } else { play(line) }
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 12) {
            Text(selection.isEmpty ? "Select the lines of an ad or a quote"
                                   : "\(selection.count) line\(selection.count == 1 ? "" : "s") selected")
                .font(.footnote)
                .foregroundStyle(Palette.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if let quote {
                ShareLink(item: quote.image,
                          preview: SharePreview("Quote from \(episode.title)", image: quote.image)) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("Share quote")
            }
            Button("Mark as ad") { markSelection() }
                .buttonStyle(.pill)
                .disabled(selection.isEmpty)
                .opacity(selection.isEmpty ? 0.5 : 1)
        }
        .padding(.leading, 18)
        .padding(.trailing, 10)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { selecting = false }
            }
        } else {
            if !sortedChapters.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingChapters = true } label: {
                        Image("GlyphChapterTicks").renderingMode(.template)
                    }
                    .accessibilityLabel("Chapters")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Select") { selecting = true }
                    .disabled(document.isEmpty)
            }
        }
    }

    private var chapterSheet: some View {
        NavigationStack {
            List {
                ForEach(Array(sortedChapters.enumerated()), id: \.offset) { index, chapter in
                    let nextStart = index + 1 < sortedChapters.count
                        ? sortedChapters[index + 1].start : episode.duration
                    Button {
                        showingChapters = false
                        if let line = document.lines.first(where: { $0.start >= chapter.start }) {
                            scrollRequest = line.id
                        }
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(formatTime(chapter.start))
                                .font(.meta(.caption))
                                .foregroundStyle(Palette.secondary)
                                .frame(minWidth: 48, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(chapter.displayTitle)
                                    .font(.subheadline.weight(currentChapterIndex == index ? .semibold : .regular))
                                    .foregroundStyle(Palette.text)
                                Text(formatDurationShort(max(0, nextStart - chapter.start)))
                                    .font(.meta(.caption2))
                                    .foregroundStyle(Palette.secondary)
                            }
                            Spacer(minLength: 0)
                            Button {
                                showingChapters = false
                                play(at: chapter.start)
                            } label: {
                                Image(systemName: "play.fill").font(.caption)
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Play \(chapter.displayTitle)")
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle("Chapters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingChapters = false }
                }
            }
        }
        .tint(Palette.tint)
        .presentationDetents([.medium, .large])
    }

    // MARK: Structure

    private func refreshChapters() {
        sortedChapters = episode.chapters.sorted { $0.start < $1.start }
        rebuild()
    }

    /// Chapters bucket the lines; outside selection, consecutive ad lines
    /// collapse into one band.
    private func rebuild() {
        sortedSegments = episode.adSegments.sorted { $0.start < $1.start }
        outline = EpisodeOutline.of(
            episode, duration: max(player.current?.episodeID == episode.episodeID ? player.duration : 0,
                                   episode.duration),
            heard: player.current?.episodeID == episode.episodeID ? player.heardSpans : [])
        var buckets = Array(repeating: [TranscriptDocument.Line](),
                            count: sortedChapters.count + 1)
        var chapterIndex = -1
        for line in document.lines {
            while chapterIndex + 1 < sortedChapters.count,
                  sortedChapters[chapterIndex + 1].start <= line.start {
                chapterIndex += 1
            }
            buckets[chapterIndex + 1].append(line)
        }
        var built: [TranscriptSection] = []
        var bands: [Int: Int] = [:]
        for (index, bucket) in buckets.enumerated() where !bucket.isEmpty {
            var rows: [TranscriptRow] = []
            var pending: [TranscriptDocument.Line] = []
            func flush() {
                guard !pending.isEmpty else { return }
                let band = AdBand(lines: pending)
                for line in pending { bands[line.id] = band.id }
                rows.append(.band(band))
                pending = []
            }
            for line in bucket {
                if line.isAd && !selecting {
                    pending.append(line)
                } else {
                    flush()
                    rows.append(.line(line))
                }
            }
            flush()
            let chapter = index == 0 ? nil : sortedChapters[index - 1]
            // Ads already fold into bands; other skipped chapters fold whole.
            let end = index < sortedChapters.count ? sortedChapters[index].start : episode.duration
            let skipped = chapter.map { $0.kind != .ad && $0.kind != .content
                && outline.skips($0.start, end) } ?? false
            built.append(TranscriptSection(id: index, chapter: chapter, skipped: skipped, rows: rows))
        }
        sections = built
        bandForLine = bands
    }

    private var currentChapterIndex: Int? {
        guard let currentLineIndex,
              document.lines.indices.contains(currentLineIndex),
              document.lines[currentLineIndex].start >= (sortedChapters.first?.start ?? 0)
        else { return nil }
        return ChapterNavigation.index(
            at: document.lines[currentLineIndex].start,
            starts: sortedChapters.map(\.start))
    }

    // MARK: Playhead and scrolling

    private func updateCurrentLine(at time: Double? = nil) {
        let next = TranscriptScrollBehavior.currentLine(
            in: document,
            episodeGUID: episode.episodeID,
            playingGUID: player.current?.episodeID,
            time: time ?? player.time)
        if next != currentLineIndex { currentLineIndex = next }
    }

    private func jumpButton(using proxy: ScrollViewProxy) -> some View {
        TranscriptJumpButton(viewport: viewport,
                             currentLine: currentLineIndex.map { bandForLine[$0] ?? $0 },
                             episodeID: episode.episodeID,
                             hidden: searching || selecting) {
            if let currentLineIndex { scrollToLine(currentLineIndex, using: proxy) }
        }
    }

    private func restoreScrollIfNeeded(using proxy: ScrollViewProxy) {
        guard let index = TranscriptScrollBehavior.restorationIndex(
            in: document,
            episodeGUID: episode.episodeID,
            playingGUID: player.current?.episodeID,
            playhead: capturedPlayhead ?? player.time,
            didRestore: &didRestoreScroll) else { return }
        scrollToLine(index, using: proxy)
    }

    /// A line inside a collapsed band scrolls to the band.
    private func scrollToLine(_ index: Int, using proxy: ScrollViewProxy) {
        let target = bandForLine[index] ?? index
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            proxy.scrollTo(TranscriptScrollID.line(target), anchor: .center)
        }
    }

    private func play(_ line: TranscriptDocument.Line) {
        play(at: line.start)
    }

    private func play(at seconds: Double) {
        if player.current?.episodeID != episode.episodeID {
            guard player.load(episode, autoplay: false) else { return }
        }
        player.seek(to: seconds)
        player.play()
    }

    // MARK: Marking and sharing

    private func tap(_ index: Int) {
        if selection.contains(index) {
            selection.remove(index)
        } else if let low = selection.min(), let high = selection.max() {
            // Extend the range so two taps select everything between them.
            let lower = min(low, index), upper = max(high, index)
            selection = Set(lower...upper)
        } else {
            selection = [index]
        }
    }

    private func markSelection() {
        guard let low = selection.min(), let high = selection.max(),
              low < document.lines.count, high < document.lines.count else { return }
        let start = document.lines[low].start
        let end = document.lines[high].end

        do {
            let annotation = try Persistence.transaction(context, operation: "Save ad annotation", pipeline: pipeline) {
                let identity = episode.transcriptCheckpointAsset ?? episode.analysisAssetIdentity ?? episode.currentAssetIdentity
                let annotation = Annotation(start: start, end: end, kind: "missed_ad")
                annotation.capturedAssetIdentity = identity
                annotation.capturedTranscriptRevision = episode.transcriptRevision
                annotation.capturedReleaseIdentity = episode.analysisReleaseIdentity
                annotation.episode = episode
                context.insert(annotation)
                let segment = AdSegment(start: start, end: end, evidence: ["user annotation"], source: .user)
                segment.assetIdentity = identity
                segment.episode = episode
                context.insert(segment)
                return annotation
            }
            DiagnosticTraining.capture(episode: episode, subject: annotation.diagnosticID,
                action: "create", start: start, end: end, review: "missed_ad")
        } catch { return }
        player.refreshSegments()
        NotificationCenter.default.post(
            name: .listenArcEpisodeSegmentsDidChange, object: episode.episodeID)
        selection = []
    }

    /// "Not an ad" on a band rejects every detection under it.
    private func reject(_ band: AdBand) {
        for segment in sortedSegments where segment.override != .notAnAd
            && segment.end > band.start && segment.start < band.end {
            toggle(segment)
        }
    }

    private func toggle(_ segment: AdSegment) {
        let restoring = segment.override == .notAnAd
        do {
            try Persistence.transaction(context, operation: "Save not-an-ad annotation", pipeline: pipeline) {
                if restoring {
                    segment.override = episode.annotations.contains {
                        $0.kind == "boundary_adjust" && $0.start == segment.start && $0.end == segment.end
                    } ? .adjusted : .none
                } else {
                    segment.override = .notAnAd
                    let annotation = Annotation(start: segment.start, end: segment.end, kind: "not_an_ad")
                    annotation.capturedAssetIdentity = segment.assetIdentity ?? episode.analysisAssetIdentity
                    annotation.capturedTranscriptRevision = episode.transcriptRevision
                    annotation.capturedReleaseIdentity = episode.analysisReleaseIdentity
                    annotation.episode = episode
                    context.insert(annotation)
                }
            }
            DiagnosticTraining.capture(episode: episode, subject: segment.diagnosticID,
                action: restoring ? "revert" : "reject",
                start: segment.start, end: segment.end,
                review: restoring ? (segment.override == .adjusted ? "adjusted" : "untouched") : "not_an_ad")
        } catch { return }
        player.refreshSegments()
        NotificationCenter.default.post(
            name: .listenArcEpisodeSegmentsDidChange, object: episode.episodeID)
    }

    private func renderQuote() {
        guard let low = selection.min(), let high = selection.max(),
              high < document.lines.count else {
            quote = nil
            return
        }
        let text = document.lines[low...high].map(\.text).joined(separator: " ")
        let card = QuoteCard(quote: String(text.prefix(420)),
                             show: episode.podcast?.title ?? "",
                             episode: episode.title,
                             timestamp: document.lines[low].timestamp)
        let renderer = ImageRenderer(content: card)
        renderer.scale = 2
        quote = renderer.uiImage.map { QuoteImage(image: Image(uiImage: $0)) }
    }
}

// MARK: - Rows

private enum TranscriptScrollID: Hashable {
    case line(Int)

    var lineIndex: Int? {
        if case .line(let index) = self { return index }
        return nil
    }
}

struct AdBand: Identifiable, Equatable {
    let lines: [TranscriptDocument.Line]
    var id: Int { lines[0].id }
    var start: Double { lines[0].start }
    var end: Double { lines[lines.count - 1].end }
}

private enum TranscriptRow: Identifiable {
    case line(TranscriptDocument.Line)
    case band(AdBand)

    var id: Int {
        switch self {
        case .line(let line): line.id
        case .band(let band): band.id
        }
    }
}

private struct TranscriptSection: Identifiable {
    let id: Int
    let chapter: Chapter?
    let skipped: Bool
    let rows: [TranscriptRow]
}

private struct QuoteImage {
    let image: Image
}

private struct ChapterHeading: View {
    let chapter: Chapter
    let skipped: Bool
    let folded: Bool
    /// Folds or opens a skipped chapter; nil for one that plays.
    let toggle: (() -> Void)?
    let play: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(formatTime(chapter.start))
                .font(.meta(.caption))
                .foregroundStyle(Palette.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Text(chapter.displayTitle)
                    .font(.brandTitle(19, relativeTo: .headline))
                    .foregroundStyle(skipped ? Palette.secondary : Palette.text)
                    .lineLimit(2)
                if chapter.kind != .content {
                    HStack(spacing: 6) {
                        ChapterKindBadge(kind: chapter.kind)
                        if skipped {
                            Text("Skipped").font(.caption2).foregroundStyle(Palette.secondary)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            if let toggle {
                Button(action: toggle) {
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(folded ? 0 : 180))
                        .frame(width: 30, height: 30)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(folded ? "Show this chapter's lines" : "Hide this chapter's lines")
            }
            Button(action: play) {
                Image(systemName: "play.fill").font(.caption)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Play \(chapter.displayTitle)")
        }
        .padding(.vertical, 4)
        .padding(.horizontal, skipped ? 8 : 0)
        .background(skipped ? Palette.field.opacity(0.7) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .textCase(nil)
    }
}

// Scroll visibility and playback ticks update these small observers instead
// of reevaluating the transcript's complete section/row hierarchy each time.
@Observable private final class TranscriptViewport { var lines = Set<Int>() }

private struct TranscriptPlaybackObserver: View {
    @Environment(PlayerService.self) private var player
    let changed: (Double) -> Void
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onChange(of: player.time) { _, time in changed(time) }
            .onChange(of: player.current?.episodeID) { _, _ in changed(player.time) }
    }
}

private struct TranscriptJumpButton: View {
    let viewport: TranscriptViewport
    let currentLine: Int?
    let episodeID: String
    let hidden: Bool
    let jump: () -> Void
    @Environment(PlayerService.self) private var player
    var body: some View {
        if !hidden && TranscriptScrollBehavior.shouldShowJump(
            currentLine: currentLine, visibleLines: viewport.lines,
            episodeGUID: episodeID, playingGUID: player.current?.episodeID) {
            Button(action: jump) { Label("Now", systemImage: "location.fill") }
                .buttonStyle(.pill)
                .padding(.trailing, 16).padding(.bottom, 12)
        }
    }
}
