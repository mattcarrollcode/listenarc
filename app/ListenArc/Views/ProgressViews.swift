import SwiftUI

/// The four-stage indicator. Every episode has to go through download →
/// transcribe → find ads → chapters, and the point of showing all four at once is that
/// the user can see the whole road, not just the step they're on.
struct PipelineStepsView: View {
    let progress: PipelineProgress
    var compact = false

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 5 : 9) {
            if !compact, progress.queuePosition != nil {
                Text(progress.currentLabel)
                    .font(.subheadline.weight(.semibold))
            } else if !compact, let total = Estimates.format(progress.totalETA) {
                HStack(spacing: 5) {
                    Text(progress.currentLabel).font(.subheadline.weight(.semibold))
                    Text("· about \(total) left")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            StageRow(index: 1, name: "Download", state: progress.download, compact: compact)
            StageRow(index: 2, name: "Transcribe", state: progress.transcribe, compact: compact)
            StageRow(index: 3, name: "Ads", state: progress.analyze, compact: compact)
            StageRow(index: 4, name: "Chapters", state: progress.chapters, compact: compact)
        }
    }
}

private struct StageRow: View {
    let index: Int
    let name: String
    let state: StageState
    let compact: Bool
    @ScaledMetric(relativeTo: .caption) private var nameWidth = 74
    @ScaledMetric(relativeTo: .caption2) private var statusWidth = 60

    private var tint: Color {
        switch state.phase {
        case .done: return Palette.ringDone
        case .active: return Palette.ringActive
        case .skipped: return Palette.secondary
        case .failed: return Palette.problem
        case .waiting: return Palette.hatch
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            marker
            if !compact {
                Text(name)
                    .font(.caption.weight(state.isActive ? .semibold : .regular))
                    .foregroundStyle(state.phase == .waiting ? .secondary : .primary)
                    .frame(width: nameWidth, alignment: .leading)
            }
            ProgressView(value: state.isDone ? 1 : state.fraction)
                .progressViewStyle(.linear)
                .tint(tint)
                .frame(height: 3)
            trailing
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(width: statusWidth, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var marker: some View {
        switch state.phase {
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.caption).foregroundStyle(Palette.ringDone)
        case .skipped:
            Image(systemName: "minus.circle").font(.caption).foregroundStyle(Palette.secondary)
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption).foregroundStyle(Palette.problem)
        case .active:
            Image(systemName: "\(index).circle.fill")
                .font(.caption).foregroundStyle(.tint)
        case .waiting:
            Image(systemName: "\(index).circle")
                .font(.caption).foregroundStyle(Palette.secondary)
        }
    }

    @ViewBuilder private var trailing: some View {
        if let message = state.message {
            Text(message)
        } else if state.isDone {
            Text("done")
        } else if let eta = Estimates.format(state.eta) {
            // A tilde marks a prediction rather than a measurement, so an
            // estimate that turns out wrong doesn't read as a broken timer.
            // "~<5s" reads badly; the "<" already conveys imprecision.
            Text(state.isEstimate && !eta.hasPrefix("<") ? "~\(eta)" : eta)
        } else if state.isActive {
            Text("\(Int(state.fraction * 100))%")
        } else {
            Text("—")
        }
    }
}

/// One-line version for dense lists.
struct PipelineInlineStatus: View {
    let progress: PipelineProgress

    var body: some View {
        HStack(spacing: 6) {
            if let failure = progress.failure {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(Palette.attention)
                Text(failure).lineLimit(1)
            } else if progress.queuePosition != nil {
                Text(progress.currentLabel)
            } else {
                ProgressView().controlSize(.mini)
                Text(progress.currentLabel)
                if let total = Estimates.format(progress.totalETA) {
                    Text("· \(total) left").foregroundStyle(.secondary)
                }
            }
        }
        .font(.caption2)
    }
}
