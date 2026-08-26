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
    @State private var selection: Set<Int> = []
    @State private var expandedGaps: Set<Int> = []
    @State private var fullyExpanded = false
    @State private var capturedPlayhead: Double?
    @AppStorage("skipModelBlocks") private var skipModelBlocks = false

    private var segments: [TranscriptSegment] { transcriptSegments(episode) }

    var body: some View {
        Group {
            if segments.isEmpty {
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
            guard capturedPlayhead == nil,
                  player.current?.guid == episode.guid else { return }
            capturedPlayhead = player.time
        }
    }

    private var transcriptList: some View {
        List {
            Section {
                ForEach(sortedSegments) { segment in
                    DetectedRow(segment: segment, skipModelBlocks: skipModelBlocks) {
                        toggle(segment)
                    }
                }
            } header: {
                Text("Detected — \(AdDetector.version)")
            } footer: {
                Text("Tap transcript lines below to mark an ad we missed.")
            }

            Section("Transcript") {
                ForEach(transcriptRows) { row in
                    switch row.kind {
                    case .line(let index):
                        let line = segments[index]
                        TranscriptRow(line: line,
                                      isAd: isAd(line),
                                      isSelected: selection.contains(index),
                                      isCurrent: isCurrent(line))
                            .contentShape(Rectangle())
                            .onTapGesture { tap(index) }
                    case .gap(let start, let end):
                        Button {
                            expandedGaps.insert(start)
                        } label: {
                            let count = end - start + 1
                            Text("＋ \(count) lines · \(formatTime(segments[start].start)) – \(formatTime(segments[end].end))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 5)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .listStyle(.plain)
    }

    private var sortedSegments: [AdSegment] {
        episode.adSegments.sorted { $0.start < $1.start }
    }

    private func isAd(_ line: TranscriptSegment) -> Bool {
        episode.activeAdSegments.contains {
            line.start >= $0.start - 0.01 && line.end <= $0.end + 0.01
        }
    }

    private func isCurrent(_ line: TranscriptSegment) -> Bool {
        player.current?.guid == episode.guid &&
        line.start <= player.time && player.time < line.end
    }

    private var transcriptRows: [AnnotationDisplayRow] {
        var rows: [AnnotationDisplayRow] = []
        var index = 0
        while index < segments.count {
            if isVisible(index) {
                rows.append(AnnotationDisplayRow(id: index, kind: .line(index)))
                index += 1
                continue
            }

            let start = index
            while index < segments.count && !isVisible(index) { index += 1 }
            let end = index - 1
            let count = end - start + 1
            if fullyExpanded || count <= 3 || expandedGaps.contains(start) {
                for lineIndex in start...end {
                    rows.append(AnnotationDisplayRow(id: lineIndex,
                                                     kind: .line(lineIndex)))
                }
            } else {
                rows.append(AnnotationDisplayRow(id: start, kind: .gap(start, end)))
            }
        }
        return rows
    }

    private func isVisible(_ index: Int) -> Bool {
        let line = segments[index]
        return visibilityWindows.contains {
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
              low < segments.count, high < segments.count else { return }
        let start = segments[low].start
        let end = segments[high].end

        let annotation = Annotation(start: start, end: end, kind: "missed_ad")
        annotation.episode = episode
        context.insert(annotation)

        let segment = AdSegment(start: start, end: end, evidence: ["user annotation"],
                                source: .user)
        segment.episode = episode
        context.insert(segment)

        try? context.save()
        player.refreshSegments()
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
        try? context.save()
        player.refreshSegments()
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

    private var live: PipelineProgress? { pipeline.progress(for: episode.guid) }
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
                PipelineStepsView(progress: live ?? Pipeline.forecast(for: episode))
                    .padding(.vertical, 4)
                if episode.processing != .ready && !(live?.isWorking ?? false) {
                    Button {
                        pipeline.process(episode)
                    } label: {
                        Label("Prepare episode", systemImage: "wand.and.sparkles")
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
                        EpisodeAutomation.removeFromQueue(episode, context: context)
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
    let skipModelBlocks: Bool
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
                    Text(skipModelBlocks ? "Model · skipped" : "Model · not skipped")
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
    let line: TranscriptSegment
    let isAd: Bool
    let isSelected: Bool
    let isCurrent: Bool

    private var background: Color {
        if isSelected { return Color.accentColor.opacity(0.18) }
        if isAd { return Color.orange.opacity(0.08) }
        return Color.clear
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "waveform")
                .font(.caption)
                .foregroundStyle(.tint)
                .frame(width: 16, alignment: .center)
                .opacity(isCurrent ? 1 : 0)
            Text(formatTime(line.start))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 44, alignment: .leading)
            Text(line.text)
                .font(.callout)
                .foregroundStyle(isAd ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        }
        .listRowBackground(isCurrent ? Color.accentColor.opacity(0.08) : background)
    }
}

private struct TranscriptWindow {
    let start: Double
    let end: Double
}

private struct AnnotationDisplayRow: Identifiable {
    enum Kind {
        case line(Int)
        case gap(Int, Int)
    }

    let id: Int
    let kind: Kind
}
