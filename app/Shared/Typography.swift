import SwiftUI
#if os(iOS)
import UIKit
#endif

/// The four type roles. Literata is bundled as three static instances
/// (display, title, and text optical sizes), subset to Latin, and every custom
/// style goes through `relativeTo:` so it follows Dynamic Type.
enum BrandFont {
    static let display = "LiterataDisplay-SemiBold"
    static let title = "LiterataTitle-SemiBold"
    static let text = "LiterataText-Regular"
    static let textItalic = "LiterataText-Italic"
}

extension Font {
    /// Large titles, first run, and share cards.
    static func brandDisplay(_ size: CGFloat = 34,
                             relativeTo style: Font.TextStyle = .largeTitle) -> Font {
        .custom(BrandFont.display, size: size, relativeTo: style)
    }

    /// The player's episode title, show headers, and chapter headings.
    static func brandTitle(_ size: CGFloat = 22,
                           relativeTo style: Font.TextStyle = .title2) -> Font {
        .custom(BrandFont.title, size: size, relativeTo: style)
    }

    /// Transcripts and show notes.
    static func reading(_ size: CGFloat = 17,
                        relativeTo style: Font.TextStyle = .body) -> Font {
        .custom(BrandFont.text, size: size, relativeTo: style)
    }

    static func readingItalic(_ size: CGFloat = 17,
                              relativeTo style: Font.TextStyle = .body) -> Font {
        .custom(BrandFont.textItalic, size: size, relativeTo: style)
    }

    /// Timestamps, durations, speeds, and counts: SF Mono, so digits line up.
    static func meta(_ style: Font.TextStyle = .caption) -> Font {
        .system(style, design: .monospaced)
    }
}

extension Text {
    /// The show name above an episode title.
    func eyebrow() -> some View {
        font(.caption2.weight(.semibold))
            .textCase(.uppercase)
            .tracking(0.6)
            .foregroundStyle(Palette.secondary)
    }
}

#if os(iOS)
@MainActor
enum BrandAppearance {
    /// Large navigation titles in Literata Display. UIKit's appearance proxy
    /// is the only way to reach them; the font scales with Dynamic Type at the
    /// size in effect when the bar is created.
    static func apply() {
        guard let base = UIFont(name: BrandFont.display, size: 34) else { return }
        let large = UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: base)
        let bar = UINavigationBar.appearance()
        var attributes = bar.largeTitleTextAttributes ?? [:]
        attributes[.font] = large
        attributes[.foregroundColor] = UIColor(named: "TextPrimary")
        bar.largeTitleTextAttributes = attributes
    }
}
#endif
