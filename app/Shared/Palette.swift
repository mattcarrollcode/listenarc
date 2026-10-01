import SwiftUI

/// The brand palette. Every color is a color set in `Assets.xcassets/Colors`
/// with light, dark, and high-contrast appearances, generated from
/// `brand/identity/make_brand_assets.py`. Views use these roles, never literals.
///
/// The rules the palette encodes: grounds and buttons are neutral, and the
/// purple accent (Highlighter, the tint) is used sparingly — toggles, rings,
/// the arc over skipped ads.
enum Palette {
    /// Screen background.
    static let ground = Color("Ground")
    /// Cards and raised rows.
    static let surface = Color("Surface")
    /// Search fields, secondary buttons and icon tiles.
    static let field = Color("Field")
    /// Filled buttons: ink on light grounds, near-white on dark.
    static let fill = Color("Fill")
    static let onFill = Color("OnFill")
    /// The accent where it sits on ink, in either appearance.
    static let accentOnInk = Color("AccentOnInk")
    static let text = Color("TextPrimary")
    /// Graphite: secondary text and metadata.
    static let secondary = Color("TextSecondary")
    static let rule = Color("Rule")
    /// Ad blocks, dividers, and rings still waiting.
    static let hatch = Color("Hatch")
    static let highlighter = Color("Highlighter")
    /// A highlighter behind text: translucent on paper, solid on ink.
    static let highlighterWash = Color("HighlighterWash")
    /// Text set on the highlighter wash.
    static let onHighlight = Color("OnHighlight")
    static let ink = Color("Ink")
    static let ringDone = Color("RingDone")
    static let ringActive = Color("RingActive")
    static let ringGlyph = Color("RingGlyph")
    /// Couldn't prepare, needs a retry.
    static let attention = Color("Attention")
    /// Destructive actions and real errors only.
    static let problem = Color("Problem")
    /// Dark purple on light grounds, neon purple on dark.
    static let tint = Color("AccentColor")
    /// Text and glyphs on a filled tint.
    static let onTint = Color("OnAccent")
}

extension ShapeStyle where Self == Color {
    static var brandSecondary: Color { Palette.secondary }
}
