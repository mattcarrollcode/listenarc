import SwiftUI

/// The one episode row: artwork, the show as an eyebrow, the title in one
/// style, one monospaced line of metadata, and the readiness ring. Containers
/// add navigation, swipe actions, and context menus.
struct EpisodeRow: View {
    let episode: Episode
    var showsShow = true
    var artworkSize: CGFloat = 52
    /// Whether automatic preparation has promised this episode.
    var requested = false

    @Environment(Pipeline.self) private var pipeline
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let progress = pipeline.progress(for: episode.episodeID)?.value
        let readiness = Readiness.of(episode, progress: progress, requested: requested)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .center, spacing: Metrics.rowSpacing))
        layout {
            Artwork(url: episode.podcast?.artworkURL, size: artworkSize,
                    corner: Metrics.artworkRadius(for: artworkSize))
            VStack(alignment: .leading, spacing: 3) {
                if showsShow, let show = episode.podcast?.title {
                    Text(show).eyebrow().lineLimit(1)
                }
                Text(episode.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Palette.text)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                EpisodeMetaLine(episode: episode, readiness: readiness, progress: progress)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ReadyRing(readiness: readiness, size: 24)
        }
        .contentShape(Rectangle())
        .opacity(episode.isCompleted ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(readiness))
    }

    private func accessibilityText(_ readiness: Readiness) -> String {
        var parts = [episode.title]
        if showsShow, let show = episode.podcast?.title { parts.append(show) }
        parts.append(EpisodeMetaLine.spoken(episode: episode, readiness: readiness))
        return parts.joined(separator: ", ")
    }
}

/// "52 min · 3 ads · 9 ch", "Transcribing · 3 min left", or "Couldn't prepare".
struct EpisodeMetaLine: View {
    let episode: Episode
    let readiness: Readiness
    var progress: PipelineProgress?

    var body: some View {
        Text(Self.text(episode: episode, readiness: readiness, progress: progress))
            .font(.meta(.caption))
            .foregroundStyle(readiness == .needsRetry ? Palette.attention : Palette.secondary)
    }

    static func text(episode: Episode, readiness: Readiness,
                     progress: PipelineProgress? = nil) -> String {
        var parts: [String] = []
        switch readiness {
        case .ready:
            parts.append(timeText(episode))
            let ads = episode.activeAdSegments.count
            parts.append(ads == 0 ? "no ads" : "\(ads) ad\(ads == 1 ? "" : "s")")
            if !episode.chapters.isEmpty { parts.append("\(episode.chapters.count) ch") }
        case .preparing(let stages, let paused):
            parts.append(paused ? "Paused" : stages.current)
            if !paused, let left = Estimates.format(progress?.totalETA) {
                parts.append("\(left) left")
            }
        case .queued:
            parts.append(dateText(episode))
            parts.append(timeText(episode))
            parts.append("queued")
        case .notPrepared:
            parts.append(dateText(episode))
            parts.append(timeText(episode))
        case .needsRetry:
            parts.append("Couldn’t prepare")
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func spoken(episode: Episode, readiness: Readiness) -> String {
        switch readiness {
        case .ready:
            let ads = episode.activeAdSegments.count
            let chapters = episode.chapters.count
            return "Ready: \(ads) ad\(ads == 1 ? "" : "s"), \(chapters) chapter\(chapters == 1 ? "" : "s")"
        default:
            return readiness.accessibilityLabel
        }
    }

    private static func timeText(_ episode: Episode) -> String {
        if episode.isCompleted { return "played" }
        let remaining = episode.duration - episode.playPosition
        if episode.playPosition > 30, remaining > 60 {
            return "\(formatDurationShort(remaining)) left"
        }
        return formatDurationShort(episode.duration)
    }

    private static func dateText(_ episode: Episode) -> String {
        episode.pubDate.formatted(.dateTime.month(.abbreviated).day())
    }
}
