import SwiftData
import SwiftUI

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
                    .foregroundStyle(line.isAd && !isCurrent ? Palette.secondary : Palette.text)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, isCurrent ? 6 : 3)
            .padding(.horizontal, isCurrent ? 8 : 0)
            // The line playing now: a quiet field with a thin accent edge.
            .background {
                if isCurrent {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Palette.field)
                        .overlay(alignment: .leading) {
                            Capsule().fill(Palette.tint).frame(width: 3).padding(.vertical, 4)
                        }
                }
            }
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
struct AdBandRow: View {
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
struct DetectedAdRow: View {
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
struct AdBoundaryCorrectionSheet: View {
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
