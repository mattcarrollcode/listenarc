import SwiftUI
import SwiftData

/// Annotation happens on the transcript, not the timeline: tapping the first
/// and last line of an ad is faster and more accurate than dragging time
/// handles, and it lands on exactly the segment granularity the detector
/// reasons about (plans/MVP.md §5).
struct AnnotationView: View {
    let episode: Episode
    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(Pipeline.self) private var pipeline
    @State private var selection: Set<Int> = []
    @State private var expandedGaps: Set<Int> = []
    @State private var fullyExpanded = false
    @State private var capturedPlayhead: Double?
    @State private var document = TranscriptDocument()
    @State private var currentLineIndex: Int?
    @State private var adSegmentRevision = 0
    @State private var visibleLineIndices: Set<Int> = []
    @State private var didRestoreScroll = false
    @State private var sortedSegments: [AdSegment] = []
    @State private var transcriptRows: [AnnotationDisplayRow] = []

    private var documentKey: String {
        "\(episode.episodeID):\(episode.transcriptJSON?.count ?? 0):\(adSegmentRevision)"
    }

    var body: some View {
        Group {
            if document.isEmpty {
                ContentUnavailableView {
                    Label("No transcript yet", systemImage: "text.quote")
                } description: {
                    Text("Download and process this episode to annotate its ads.")
                }
            } else {
                transcriptList
            }
        }
        .navigationTitle("Ads")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Expand full transcript") {
                        fullyExpanded = true
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Transcript actions")
            }
            if !selection.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Mark as ad") { markSelection() }
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
        .onAppear {
            if capturedPlayhead == nil,
               player.current?.episodeID == episode.episodeID {
                capturedPlayhead = player.time
            }
            updateCurrentLine()
        }
        .task(id: documentKey) {
            document = await TranscriptDocument.make(episode: episode)
            rebuildPresentation()
            updateCurrentLine()
        }
        .onChange(of: player.time) { _, time in
            updateCurrentLine(at: time)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeSegmentsDidChange)) { note in
                guard note.object as? String == episode.episodeID else { return }
                adSegmentRevision &+= 1
                rebuildPresentation()
            }
        .onChange(of: document) { _, _ in
            rebuildPresentation()
            updateCurrentLine()
        }
        .onChange(of: fullyExpanded) { _, _ in rebuildPresentation() }
        .onChange(of: expandedGaps) { _, _ in rebuildPresentation() }
    }

    private var transcriptList: some View {
        ScrollViewReader { proxy in
            List {
                Section {
                    ForEach(sortedSegments) { segment in
                        DetectedRow(segment: segment) {
                            toggle(segment)
                        }
                    }
                } header: {
                    Text("Detected — engine output")
                } footer: {
                    Text("Tap transcript lines below to mark an ad we missed.")
                }

                Section("Transcript") {
                    ForEach(transcriptRows) { row in
                        switch row.kind {
                        case .line(let index):
                            let line = document.lines[index]
                            TranscriptLineRow(
                                line: line,
                                isCurrent: line.id == currentLineIndex,
                                isSelected: selection.contains(index)) {
                                    tap(index)
                                }
                                .id(row.id)
                        case .gap(let start, let end):
                            Button {
                                expandedGaps.insert(start)
                            } label: {
                                let count = end - start + 1
                                Text("＋ \(count) lines · \(document.lines[start].timestamp) – \(document.lines[end].timestamp)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 5)
                            }
                            .buttonStyle(.plain)
                            .id(row.id)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .onAppear { restoreScrollIfNeeded(using: proxy) }
            .onChange(of: document) { _, _ in
                restoreScrollIfNeeded(using: proxy)
            }
            .onScrollTargetVisibilityChange(idType: AnnotationDisplayRow.ID.self) { ids in
                visibleLineIndices = Set(ids.compactMap(\.lineIndex))
            }
            .overlay(alignment: .bottomTrailing) {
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
        }
    }

    private func rebuildPresentation() {
        sortedSegments = episode.adSegments.sorted { $0.start < $1.start }
        var rows: [AnnotationDisplayRow] = []
        let windows = visibilityWindows
        var index = 0
        while index < document.lines.count {
            if isVisible(index, in: windows) {
                rows.append(AnnotationDisplayRow(id: .line(index), kind: .line(index)))
                index += 1
                continue
            }

            let start = index
            while index < document.lines.count && !isVisible(index, in: windows) {
                index += 1
            }
            let end = index - 1
            let count = end - start + 1
            if fullyExpanded || count <= 3 || expandedGaps.contains(start) {
                for lineIndex in start...end {
                    rows.append(AnnotationDisplayRow(id: .line(lineIndex),
                                                     kind: .line(lineIndex)))
                }
            } else {
                rows.append(AnnotationDisplayRow(id: .gap(start),
                                                 kind: .gap(start, end)))
            }
        }
        transcriptRows = rows
    }

    private func isVisible(_ index: Int, in windows: [TranscriptWindow]) -> Bool {
        let line = document.lines[index]
        return windows.contains {
            line.end >= $0.start && line.start <= $0.end
        }
    }

    private var visibilityWindows: [TranscriptWindow] {
        var windows = episode.adSegments.compactMap { segment -> TranscriptWindow? in
            guard segment.start.isFinite, segment.end.isFinite,
                  segment.end >= segment.start else { return nil }
            return TranscriptWindow(start: segment.start - 60,
                                    end: segment.end + 60)
        }
        if let capturedPlayhead {
            windows.append(TranscriptWindow(start: capturedPlayhead - 60,
                                            end: capturedPlayhead + 60))
        }
        return windows
    }

    private var shouldShowJumpToNow: Bool {
        TranscriptScrollBehavior.shouldShowJump(
            currentLine: currentLineIndex,
            visibleLines: visibleLineIndices,
            episodeGUID: episode.episodeID,
            playingGUID: player.current?.episodeID)
    }

    private func updateCurrentLine(at time: Double? = nil) {
        let next = TranscriptScrollBehavior.currentLine(
            in: document,
            episodeGUID: episode.episodeID,
            playingGUID: player.current?.episodeID,
            time: time ?? player.time)
        if next != currentLineIndex { currentLineIndex = next }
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
        guard let index = currentLineIndex else { return }
        if let gap = transcriptRows.first(where: {
            if case .gap(let start, let end) = $0.kind {
                return (start...end).contains(index)
            }
            return false
        }), case .gap(let start, _) = gap.kind {
            expandedGaps.insert(start)
            // The expanded rows have to exist before the proxy can find them.
            Task { @MainActor in scrollToLine(index, using: proxy) }
        } else {
            scrollToLine(index, using: proxy)
        }
    }

    private func scrollToLine(_ index: Int, using proxy: ScrollViewProxy) {
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            proxy.scrollTo(AnnotationDisplayRow.ID.line(index), anchor: .center)
        }
    }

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

        let annotation = Annotation(start: start, end: end, kind: "missed_ad")
        annotation.episode = episode
        context.insert(annotation)

        let segment = AdSegment(start: start, end: end, evidence: ["user annotation"],
                                source: .user)
        segment.episode = episode
        context.insert(segment)

        if Persistence.save(context, operation: "Save ad annotation", pipeline: pipeline) {
            DiagnosticTraining.capture(episode: episode, subject: annotation.diagnosticID,
                action: "create", start: start, end: end, review: "missed_ad")
        }
        player.refreshSegments()
        NotificationCenter.default.post(
            name: .listenArcEpisodeSegmentsDidChange, object: episode.episodeID)
        selection = []
    }

    private func toggle(_ segment: AdSegment) {
        if segment.override == .notAnAd {
            segment.override = .none
        } else {
            segment.override = .notAnAd
            let annotation = Annotation(start: segment.start, end: segment.end,
                                        kind: "not_an_ad")
            annotation.episode = episode
            context.insert(annotation)
        }
        if Persistence.save(context, operation: "Save not-an-ad annotation", pipeline: pipeline) {
            DiagnosticTraining.capture(episode: episode, subject: segment.diagnosticID,
                action: segment.override == .none ? "revert" : "reject",
                start: segment.start, end: segment.end,
                review: segment.override == .none ? "untouched" : "not_an_ad")
        }
        player.refreshSegments()
        NotificationCenter.default.post(
            name: .listenArcEpisodeSegmentsDidChange, object: episode.episodeID)
    }
}

private struct DetectedRow: View {
    let segment: AdSegment
    let onToggle: () -> Void

    private var rejected: Bool { segment.override == .notAnAd }
    private var isModel: Bool { segment.source == .model }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isModel ? "sparkles" : (rejected ? "xmark.circle" : "scissors"))
                .foregroundStyle(rejected ? AnyShapeStyle(.secondary)
                                          : AnyShapeStyle(isModel ? Color.secondary : Color.orange))
            VStack(alignment: .leading, spacing: 2) {
                Text(formatTime(segment.start) + " – " + formatTime(segment.end))
                    .font(.caption.weight(.medium).monospacedDigit())
                if isModel {
                    Text("Model · engine candidate")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if let first = segment.evidence.first {
                    Text("\u{201C}" + first + "\u{201D}")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Button(rejected ? "Restore" : "Not an ad", action: onToggle)
                .font(.caption.weight(.medium))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
        }
    }
}

private struct TranscriptWindow {
    let start: Double
    let end: Double
}

private struct AnnotationDisplayRow: Identifiable {
    enum ID: Hashable {
        case line(Int)
        case gap(Int)

        var lineIndex: Int? {
            if case .line(let index) = self { return index }
            return nil
        }
    }

    enum Kind {
        case line(Int)
        case gap(Int, Int)
    }

    let id: ID
    let kind: Kind
}
