import Foundation

public enum ModernBERTInferenceError: Error, Equatable, Sendable {
    case invalidConfiguration
    case invalidInput
    case invalidOutput
}

/// Unicode scalar offsets, matching Python/fast-tokenizer offsets (not UTF-16).
public struct ModernBERTWord: Codable, Equatable, Sendable {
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

public struct ModernBERTToken: Codable, Equatable, Sendable {
    public let id: Int32
    public let start: Int
    public let end: Int
    public let special: Bool
    public init(id: Int32, start: Int, end: Int, special: Bool = false) {
        self.id = id; self.start = start; self.end = end; self.special = special
    }
}

public struct ModernBERTWindow: Codable, Equatable, Sendable {
    public let start: Int
    public let end: Int
    public let size: Int
    public var count: Int { end - start }
    public var attentionMask: [Int32] { Array(repeating: 1, count: count) + Array(repeating: 0, count: size - count) }
    public var positionIDs: [Int32] { (start..<end).map(Int32.init) + Array(repeating: 0, count: size - count) }
    public var centerWeights: [Double] {
        if count == 1 { return [1] }
        let center = Double(start + end - 1) / 2
        let half = max(1, Double(count) / 2)
        return (start..<end).map { max(1e-6, 1 - abs(Double($0) - center) / (half + 1)) }
    }
}

public struct ModernBERTLogits: Codable, Equatable, Sendable {
    public var adness: [Double]
    public var starts: [Double]
    public var ends: [Double]
    public init(adness: [Double], starts: [Double], ends: [Double]) {
        self.adness = adness; self.starts = starts; self.ends = ends
    }
    public func validate(count: Int) throws {
        guard [adness, starts, ends].allSatisfy({ $0.count == count && $0.allSatisfy(\.isFinite) }) else {
            throw ModernBERTInferenceError.invalidOutput
        }
    }
}

public struct ModernBERTDenseDecoderConfig: Codable, Equatable, Sendable {
    public var adThreshold: Double
    public var extensionThreshold: Double
    public var bridgeGapSeconds: Double
    public var boundarySearchSeconds: Double
    enum CodingKeys: String, CodingKey {
        case adThreshold = "ad_threshold", extensionThreshold = "extension_threshold"
        case bridgeGapSeconds = "bridge_gap_seconds", boundarySearchSeconds = "boundary_search_seconds"
    }
    public init(adThreshold: Double = 0.7, extensionThreshold: Double = 0.4,
                bridgeGapSeconds: Double = 1, boundarySearchSeconds: Double = 2) {
        self.adThreshold = adThreshold; self.extensionThreshold = extensionThreshold
        self.bridgeGapSeconds = bridgeGapSeconds; self.boundarySearchSeconds = boundarySearchSeconds
    }
    public func validate() throws {
        guard [adThreshold, extensionThreshold, bridgeGapSeconds, boundarySearchSeconds].allSatisfy({ $0.isFinite && $0 >= 0 }),
              extensionThreshold <= adThreshold, adThreshold <= 1 else {
            throw ModernBERTInferenceError.invalidConfiguration
        }
    }
}

public struct ModernBERTDetectedInterval: Codable, Equatable, Sendable {
    public var start: Double
    public var end: Double
    public var startScore: Double
    public var endScore: Double
    public var startUncertainty: Double
    public var endUncertainty: Double
    enum CodingKeys: String, CodingKey {
        case start, end, startScore = "start_score", endScore = "end_score"
        case startUncertainty = "start_uncertainty", endUncertainty = "end_uncertainty"
    }
    public init(start: Double, end: Double, startScore: Double, endScore: Double,
                startUncertainty: Double, endUncertainty: Double) {
        self.start = start; self.end = end; self.startScore = startScore; self.endScore = endScore
        self.startUncertainty = startUncertainty; self.endUncertainty = endUncertainty
    }
}

/// The arithmetic shared by the app's Core ML adapter and parity replay.
public enum ModernBERTDenseInference {
    public static func windows(tokenCount: Int, size: Int, overlap: Int) throws -> [ModernBERTWindow] {
        guard tokenCount > 0, tokenCount <= Int(Int32.max), size > 0, overlap >= 0, overlap < size else {
            throw ModernBERTInferenceError.invalidConfiguration
        }
        let final = max(0, tokenCount - size)
        var starts = [0]
        while starts.last! < final { starts.append(min(final, starts.last! + size - overlap)) }
        return starts.map { ModernBERTWindow(start: $0, end: min(tokenCount, $0 + size), size: size) }
    }

    public static func align(tokens: [ModernBERTToken], words: [ModernBERTWord], textLength: Int) throws -> [Int?] {
        guard words.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start &&
            $0.charStart >= 0 && $0.charEnd > $0.charStart && $0.charEnd <= textLength }) else {
            throw ModernBERTInferenceError.invalidInput
        }
        let ordered = zip(words, words.dropFirst()).allSatisfy { $0.charEnd <= $1.charStart }
        return try tokens.map { token in
            guard token.start >= 0, token.end >= token.start, token.end <= textLength else {
                throw ModernBERTInferenceError.invalidInput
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

    /// Average window LOGITS before averaging subwords and applying temperature.
    public static func reconcile(windows: [ModernBERTWindow], outputs: [ModernBERTLogits],
                                 tokenCount: Int, alignment: [Int?], wordCount: Int) throws -> ModernBERTLogits {
        guard windows.count == outputs.count, tokenCount > 0, alignment.count == tokenCount,
              wordCount > 0, alignment.allSatisfy({ $0 == nil || (0..<wordCount).contains($0!) }) else {
            throw ModernBERTInferenceError.invalidOutput
        }
        var sums = Array(repeating: Array(repeating: 0.0, count: tokenCount), count: 3)
        var weights = Array(repeating: 0.0, count: tokenCount)
        for (window, output) in zip(windows, outputs) {
            guard window.start >= 0, window.end <= tokenCount, window.count > 0 else { throw ModernBERTInferenceError.invalidOutput }
            try output.validate(count: window.count)
            let heads = [output.adness, output.starts, output.ends]
            for (local, weight) in window.centerWeights.enumerated() {
                let global = window.start + local
                weights[global] += weight
                for head in 0..<3 { sums[head][global] += heads[head][local] * weight }
            }
        }
        guard weights.allSatisfy({ $0 > 0 }) else { throw ModernBERTInferenceError.invalidOutput }
        var result = Array(repeating: Array(repeating: 0.0, count: wordCount), count: 3)
        var counts = Array(repeating: 0, count: wordCount)
        for token in 0..<tokenCount {
            guard let word = alignment[token] else { continue }
            counts[word] += 1
            for head in 0..<3 { result[head][word] += sums[head][token] / weights[token] }
        }
        for word in 0..<wordCount where counts[word] > 0 {
            for head in 0..<3 { result[head][word] /= Double(counts[word]) }
        }
        return ModernBERTLogits(adness: result[0], starts: result[1], ends: result[2])
    }

    public static func calibratedAdness(_ logits: [Double], temperature: Double) throws -> [Double] {
        guard temperature.isFinite, temperature > 0, logits.allSatisfy(\.isFinite) else {
            throw ModernBERTInferenceError.invalidConfiguration
        }
        return logits.map { sigmoid($0 / temperature) }
    }

    public static func sigmoid(_ value: Double) -> Double {
        if value >= 0 { return 1 / (1 + (value < 709 ? exp(-value) : 0)) }
        let e = value > -745 ? exp(value) : 0
        return e / (1 + e)
    }

    /// Ports decoding.decode_intervals including its boundary score contract:
    /// values in [0,1] pass through; other finite values are treated as logits.
    public static func decode(words: [ModernBERTWord], adness: [Double], starts: [Double], ends: [Double],
                              config: ModernBERTDenseDecoderConfig = .init(), duration: Double? = nil,
                              known: [Bool]? = nil) throws -> [ModernBERTDetectedInterval] {
        try config.validate()
        let count = words.count
        let known = known ?? Array(repeating: true, count: count)
        let duration = duration ?? words.last?.end ?? 0
        guard count > 0, [adness.count, starts.count, ends.count, known.count].allSatisfy({ $0 == count }),
              duration.isFinite, duration > 0, duration >= words.last!.end,
              words.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                  $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.start < $0.end &&
                  $0.charStart >= 0 && $0.charEnd > $0.charStart }),
              zip(words, words.dropFirst()).allSatisfy({ $0.start <= $1.start }),
              adness.allSatisfy({ $0.isFinite && (0...1).contains($0) }),
              starts.allSatisfy(\.isFinite), ends.allSatisfy(\.isFinite) else { throw ModernBERTInferenceError.invalidInput }
        func boundary(_ x: Double) -> Double { (0...1).contains(x) ? x : 1 / (1 + exp(-max(-700, min(700, x)))) }
        let starts = starts.map(boundary), ends = ends.map(boundary)
        var occupied = Array(repeating: false, count: count)
        // Equivalent linear scan of extension components containing any seed.
        var index = 0
        while index < count {
            if !known[index] || adness[index] < config.extensionThreshold { index += 1; continue }
            let begin = index
            var seeded = false
            while index < count && known[index] && adness[index] >= config.extensionThreshold {
                seeded = seeded || adness[index] >= config.adThreshold
                index += 1
            }
            if seeded { for position in begin..<index { occupied[position] = true } }
        }
        var runs: [(Int, Int)] = []
        index = 0
        while index < count {
            if !occupied[index] { index += 1; continue }
            let begin = index
            while index + 1 < count && occupied[index + 1] { index += 1 }
            if let prior = runs.last,
               words[begin].start - words[prior.1].end <= config.bridgeGapSeconds,
               ((prior.1 + 1)..<begin).allSatisfy({ known[$0] && adness[$0] >= config.extensionThreshold }) {
                runs[runs.count - 1] = (prior.0, index)
            } else { runs.append((begin, index)) }
            index += 1
        }
        var result: [ModernBERTDetectedInterval] = []
        for (begin, end) in runs {
            var left = begin, right = end
            for i in begin...end {
                if abs(words[i].start - words[begin].start) <= config.boundarySearchSeconds && starts[i] > starts[left] { left = i }
            }
            // Iterate ascending, replacing ties, for the latest end peak.
            let candidates = (begin...end).filter { abs(words[$0].end - words[end].end) <= config.boundarySearchSeconds }
            right = candidates.first!
            for i in candidates where ends[i] >= ends[right] { right = i }
            var start = max(0, min(duration, words[left].start)), finish = max(0, min(duration, words[right].end))
            if finish <= start { start = words[begin].start; finish = words[end].end }
            if finish <= start { continue }
            let interval = ModernBERTDetectedInterval(start: start, end: finish, startScore: starts[left], endScore: ends[right],
                startUncertainty: words[left].end - words[left].start, endUncertainty: words[right].end - words[right].start)
            if let prior = result.last, interval.start <= prior.end {
                result[result.count - 1] = ModernBERTDetectedInterval(start: prior.start, end: max(prior.end, interval.end),
                    startScore: max(prior.startScore, interval.startScore), endScore: max(prior.endScore, interval.endScore),
                    startUncertainty: prior.startUncertainty,
                    endUncertainty: interval.end >= prior.end ? interval.endUncertainty : prior.endUncertainty)
            } else { result.append(interval) }
        }
        return result
    }
}
