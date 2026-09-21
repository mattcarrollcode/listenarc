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
                                .buttonStyle(.brandFilledCompact)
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
            Section {
                ForEach(section.rows) { row in
                    switch row {
                    case .line(let line):
                        lineRow(line).id(TranscriptScrollID.line(line.id))
                    case .band(let band):
                        AdBandRow(band: band, expanded: expandedBands.contains(band.id),
                                  skipping: player.skipAdsEnabled) {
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
                    ChapterHeading(chapter: chapter) { play(at: chapter.start) }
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
                .buttonStyle(.brandFilledSmall)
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
                                Text(chapter.title)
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
                            .accessibilityLabel("Play \(chapter.title)")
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
            built.append(TranscriptSection(
                id: index, chapter: index == 0 ? nil : sortedChapters[index - 1], rows: rows))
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

private struct AdBand: Identifiable, Equatable {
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
    let rows: [TranscriptRow]
}

private struct QuoteImage {
    let image: Image
}

private struct ChapterHeading: View {
    let chapter: Chapter
    let play: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(formatTime(chapter.start))
                .font(.meta(.caption))
                .foregroundStyle(Palette.secondary)
            Text(chapter.title)
                .font(.brandTitle(19, relativeTo: .headline))
                .foregroundStyle(Palette.text)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button(action: play) {
                Image(systemName: "play.fill").font(.caption)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Play \(chapter.title)")
        }
        .padding(.vertical, 4)
        .textCase(nil)
    }
}

struct TranscriptLineRow: View {
    let line: TranscriptDocument.Line
    let isCurrent: Bool
    var isSelected = false
    var selecting = false
    let action: () -> Void
    @ScaledMetric(relativeTo: .caption2) private var timestampWidth = 46

    var body: some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                if selecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? Palette.tint : Palette.hatch)
                }
                Text(line.timestamp)
                    .font(.meta(.caption2))
                    .foregroundStyle(Palette.secondary)
                    .frame(width: timestampWidth, alignment: .leading)
                Text(line.text)
                    .font(.reading(17))
                    .foregroundStyle(isCurrent ? Palette.onHighlight
                                     : (line.isAd ? Palette.secondary : Palette.text))
                    .padding(.horizontal, isCurrent ? 4 : 0)
                    .background {
                        if isCurrent {
                            RoundedRectangle(cornerRadius: 4).fill(Palette.highlighterWash)
                        }
                    }
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(rowBackground)
        .listRowSeparator(.hidden)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(selecting ? "Selects this line" : "Plays from this line")
    }

    @ViewBuilder private var rowBackground: some View {
        if isSelected {
            Palette.tint.opacity(0.14)
        } else if line.isAd && selecting {
            Hatch(color: Palette.hatch.opacity(0.35), spacing: 10, lineWidth: 3)
        } else {
            Color.clear
        }
    }
}

/// An ad, collapsed: "Ad · 1:32 · skipped", with its lines behind a tap.
private struct AdBandRow: View {
    let band: AdBand
    let expanded: Bool
    let skipping: Bool
    let onToggle: () -> Void
    let onNotAnAd: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image("GlyphArcSkip").renderingMode(.template)
                    .foregroundStyle(Palette.secondary)
                    .accessibilityHidden(true)
                Text("Ad")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Palette.text)
                Text("\(formatTime(band.end - band.start)) · \(skipping ? "skipped" : "not skipped")")
                    .font(.meta(.caption))
                    .foregroundStyle(Palette.secondary)
                Spacer(minLength: 0)
                Button("Not an ad", action: onNotAnAd)
                    .font(.footnote.weight(.semibold))
                    .buttonStyle(.borderless)
            }
            if expanded {
                ForEach(band.lines) { line in
                    Text(line.text)
                        .font(.reading(15))
                        .foregroundStyle(Palette.secondary)
                }
            }
        }
        .padding(12)
        .background {
            ZStack {
                Palette.surface
                Hatch(color: Palette.hatch.opacity(0.3), spacing: 10, lineWidth: 3)
            }
            .clipShape(RoundedRectangle(cornerRadius: Metrics.bandRadius, style: .continuous))
        }
        .overlay(RoundedRectangle(cornerRadius: Metrics.bandRadius, style: .continuous)
            .strokeBorder(Palette.rule))
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggle)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .accessibilityElement(children: .contain)
        .accessibilityHint(expanded ? "Hides the ad's lines" : "Shows the ad's lines")
    }
}

/// One detection in "Ads we found", with Not an ad or Restore.
private struct DetectedAdRow: View {
    let segment: AdSegment
    let onToggle: () -> Void
    let onAdjust: () -> Void

    private var rejected: Bool { segment.override == .notAnAd }

    private var detail: String {
        if rejected { return "Marked not an ad" }
        switch segment.source {
        case .model: return "\(formatTime(segment.duration)) · found by the model"
        case .user: return "\(formatTime(segment.duration)) · marked by you"
        default: return "\(formatTime(segment.duration)) · found in the transcript"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Hatch(color: rejected ? Palette.hatch.opacity(0.4) : Palette.secondary.opacity(0.7),
                  spacing: 5, lineWidth: 2)
                .frame(width: 28, height: 18)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text("\(formatTime(segment.start)) – \(formatTime(segment.end))")
                    .font(.meta(.subheadline))
                    .foregroundStyle(rejected ? Palette.secondary : Palette.text)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(Palette.secondary)
            }
            Spacer(minLength: 0)
            Button("Adjust", action: onAdjust)
                .font(.footnote.weight(.semibold))
                .buttonStyle(.bordered)
            Button(rejected ? "Restore" : "Not an ad", action: onToggle)
                .font(.footnote.weight(.semibold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A shareable quote: the lines in Literata on ink, with the show, episode,
/// timestamp, and mark. Rendered at 1080 px wide.
struct QuoteCard: View {
    let quote: String
    let show: String
    let episode: String
    let timestamp: String

    var body: some View {
        VStack(alignment: .leading, spacing: 26) {
            ArcMark(line: .white.opacity(0.85), hatch: .white.opacity(0.45),
                    arc: Palette.highlighter)
                .frame(width: 64)
            Text("\u{201C}\(quote)\u{201D}")
                .font(.custom(BrandFont.title, size: 30))
                .foregroundStyle(.white)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 5) {
                Text(show.uppercased())
                    .font(.system(size: 12, weight: .semibold))
                    .tracking(1.2)
                    .foregroundStyle(.white.opacity(0.65))
                Text(episode)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                Text(timestamp)
                    .font(.system(size: 14, weight: .medium, design: .monospaced))
                    .foregroundStyle(Palette.highlighter)
            }
            HStack {
                Spacer()
                Text("ListenArc")
                    .font(.custom(BrandFont.display, size: 18))
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
        .padding(44)
        .frame(width: 540, alignment: .leading)
        .background(Color(red: 0x1B / 255, green: 0x1F / 255, blue: 0x4B / 255))
    }
}


/// Review both edges against the actual audio without automatic skipping.
private struct AdBoundaryCorrectionSheet: View {
    let episode: Episode
    let segment: AdSegment
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(PlayerService.self) private var player
    @Environment(Pipeline.self) private var pipeline
    @State private var start: Double
    @State private var end: Double
    @State private var undo: AdBoundaryCorrection?
    @State private var previewEnd: Double?

    init(episode: Episode, segment: AdSegment) {
        self.episode = episode; self.segment = segment
        _start = State(initialValue: segment.start)
        _end = State(initialValue: segment.end)
    }

    private var valid: Bool {
        AdBoundaryCorrection.valid(start: start, end: end, duration: episode.duration)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Ad timing") {
                    Text("Listen around each edge, then adjust the times in seconds.")
                    HStack {
                        Text("Start")
                        TextField("Seconds", value: $start, format: .number.precision(.fractionLength(0...2)))
                            .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                    }
                    Stepper("Start: \(formatTime(start))", value: $start, in: 0...max(0, episode.duration), step: 0.5)
                    Button("Listen around start") { preview(start) }.disabled(!valid)
                    HStack {
                        Text("End")
                        TextField("Seconds", value: $end, format: .number.precision(.fractionLength(0...2)))
                            .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                    }
                    Stepper("End: \(formatTime(end))", value: $end, in: 0...max(0, episode.duration), step: 0.5)
                    Button("Listen around end") { preview(end) }.disabled(!valid)
                }
                Section {
                    Button("Save adjustment") { save() }
                        .disabled(!valid || (start == segment.start && end == segment.end))
                    if undo != nil { Button("Undo adjustment") { revert() } }
                } footer: {
                    Text("Your correction stays on this episode when it is prepared again.")
                }
            }
            .navigationTitle("Adjust ad")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onChange(of: player.time) { _, time in
                if let previewEnd, time >= previewEnd {
                    player.pause(); self.previewEnd = nil
                }
            }
            .onDisappear {
                if previewEnd != nil { player.pause() }
            }
        }
    }

    private func preview(_ edge: Double) {
        guard valid else { return }
        if player.current?.episodeID != episode.episodeID {
            guard player.load(episode, autoplay: false) else { return }
        }
        let stop = min(episode.duration, edge + 4)
        previewEnd = stop
        player.seek(to: max(0, edge - 4), suppressSkippingUntil: stop + 1)
        player.play()
    }

    private func changed() {
        player.refreshSegments()
        NotificationCenter.default.post(name: .listenArcEpisodeSegmentsDidChange, object: episode.episodeID)
    }

    private func save() {
        guard valid else { return }
        let change = AdBoundaryCorrection(segment: segment, episode: episode, start: start, end: end)
        context.insert(change.annotation)
        change.apply()
        if Persistence.save(context, operation: "Save ad boundary correction", pipeline: pipeline) {
            undo = change
            DiagnosticTraining.capture(episode: episode, subject: change.annotation.diagnosticID,
                action: "adjust", start: start, end: end, review: "boundary_adjust")
            changed()
        } else {
            change.restore(); context.delete(change.annotation)
        }
    }

    private func revert() {
        guard let change = undo else { return }
        // Save the segment first so a failed save can retain the correction.
        change.restore()
        context.delete(change.annotation)
        if Persistence.save(context, operation: "Undo ad boundary correction", pipeline: pipeline) {
            DiagnosticTraining.capture(episode: episode, subject: segment.diagnosticID,
                action: "revert", start: segment.start, end: segment.end, review: "boundary_adjust_undone")
            start = segment.start; end = segment.end; undo = nil; changed()
        } else {
            context.insert(change.annotation); change.apply()
        }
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
                .buttonStyle(.brandFilledSmall)
                .padding(.trailing, 16).padding(.bottom, 12)
        }
    }
}
