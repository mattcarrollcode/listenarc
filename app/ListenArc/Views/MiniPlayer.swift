import SwiftUI

/// The floating mini player at the bottom of every screen but the playing episode's. Tap to open Now Playing; long-press to stop.
struct MiniPlayer: View {
    @Environment(PlayerService.self) private var player
    @Environment(\.openNowPlaying) private var openNowPlaying

    var body: some View {
        if let episode = player.current {
            HStack(spacing: 10) {
                Artwork(url: episode.podcast?.artworkURL, size: 40, corner: 9)
                VStack(alignment: .leading, spacing: 6) {
                    Text(episode.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(1)
                    MiniProgressBar()
                }
                Button { player.toggle() } label: {
                    Image(systemName: player.playbackRequested ? "pause.fill" : "play.fill")
                        .font(.body.weight(.bold))
                        .foregroundStyle(Palette.onFill)
                        .frame(width: 40, height: 40)
                        .background(Palette.fill, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.playbackRequested ? "Pause" : "Play")
            }
            .padding(.horizontal, 12)
            .frame(height: 62)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
            .shadow(color: .black.opacity(0.14), radius: 14, y: 6)
            .contentShape(Rectangle())
            .onTapGesture { openNowPlaying() }
            .contextMenu {
                Button { openNowPlaying() } label: { Label("Open player", systemImage: "chevron.up") }
                Button(role: .destructive) { player.stop() } label: {
                    Label("Stop playback", systemImage: "stop.fill")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Open player") { openNowPlaying() }
        }
    }
}

/// The only mini-player part that observes the playhead.
private struct MiniProgressBar: View {
    @Environment(PlayerService.self) private var player

    var body: some View {
        let total = max(player.duration, player.current?.duration ?? 0, 1)
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.rule)
                Capsule().fill(Palette.tint)
                    .frame(width: geometry.size.width * min(1, max(0, player.time / total)))
            }
        }
        .frame(height: 3)
        .accessibilityHidden(true)
    }
}
