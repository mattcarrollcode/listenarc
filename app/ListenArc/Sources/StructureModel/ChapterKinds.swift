import AdDetectionCore
import Foundation

enum StructureModelVersion {
    /// Every structure model artifact ID starts with this.
    static let prefix = "structure-"
    /// Exports name the detector; the model version is recorded beside it.
    static let detector = "structure-model"
    /// Bumped when the app changes what the model reads. Analyses recorded
    /// without the current one are redone (`Episode.needsPreparation`).
    /// "words2": words carry their leading space, as in training.
    static let input = "words2"

    /// The version an episode's analysis records: the artifact and the input.
    static func analysis(_ artifact: String) -> String { "\(artifact)+\(input)" }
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
