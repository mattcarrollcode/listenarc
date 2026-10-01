import SwiftUI

/// The one filled button: an ink capsule (near-white in dark mode). The
/// purple accent stays a minor note, so buttons do not use it.
struct BrandFilledButtonStyle: ButtonStyle {
    var fullWidth = true
    var small = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(small ? .footnote.weight(.semibold) : .body.weight(.semibold))
            .foregroundStyle(Palette.onFill)
            .padding(.horizontal, small ? 14 : 22)
            .padding(.vertical, small ? 7 : 14)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(Palette.fill, in: Capsule())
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

/// A round play or pause button, for cards and headers.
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
                .foregroundStyle(Palette.onFill)
                .frame(width: size, height: size)
                .background(Palette.fill, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "Pause" : "Play \(episode.title)")
    }
}
