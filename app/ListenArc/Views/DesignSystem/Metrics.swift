import SwiftUI

/// Spacing on an 8 pt grid, and the few radii the app uses.
enum Metrics {
    static let gutter: CGFloat = 16
    static let rowSpacing: CGFloat = 12
    static let sectionSpacing: CGFloat = 28
    static let cardRadius: CGFloat = 18
    static let bandRadius: CGFloat = 10

    /// Continuous corners that grow with the artwork: 12, 16, then 22.
    static func artworkRadius(for size: CGFloat) -> CGFloat {
        switch size {
        case ..<80: 12
        case ..<200: 16
        default: 22
        }
    }
}
