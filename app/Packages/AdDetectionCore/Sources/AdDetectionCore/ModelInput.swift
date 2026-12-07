import Foundation

public enum StructureInputError: Error, Equatable, Sendable {
    case invalidConfiguration
    case invalidInput
    case invalidOutput
}

/// One transcript word as the model reads it. Offsets are Unicode scalars,
/// matching Python and fast-tokenizer offsets (not UTF-16).
public struct ModelWord: Codable, Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double
    public let charStart: Int
    public let charEnd: Int
    public let wordID: String
    public let segmentIndex: Int

    public init(text: String, start: Double, end: Double, charStart: Int,
                charEnd: Int, wordID: String, segmentIndex: Int) {
        self.text = text; self.start = start; self.end = end
        self.charStart = charStart; self.charEnd = charEnd
        self.wordID = wordID; self.segmentIndex = segmentIndex
    }
}

public struct ModelToken: Codable, Equatable, Sendable {
    public let id: Int32
    public let start: Int
    public let end: Int
    public let special: Bool
    public init(id: Int32, start: Int, end: Int, special: Bool = false) {
        self.id = id; self.start = start; self.end = end; self.special = special
    }
}

/// A span of the episode's tokens, padded to `size`.
public struct ModelWindow: Codable, Equatable, Sendable {
    public let start: Int
    public let end: Int
    public let size: Int
    public var count: Int { end - start }
}

/// Per-word logits for the ad decoder: ad, ad start, ad end.
public struct AdEvidence: Codable, Equatable, Sendable {
    public var adness: [Double]
    public var starts: [Double]
    public var ends: [Double]
    public init(adness: [Double], starts: [Double], ends: [Double]) {
        self.adness = adness; self.starts = starts; self.ends = ends
    }
    public func validate(count: Int) throws {
        guard [adness, starts, ends].allSatisfy({ $0.count == count && $0.allSatisfy(\.isFinite) }) else {
            throw StructureInputError.invalidOutput
        }
    }
}

public struct DetectedAdInterval: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var startScore: Double
    public var endScore: Double
    public var startUncertainty: Double
    public var endUncertainty: Double
    public init(start: Double, end: Double, startScore: Double, endScore: Double,
                startUncertainty: Double, endUncertainty: Double) {
        self.start = start; self.end = end; self.startScore = startScore; self.endScore = endScore
        self.startUncertainty = startUncertainty; self.endUncertainty = endUncertainty
    }
}

/// Windowing and token-to-word alignment, as `text_ads.windows` does them.
public enum ModelInput {
    public static func windows(tokenCount: Int, size: Int, overlap: Int) throws -> [ModelWindow] {
        guard tokenCount > 0, tokenCount <= Int(Int32.max), size > 0, overlap >= 0, overlap < size else {
            throw StructureInputError.invalidConfiguration
        }
        let final = max(0, tokenCount - size)
        var starts = [0]
        while starts.last! < final { starts.append(min(final, starts.last! + size - overlap)) }
        return starts.map { ModelWindow(start: $0, end: min(tokenCount, $0 + size), size: size) }
    }

    /// Each token's word: the one its characters overlap most.
    public static func align(tokens: [ModelToken], words: [ModelWord], textLength: Int) throws -> [Int?] {
        guard words.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start &&
            $0.charStart >= 0 && $0.charEnd > $0.charStart && $0.charEnd <= textLength }) else {
            throw StructureInputError.invalidInput
        }
        let ordered = zip(words, words.dropFirst()).allSatisfy { $0.charEnd <= $1.charStart }
        return try tokens.map { token in
            guard token.start >= 0, token.end >= token.start, token.end <= textLength else {
                throw StructureInputError.invalidInput
            }
            if token.special || token.start == token.end { return nil }
            var winner: Int?; var best = 0
            var first = 0
            if ordered {
                var upper = words.count
                while first < upper {
                    let mid = first + (upper - first) / 2
                    if words[mid].charEnd <= token.start { first = mid + 1 } else { upper = mid }
                }
            }
            for index in first..<words.count {
                if ordered && words[index].charStart >= token.end { break }
                let overlap = min(token.end, words[index].charEnd) - max(token.start, words[index].charStart)
                if overlap > best { winner = index; best = overlap }
            }
            return winner
        }
    }

    public static func sigmoid(_ value: Double) -> Double {
        if value >= 0 { return 1 / (1 + (value < 709 ? exp(-value) : 0)) }
        let e = value > -745 ? exp(value) : 0
        return e / (1 + e)
    }
}
