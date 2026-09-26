import SwiftUI

/// The brand palette. Every color is a color set in `Assets.xcassets/Colors`
/// with light, dark, and high-contrast appearances, generated from
/// `brand/identity/make_brand_assets.py`. Views use these roles, never literals.
///
/// The one rule the palette encodes: Highlighter is a wash behind text on
/// paper and a stroke only on ink.
enum Palette {
    /// Screen background.
    static let ground = Color("Ground")
    /// Cards and raised rows.
    static let surface = Color("Surface")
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
    /// Fountain on paper, Highlighter on ink.
    static let tint = Color("AccentColor")
    /// Text and glyphs on a filled tint.
    static let onTint = Color("OnAccent")
}

extension ShapeStyle where Self == Color {
    static var brandSecondary: Color { Palette.secondary }
}
