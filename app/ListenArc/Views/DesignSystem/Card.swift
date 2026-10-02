import SwiftUI

extension View {
    /// A raised surface with the shared corner radius: Home's sections, the
    /// episode page, notices inside the player.
    func card(padding: EdgeInsets = EdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)) -> some View {
        self.padding(padding)
            .background(Palette.surface,
                        in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
    }
}

/// The small label over a group: "PLAYLISTS", with an optional action.
struct SectionLabel<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center) {
            Text(title).eyebrow()
            Spacer()
            trailing
        }
        .padding(.horizontal, 4)
    }
}

extension SectionLabel where Trailing == EmptyView {
    init(title: String) {
        self.init(title: title) { EmptyView() }
    }
}

/// Rows inside a card, separated by hairlines.
struct DividedRows<Item: Identifiable, Row: View>: View {
    let items: [Item]
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                row(item)
                if index < items.count - 1 { Divider().overlay(Palette.rule) }
            }
        }
    }
}
