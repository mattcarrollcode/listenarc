import SwiftUI

/// The one place chapter work explains itself: live progress while a run is
/// queued or going, and the durable reason with a retry once it stops. Empty
/// when chapters exist and nothing is happening.
struct ChapterStatusRow: View {
    let episode: Episode
    @Environment(Pipeline.self) private var pipeline

    var body: some View {
        let id = episode.episodeID
        switch pipeline.chapterWork.status(for: id) {
        case .running(let completed, let total)?:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(total > 0
                     ? "Finding chapters · \(completed) of \(total)"
                     : "Loading chapters…")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        case .queued?:
            Label("Waiting to find chapters", systemImage: "clock")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .paused?:
            Label("Paused — continues while charging or when you open ListenArc", systemImage: "pause.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        case nil:
            if let idle = ChapterStatusText.idle(
                for: episode, notice: pipeline.chapterWork.notices[id]) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(idle.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if let action = idle.action {
                        Button(action) {
                            pipeline.requestChapters(episode, retry: true)
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }
}

@MainActor
enum ChapterStatusText {
    struct Idle: Equatable {
        let message: String
        let action: String?
    }

    /// What to say when no run is queued or going.
    static func idle(for episode: Episode, notice: String?) -> Idle? {
        let hasExact = episode.chapters.contains { $0.source != .generated }
        guard !hasExact, episode.processing == .ready else { return nil }
        switch episode.chapterOutcomeValue {
        case .empty?:
            return Idle(message: "No chapters found in this episode.", action: "Try again")
        case .failed?:
            return Idle(message: "Chapters couldn't be generated from this transcript.",
                        action: "Try again")
        case .unavailable?:
            return Idle(message: notice ?? "Chapters need Apple Intelligence.",
                        action: "Try again")
        case .retryLater?:
            return Idle(message: "Chapter generation stopped early and will retry.",
                        action: "Try now")
        case .complete?:
            return nil
        case nil:
            return episode.chapters.isEmpty
                ? Idle(message: "Chapters haven't been generated yet.", action: "Find chapters")
                : nil
        }
    }
}
