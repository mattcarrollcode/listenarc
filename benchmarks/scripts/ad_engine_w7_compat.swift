import Foundation

/// The production engine is deliberately kept independent of SwiftData.  The
/// app's Models.swift also contains @Model types, so the benchmark supplies
/// only the two value types used by the exact production sources below.
struct TranscriptSegment: Codable, Sendable, Hashable {
    var start: Double
    var end: Double
    var text: String
}

enum SegmentSource: Int, Codable, Sendable {
    case detector = 0
    case user
    case model = 2
}
