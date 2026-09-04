import SwiftUI
import SwiftData

struct TranscriptView: View {
    let episode: Episode

    @Environment(PlayerService.self) private var player
    @Environment(Pipeline.self) private var pipeline
    @State private var query = ""
    @State private var document = TranscriptDocument()
    @State private var currentLineIndex: Int?
    @State private var adSegmentRevision = 0
    @State private var sortedChapters: [Chapter] = []
    @State private var chapterSections: [TranscriptSection] = []
    @State private var isGeneratingChapters = false
    @State private var visibleLineIndices: Set<Int> = []
    @State private var capturedPlayhead: Double?
    @State private var didRestoreScroll = false
    @AppStorage(AppDefaults.transcriptChapterIndexExpandedKey)
    private var chapterIndexExpanded = true

    private var searching: Bool { !query.isEmpty }
    private var documentKey: String {
        "\(episode.episodeID):\(episode.transcriptJSON?.count ?? 0):\(adSegmentRevision)"
    }

    var body: some View {
        Group {
            if document.isEmpty {
                ContentUnavailableView {
                    Label("No transcript yet", systemImage: "text.quote")
                } description: {
                    Text("Download and process this episode to browse its transcript.")
                }
            } else {
                ScrollViewReader { proxy in
                    if searching {
                        searchList(using: proxy)
                    } else {
                        chapterList(using: proxy)
                    }
                }
            }
        }
        .navigationTitle("Transcript")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search transcript")
        .onAppear {
            if capturedPlayhead == nil,
               player.current?.episodeID == episode.episodeID {
                capturedPlayhead = player.time
            }
            updateCurrentLine()
        }
        .task(id: documentKey) {
            document = await TranscriptDocument.make(episode: episode)
            rebuildChapterSections()
            updateCurrentLine()
        }
        .task(id: episode.episodeID) {
            refreshChapters()
            guard episode.processing == .ready, sortedChapters.isEmpty else { return }
            isGeneratingChapters = true
            await pipeline.generateChaptersIfNeeded(episode)
            isGeneratingChapters = false
        }
        .onChange(of: player.time) { _, time in
            updateCurrentLine(at: time)
        }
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
        .onChange(of: document) { _, _ in
            rebuildChapterSections()
            updateCurrentLine()
        }
    }

    private func searchList(using proxy: ScrollViewProxy) -> some View {
        List {
            ForEach(matchingLines) { item in
                lineRow(item)
                    .id(TranscriptScrollID.line(item.line.id))
            }
        }
        .listStyle(.plain)
        .onAppear { restoreScrollIfNeeded(using: proxy) }
        .onChange(of: document) { _, _ in restoreScrollIfNeeded(using: proxy) }
        .onScrollTargetVisibilityChange(idType: TranscriptScrollID.self) { ids in
            visibleLineIndices = Set(ids.compactMap(\.lineIndex))
        }
        .overlay(alignment: .bottomTrailing) {
            jumpButton(using: proxy)
        }
    }

    private func chapterList(using proxy: ScrollViewProxy) -> some View {
        List {
            chapterIndex(using: proxy)

            ForEach(chapterSections) { section in
                if let chapter = section.chapter {
                    Section {
                        ForEach(section.lines) { item in
                            lineRow(item)
                                .id(TranscriptScrollID.line(item.line.id))
                        }
                    } header: {
                        Button {
                            play(at: chapter.start)
                        } label: {
                            HStack(spacing: 6) {
                                Text(chapter.title)
                                Spacer(minLength: 0)
                                Image(systemName: "play.fill")
                                    .font(.caption2)
                            }
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.primary)
                    }
                } else {
                    Section {
                        ForEach(section.lines) { item in
                            lineRow(item)
                                .id(TranscriptScrollID.line(item.line.id))
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .onAppear { restoreScrollIfNeeded(using: proxy) }
        .onChange(of: document) { _, _ in restoreScrollIfNeeded(using: proxy) }
        .onScrollTargetVisibilityChange(idType: TranscriptScrollID.self) { ids in
            visibleLineIndices = Set(ids.compactMap(\.lineIndex))
        }
        .overlay(alignment: .bottomTrailing) {
            jumpButton(using: proxy)
        }
    }

    @ViewBuilder
    private func chapterIndex(using proxy: ScrollViewProxy) -> some View {
        if !sortedChapters.isEmpty || isGeneratingChapters {
            Section {
                if isGeneratingChapters && sortedChapters.isEmpty {
                    Text("Generating chapters…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if chapterIndexExpanded {
                    ForEach(Array(sortedChapters.enumerated()), id: \.offset) { index, chapter in
                        let nextStart = index + 1 < sortedChapters.count
                            ? sortedChapters[index + 1].start
                            : episode.duration
                        ChapterIndexRow(
                            chapter: chapter,
                            duration: max(0, nextStart - chapter.start),
                            isCurrent: currentChapterIndex == index,
                            onSelect: { scrollToChapter(chapter, using: proxy) },
                            onPlay: { play(at: chapter.start) })
                            .id(TranscriptScrollID.chapter(index))
                    }
                } else {
                    Button {
                        chapterIndexExpanded = true
                    } label: {
                        Label("\(sortedChapters.count) chapters", systemImage: "list.number")
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                HStack {
                    Text("Chapters")
                    Spacer()
                    if !sortedChapters.isEmpty {
                        Button(chapterIndexExpanded ? "Collapse" : "Expand") {
                            chapterIndexExpanded.toggle()
                        }
                        .font(.caption)
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var matchingLines: [TranscriptLineItem] {
        document.lines.compactMap { line in
            guard line.text.localizedStandardContains(query) else { return nil }
            return TranscriptLineItem(line: line)
        }
    }

    private func rebuildChapterSections() {
        guard !sortedChapters.isEmpty else {
            chapterSections = [TranscriptSection(
                id: 0, chapter: nil,
                lines: document.lines.map(TranscriptLineItem.init))]
            return
        }

        var buckets = Array(
            repeating: [TranscriptLineItem](),
            count: sortedChapters.count + 1)
        var chapterIndex = -1
        for line in document.lines {
            while chapterIndex + 1 < sortedChapters.count,
                  sortedChapters[chapterIndex + 1].start <= line.start {
                chapterIndex += 1
            }
            buckets[chapterIndex + 1].append(TranscriptLineItem(line: line))
        }

        var sections: [TranscriptSection] = []
        if !buckets[0].isEmpty {
            sections.append(TranscriptSection(id: 0, chapter: nil, lines: buckets[0]))
        }
        for (index, chapter) in sortedChapters.enumerated()
        where !buckets[index + 1].isEmpty {
            sections.append(TranscriptSection(id: index + 1,
                                              chapter: chapter,
                                              lines: buckets[index + 1]))
        }
        chapterSections = sections
    }

    private var currentChapterIndex: Int? {
        guard let currentLineIndex,
              document.lines.indices.contains(currentLineIndex) else {
            return nil
        }
        let time = document.lines[currentLineIndex].start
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
        return lower > 0 ? lower - 1 : nil
    }

    private func lineRow(_ item: TranscriptLineItem) -> some View {
        TranscriptLineRow(line: item.line, isCurrent: item.line.id == currentLineIndex) {
            play(item.line)
        }
    }

    private func refreshChapters() {
        sortedChapters = episode.chapters.sorted { $0.start < $1.start }
        rebuildChapterSections()
        if sortedChapters.count > 12,
           UserDefaults.standard.object(
            forKey: AppDefaults.transcriptChapterIndexExpandedKey) == nil {
            chapterIndexExpanded = false
        }
    }

    private func updateCurrentLine(at time: Double? = nil) {
        let next = TranscriptScrollBehavior.currentLine(
            in: document,
            episodeGUID: episode.episodeID,
            playingGUID: player.current?.episodeID,
            time: time ?? player.time)
        if next != currentLineIndex { currentLineIndex = next }
    }

    private var shouldShowJumpToNow: Bool {
        !searching && TranscriptScrollBehavior.shouldShowJump(
            currentLine: currentLineIndex,
            visibleLines: visibleLineIndices,
            episodeGUID: episode.episodeID,
            playingGUID: player.current?.episodeID)
    }

    @ViewBuilder
    private func jumpButton(using proxy: ScrollViewProxy) -> some View {
        if shouldShowJumpToNow {
            Button("Jump to now", systemImage: "location.fill") {
                jumpToNow(using: proxy)
            }
            .font(.caption.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .padding(.trailing, 16)
            .padding(.bottom, 12)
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

    private func jumpToNow(using proxy: ScrollViewProxy) {
        guard let currentLineIndex else { return }
        scrollToLine(currentLineIndex, using: proxy)
    }

    private func scrollToChapter(_ chapter: Chapter, using proxy: ScrollViewProxy) {
        guard let index = document.lines.first(where: { $0.start >= chapter.start })?.id else {
            return
        }
        // The index row itself is intentionally a scroll-only affordance.
        scrollToLine(index, using: proxy)
    }

    private func scrollToLine(_ index: Int, using proxy: ScrollViewProxy? = nil) {
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            proxy?.scrollTo(TranscriptScrollID.line(index), anchor: .center)
        }
    }

    private func play(_ line: TranscriptDocument.Line) {
        if player.current?.episodeID != episode.episodeID {
            guard player.load(episode, autoplay: false) else { return }
        }
        player.seek(to: line.start)
        player.play()
    }

    private func play(at seconds: Double) {
        if player.current?.episodeID != episode.episodeID {
            guard player.load(episode, autoplay: false) else { return }
        }
        player.seek(to: seconds)
        player.play()
    }
}

private enum TranscriptScrollID: Hashable {
    case line(Int)
    case chapter(Int)

    var lineIndex: Int? {
        if case .line(let index) = self { return index }
        return nil
    }
}

private struct TranscriptLineItem: Identifiable {
    let line: TranscriptDocument.Line
    var id: Int { line.id }
}

private struct TranscriptSection: Identifiable {
    let id: Int
    let chapter: Chapter?
    let lines: [TranscriptLineItem]
}

private struct ChapterIndexRow: View {
    let chapter: Chapter
    let duration: Double
    let isCurrent: Bool
    let onSelect: () -> Void
    let onPlay: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(chapter.title)
                        .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                        .lineLimit(2)
                    Text("\(formatTime(chapter.start)) · \(formatDurationShort(duration))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            if isCurrent {
                Image(systemName: "waveform")
                    .font(.caption)
                    .foregroundStyle(.tint)
            }
            Button(action: onPlay) {
                Image(systemName: "play.fill")
                    .font(.caption)
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Play \(chapter.title)")
        }
    }
}

struct TranscriptLineRow: View {
    let line: TranscriptDocument.Line
    let isCurrent: Bool
    var isSelected = false
    let action: () -> Void
    @ScaledMetric(relativeTo: .caption2) private var timestampWidth = 44

    private var background: Color {
        if isSelected { return Color.accentColor.opacity(0.18) }
        if isCurrent { return Color.accentColor.opacity(0.08) }
        if line.isAd { return Color.orange.opacity(0.08) }
        return .clear
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "waveform")
                    .font(.caption)
                    .foregroundStyle(.tint)
                    .frame(width: 16, alignment: .center)
                    .opacity(isCurrent ? 1 : 0)
                Text(line.timestamp)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: timestampWidth, alignment: .leading)
                Text(line.text)
                    .font(.callout)
                    .foregroundStyle(line.isAd ? AnyShapeStyle(.secondary)
                                                : AnyShapeStyle(.primary))
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .listRowBackground(background)
    }
}
