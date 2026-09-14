import SwiftUI

/// The one filled button: a capsule in the tint (Fountain on paper,
/// Highlighter on ink) with the matching label color.
struct BrandFilledButtonStyle: ButtonStyle {
    var fullWidth = true
    var small = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(small ? .footnote.weight(.semibold) : .body.weight(.semibold))
            .foregroundStyle(Palette.onTint)
            .padding(.horizontal, small ? 14 : 22)
            .padding(.vertical, small ? 7 : 14)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(Palette.tint, in: Capsule())
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

extension ButtonStyle where Self == BrandFilledButtonStyle {
    static var brandFilled: BrandFilledButtonStyle { BrandFilledButtonStyle() }
    static var brandFilledCompact: BrandFilledButtonStyle { BrandFilledButtonStyle(fullWidth: false) }
    static var brandFilledSmall: BrandFilledButtonStyle {
        BrandFilledButtonStyle(fullWidth: false, small: true)
    }
}

/// A round play or pause button in the tint, for cards and headers.
struct PlayCircleButton: View {
    let episode: Episode
    var size: CGFloat = 40

    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app

    private var isCurrent: Bool { player.current?.episodeID == episode.episodeID }
    private var isPlaying: Bool { isCurrent && player.playbackRequested }

    var body: some View {
        Button {
            if isCurrent {
                player.toggle()
            } else if player.load(episode) {
                app.showingPlayer = true
            }
        } label: {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: size * 0.38, weight: .bold))
                .foregroundStyle(Palette.onTint)
                .frame(width: size, height: size)
                .background(Palette.tint, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "Pause" : "Play \(episode.title)")
    }
}
