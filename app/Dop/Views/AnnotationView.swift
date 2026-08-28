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
    @State private var visibleRowIDs: Set<AnnotationDisplayRow.ID> = []
    @State private var didRestoreScroll = false

    private var documentKey: String {
        "\(episode.guid):\(episode.transcriptJSON?.count ?? 0):\(adSegmentRevision)"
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
            }
            if !selection.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Mark as ad") { markSelection() }
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
        .onAppear {
            if capturedPlayhead == nil, player.current?.guid == episode.guid {
                capturedPlayhead = player.time
            }
            updateCurrentLine()
        }
        .task(id: documentKey) {
            document = await TranscriptDocument.make(episode: episode)
            updateCurrentLine()
        }
        .onChange(of: player.time) { _, time in
            updateCurrentLine(at: time)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeSegmentsDidChange)) { note in
                guard note.object as? String == episode.guid else { return }
                adSegmentRevision &+= 1
            }
        .onChange(of: document) { _, _ in
            updateCurrentLine()
        }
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
                            TranscriptRow(
                                line: line,
                                isSelected: selection.contains(index),
                                isCurrent: line.id == currentLineIndex)
                                .contentShape(Rectangle())
                                .id(row.id)
                                .onTapGesture { tap(index) }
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
                visibleRowIDs = Set(ids)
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

    private var sortedSegments: [AdSegment] {
        episode.adSegments.sorted { $0.start < $1.start }
    }

    private var transcriptRows: [AnnotationDisplayRow] {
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
        return rows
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
        guard player.current?.guid == episode.guid,
              let currentLineIndex else { return false }
        return !visibleRowIDs.contains(.line(currentLineIndex))
    }

    private func updateCurrentLine(at time: Double? = nil) {
        guard player.current?.guid == episode.guid else {
            currentLineIndex = nil
            return
        }
        let next = document.lineIndex(at: time ?? player.time)
        if next != currentLineIndex { currentLineIndex = next }
    }

    private func restoreScrollIfNeeded(using proxy: ScrollViewProxy) {
        guard !didRestoreScroll, !document.isEmpty,
              player.current?.guid == episode.guid,
              let index = document.nearestLineIndex(
                at: capturedPlayhead ?? player.time) else {
            return
        }
        didRestoreScroll = true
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

        Persistence.save(context, operation: "Save ad annotation", pipeline: pipeline)
        player.refreshSegments()
        NotificationCenter.default.post(
            name: .listenArcEpisodeSegmentsDidChange, object: episode.guid)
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
        Persistence.save(context, operation: "Save not-an-ad annotation", pipeline: pipeline)
        player.refreshSegments()
        NotificationCenter.default.post(
            name: .listenArcEpisodeSegmentsDidChange, object: episode.guid)
    }
}

struct EpisodeDetailView: View {
    let episode: Episode
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Environment(\.modelContext) private var context
    @State private var showingTranscriptionConfirmation = false
    @State private var showingDownloadConfirmation = false

    private var live: EpisodeProgress? { pipeline.progress(for: episode.guid) }
    private var isQueued: Bool { episode.addedToQueueAt != nil }
    private var isReprocessing: Bool { pipeline.isRunning(episode.guid) }
    private var transcriptionEstimate: String {
        Estimates.format(Estimates.transcriptionSeconds(audioDuration: episode.duration))
            ?? "a few minutes"
    }
    private var playbackWarning: String {
        player.current?.guid == episode.guid ? " This will stop playback." : ""
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(episode.title).font(.headline)
                    Text(episode.pubDate, format: .dateTime.year().month().day())
                        .font(.caption).foregroundStyle(.secondary)
                    if !episode.subtitle.isEmpty {
                        Text(episode.subtitle).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                if episode.processing == .ready {
                    Text("Ready · \(episode.activeAdSegments.count) ads · \(episode.chapters.count) chapters · \(episode.isDownloaded ? "Downloaded" : "Streaming")")
                        .font(.subheadline.weight(.medium))
                } else {
                    let progress = live?.value ?? Pipeline.forecast(for: episode)
                    PipelineStepsView(progress: progress)
                        .padding(.vertical, 4)
                    if progress.failure != nil {
                        PipelineInlineStatus(progress: progress)
                    }
                    if episode.processing != .queued &&
                        !(live?.value.isWorking ?? false) {
                        Button {
                            BackgroundWork.prepareNow(episode, pipeline: pipeline)
                        } label: {
                            Label("Prepare episode", systemImage: "wand.and.sparkles")
                        }
                    }
                }
            } header: {
                Text("Preparation")
            } footer: {
                if episode.processing != .ready {
                    Text("Each episode is downloaded, transcribed on device, then scanned for ads. Times before a step starts are estimates.")
                }
            }

            Section {
                Button {
                    if player.load(episode) { app.showingPlayer = true }
                } label: { Label("Play", systemImage: "play.fill") }

                Button {
                    if isQueued {
                        EpisodeAutomation.removeFromQueue(
                            episode, context: context, pipeline: pipeline)
                    } else {
                        EpisodeAutomation.queue(episode, context: context,
                                                app: app, pipeline: pipeline)
                    }
                } label: {
                    Label(isQueued ? "Remove from queue" : "Add to queue",
                          systemImage: isQueued ? "minus.circle" : "text.append")
                }

                NavigationLink {
                    AnnotationView(episode: episode)
                } label: { Label("Ads and transcript", systemImage: "scissors") }

                NavigationLink {
                    TranscriptView(episode: episode)
                } label: { Label("Transcript & chapters", systemImage: "text.quote") }
            }

            Section {
                Button {
                    pipeline.reprocess(episode, from: .adDetection)
                } label: {
                    Label("Re-run ad detection", systemImage: "arrow.triangle.2.circlepath")
                }

                Button {
                    showingTranscriptionConfirmation = true
                } label: {
                    Label("Re-transcribe episode",
                          systemImage: "waveform.badge.magnifyingglass")
                }

                if episode.isDownloaded {
                    Button {
                        showingDownloadConfirmation = true
                    } label: {
                        Label("Re-download audio", systemImage: "arrow.down.circle")
                    }
                }
            } header: {
                Text("Reprocess")
            } footer: {
                Text("Your ad corrections are kept.")
            }
            .disabled(isReprocessing)
        }
        .navigationTitle("Episode")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Re-transcribe episode?",
            isPresented: $showingTranscriptionConfirmation,
            titleVisibility: .visible
        ) {
            Button("Re-transcribe", role: .destructive) {
                startReprocess(.transcription)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The transcript, ad detections, and chapters will be rebuilt. It takes about \(transcriptionEstimate).\(playbackWarning)")
        }
        .confirmationDialog(
            "Re-download audio?",
            isPresented: $showingDownloadConfirmation,
            titleVisibility: .visible
        ) {
            Button("Re-download", role: .destructive) {
                startReprocess(.download)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The downloaded audio and derived transcript data will be removed, then rebuilt.\(playbackWarning)")
        }
    }

    private func startReprocess(_ stage: ReprocessStage) {
        if stage != .adDetection, player.current?.guid == episode.guid {
            player.stop()
        }
        pipeline.reprocess(episode, from: stage)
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

private struct TranscriptRow: View {
    let line: TranscriptDocument.Line
    let isSelected: Bool
    let isCurrent: Bool

    private var background: Color {
        if isSelected { return Color.accentColor.opacity(0.18) }
        if line.isAd { return Color.orange.opacity(0.08) }
        return Color.clear
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "waveform")
                .font(.caption)
                .foregroundStyle(.tint)
                .frame(width: 16, alignment: .center)
                .opacity(isCurrent ? 1 : 0)
            Text(line.timestamp)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 44, alignment: .leading)
            Text(line.text)
                .font(.callout)
                .foregroundStyle(line.isAd ? AnyShapeStyle(.secondary)
                                            : AnyShapeStyle(.primary))
        }
        .listRowBackground(isCurrent ? Color.accentColor.opacity(0.08) : background)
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
    }

    enum Kind {
        case line(Int)
        case gap(Int, Int)
    }

    let id: ID
    let kind: Kind
}
