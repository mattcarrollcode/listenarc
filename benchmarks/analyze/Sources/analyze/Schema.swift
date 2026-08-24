import Foundation
import FoundationModels

// ============================================================================
// Guided-generation schemas.
//
// DESIGN NOTE — why line IDs and not timestamps:
// The model is asked to return *line IDs*, never timestamps. Small models are
// unreliable at copying and doing arithmetic on "00:14:32"-style strings, and a
// hallucinated timestamp is unrecoverable. A line ID is a small integer that we
// can validate against the chunk we just sent, and we map ID -> exact timestamp
// ourselves from the transcript. This makes timestamp drift structurally
// impossible: the worst failure is picking the wrong line, which costs a few
// seconds, not a fabricated time.
// ============================================================================

// @Guide cannot annotate enum cases, so the per-category meanings live in the
// prompt instructions instead.
@Generable
enum AdCategory: String, Equatable, Codable {
    case hostReadSponsor
    case programmaticSpot
    case selfPromo
    case networkCrossPromo
}

@Generable
struct AdSpanOut: Equatable {
    @Guide(description: "Line ID where the advertisement starts")
    var startLine: Int
    @Guide(description: "Line ID where the advertisement ends (the last advertising line)")
    var endLine: Int
    @Guide(description: "Which kind of advertisement this is")
    var category: AdCategory
    @Guide(description: "Name of the advertiser, sponsor or promoted product")
    var advertiser: String
    @Guide(description: "How certain you are that this is advertising, from 0 to 100", .range(0...100))
    var confidence: Int
}

@Generable
struct AdsResult: Equatable {
    @Guide(description: "Every advertising break in this excerpt. Empty if there are none.",
           .maximumCount(6))
    var ads: [AdSpanOut]
}

@Generable
struct ChapterOut: Equatable {
    @Guide(description: "Line ID where this topic starts")
    var startLine: Int
    @Guide(description: "A short descriptive title for the topic, at most 8 words")
    var title: String
}

@Generable
struct ChaptersResult: Equatable {
    @Guide(description: "The distinct topics discussed in this excerpt, in order.",
           .maximumCount(6))
    var chapters: [ChapterOut]
}

/// Single-prompt variant, used to test whether chapters and ads are one
/// segmentation problem or two.
@Generable
struct CombinedResult: Equatable {
    @Guide(description: "The distinct topics discussed in this excerpt, in order.",
           .maximumCount(6))
    var chapters: [ChapterOut]
    @Guide(description: "Every advertising break in this excerpt. Empty if there are none.",
           .maximumCount(6))
    var ads: [AdSpanOut]
}
