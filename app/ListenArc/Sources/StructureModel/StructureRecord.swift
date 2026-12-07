import AdDetectionCore
import Foundation

/// The chapters of an episode's current analysis, stored on the episode
/// (`Episode.structureJSON`) so titles, publisher typing and skipping read
/// them without another model run.
struct StructureRecord: Codable, Equatable, Sendable {
    /// The model artifact that produced them.
    let modelVersion: String
    let textSHA256: String
    let chapters: [StructureChapter]

    static func decode(_ data: Data?) -> StructureRecord? {
        data.flatMap { try? JSONDecoder().decode(StructureRecord.self, from: $0) }
    }

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// The kind covering most of `start..<end`, for publisher and embedded
    /// chapters.
    func kind(covering start: Double, to end: Double, duration: Double) -> ChapterKind? {
        var seconds: [ChapterKind: Double] = [:]
        for (index, chapter) in chapters.enumerated() {
            let chapterEnd = index + 1 < chapters.count ? chapters[index + 1].start : duration
            let overlap = min(end, chapterEnd) - max(start, chapter.start)
            if overlap > 0 { seconds[chapter.kind, default: 0] += overlap }
        }
        return seconds.max { $0.value != $1.value ? $0.value < $1.value : $0.key.rawValue > $1.key.rawValue }?.key
    }
}
