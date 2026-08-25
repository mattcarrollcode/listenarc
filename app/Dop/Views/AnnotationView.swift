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
            if !selection.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Mark as ad") { markSelection() }
                        .font(.subheadline.weight(.semibold))
                }
            }
        }
    }

    private var transcriptList: some View {
        List {
            Section {
                ForEach(sortedSegments) { segment in
                    DetectedRow(segment: segment) { toggle(segment) }
                }
            } header: {
                Text("Detected — \(AdDetector.version)")
            } footer: {
                Text("Tap transcript lines below to mark an ad we missed.")
            }

            Section("Transcript") {
                ForEach(Array(segments.enumerated()), id: \.offset) { index, line in
                    TranscriptRow(line: line,
                                  isAd: isAd(line),
                                  isSelected: selection.contains(index))
                        .contentShape(Rectangle())
                        .onTapGesture { tap(index) }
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

    private var live: PipelineProgress? { pipeline.progress(for: episode.guid) }
    private var isQueued: Bool { episode.addedToQueueAt != nil }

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
            }
        }
        .navigationTitle("Episode")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DetectedRow: View {
    let segment: AdSegment
    let onToggle: () -> Void

    private var rejected: Bool { segment.override == .notAnAd }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: rejected ? "xmark.circle" : "scissors")
                .foregroundStyle(rejected ? AnyShapeStyle(.secondary)
                                          : AnyShapeStyle(Color.orange))
            VStack(alignment: .leading, spacing: 2) {
                Text(formatTime(segment.start) + " – " + formatTime(segment.end))
                    .font(.caption.weight(.medium).monospacedDigit())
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

    private var background: Color {
        if isSelected { return Color.accentColor.opacity(0.18) }
        if isAd { return Color.orange.opacity(0.08) }
        return Color.clear
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(formatTime(line.start))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 44, alignment: .leading)
            Text(line.text)
                .font(.callout)
                .foregroundStyle(isAd ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
        }
        .listRowBackground(background)
    }
}
