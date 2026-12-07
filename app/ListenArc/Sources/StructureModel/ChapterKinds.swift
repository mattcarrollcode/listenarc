import AdDetectionCore
import Foundation

enum StructureModelVersion {
    /// Every structure model artifact ID starts with this.
    static let prefix = "structure-"
    /// Exports name the detector; the model version is recorded beside it.
    static let detector = "structure-model"
}

extension ChapterKind {
    /// Shown for a chapter whose title is not written yet, and as its badge.
    var displayName: String {
        switch self {
        case .teaser: "Teaser"
        case .intro: "Intro"
        case .content: "Content"
        case .promo: "Promo"
        case .housekeeping: "Housekeeping"
        case .outro: "Outro"
        case .ad: "Ad"
        }
    }

    /// The timeline draws three groups, not seven colors.
    enum Group { case content, aroundTheShow, ad }

    var group: Group {
        switch self {
        case .content: .content
        case .ad: .ad
        case .teaser, .intro, .promo, .housekeeping, .outro: .aroundTheShow
        }
    }
}
