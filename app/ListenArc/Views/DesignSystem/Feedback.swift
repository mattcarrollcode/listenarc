import SwiftUI

/// An inline notice on the screen a problem affects. It replaces modal
/// alerts for anything the person didn't just do.
struct Notice: View {
    let message: String
    var systemImage = "info.circle"
    var tint: Color = Palette.attention
    var actionTitle: String?
    var action: (() -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(Palette.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.borderless)
                }
            }
            Spacer(minLength: 0)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(Palette.secondary)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(14)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Palette.rule))
        .accessibilityElement(children: .combine)
    }
}

/// Every empty screen: the mark, one sentence, and one action.
struct EmptyState<Actions: View>: View {
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 14) {
            ArcMark()
                .frame(width: 112)
                .padding(.bottom, 6)
            Text(title)
                .font(.brandTitle(24))
                .foregroundStyle(Palette.text)
                .multilineTextAlignment(.center)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(Palette.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            actions
                .padding(.top, 4)
        }
        .padding(32)
        .frame(maxWidth: .infinity)
    }
}

extension EmptyState where Actions == EmptyView {
    init(title: String, message: String) {
        self.init(title: title, message: message) { EmptyView() }
    }
}

/// "Skipped 1:32 of ads · Undo", risen as the playhead lands.
struct SkipToast: View {
    let event: PlayerService.SkipEvent
    let undo: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image("GlyphArcSkip")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 22, height: 22)
                .foregroundStyle(Palette.accentOnInk)
                .accessibilityHidden(true)
            Text("Skipped \(SkipTypes.noun(event.kind)) · \(formatTime(max(0, event.to - event.from)))")
                .monospacedDigit()
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color(white: 0.95))
            Button("Undo", action: undo)
                .font(.subheadline.weight(.bold))
                .foregroundStyle(Palette.accentOnInk)
                .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(Palette.ink.opacity(0.92), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12)))
        .shadow(color: .black.opacity(0.3), radius: 12, y: 6)
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Undo", undo)
    }
}
