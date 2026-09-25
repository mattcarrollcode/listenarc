import AdDetectionCore
import Foundation

/// Mirrors text_ads.decode.DecodeConfig. Frozen values are supplied by the
/// exported candidate; there are no app-side default operating points.
struct ModernBERTSemiMarkovConfig: Decodable, Sendable {
    let mode: String
    let threshold: Double
    let temperature: Double
    let boundaryWeight: Double
    let durationWeight: Double
    let segmentPenalty: Double
    let minSeconds: Double
    let maxSeconds: Double
    let maxWords: Int
    let maxGapSeconds: Double

    enum CodingKeys: String, CodingKey {
        case mode, threshold, temperature
        case boundaryWeight = "boundary_weight"
        case durationWeight = "duration_weight"
        case segmentPenalty = "segment_penalty"
        case minSeconds = "min_seconds"
        case maxSeconds = "max_seconds"
        case maxWords = "max_words"
        case maxGapSeconds = "max_gap_seconds"
    }

    func validate() throws {
        guard mode == "semi_markov", maxWords > 0, temperature.isFinite, temperature > 0,
              [threshold, boundaryWeight, durationWeight, segmentPenalty,
               minSeconds, maxSeconds, maxGapSeconds].allSatisfy(\.isFinite),
              minSeconds >= 0, maxSeconds > minSeconds, maxGapSeconds >= 0 else {
            throw ModernBERTInferenceError.invalidConfiguration
        }
    }
}

struct ModernBERTDurationPrior: Decodable, Sendable {
    let logMean: Double
    let logSD: Double
    let count: Int

    enum CodingKeys: String, CodingKey {
        case logMean = "log_mean", logSD = "log_sd", count
    }

    func validate() throws {
        guard logMean.isFinite, logSD.isFinite, logSD > 0, count > 0 else {
            throw ModernBERTInferenceError.invalidConfiguration
        }
    }

    func score(seconds: Double) -> Double {
        guard seconds > 0 else { return -.infinity }
        let z = (log(seconds) - logMean) / logSD
        return -0.5 * z * z - log(seconds * logSD)
    }
}

/// Same bounded two-state recurrence, tie rule, and observed word edges as
/// text_ads.decode.semi_markov. Content contributes zero to the path score.
enum ModernBERTSemiMarkovDecoder {
    static func decode(words: [ModernBERTWord], logits: ModernBERTLogits,
                       config: ModernBERTSemiMarkovConfig, prior: ModernBERTDurationPrior?) throws -> [ModernBERTDetectedInterval] {
        try config.validate()
        try prior?.validate()
        try logits.validate(count: words.count)
        var seen = Set<String>()
        var previousStart = -Double.infinity
        for word in words {
            guard !word.wordID.isEmpty, seen.insert(word.wordID).inserted,
                  word.start.isFinite, word.end.isFinite,
                  word.start >= 0, word.end > word.start,
                  word.start >= previousStart else {
                throw ModernBERTInferenceError.invalidInput
            }
            previousStart = word.start
        }
        let count = words.count
        guard count > 0 else { return [] }
        var prefix = [Double](repeating: 0, count: count + 1)
        var gapPrefix = [Int](repeating: 0, count: count + 1)
        for i in 0..<count {
            prefix[i + 1] = prefix[i] + logits.adness[i] / config.temperature - config.threshold
            let gap = i > 0 && words[i].start - words[i - 1].end > config.maxGapSeconds ? 1 : 0
            gapPrefix[i + 1] = gapPrefix[i] + gap
        }
        var best = [Double](repeating: 0, count: count + 1)
        var choice = [Int?](repeating: nil, count: count + 1)
        for end in 1...count {
            best[end] = best[end - 1]
            let firstMin = max(0, end - config.maxWords)
            for first in (firstMin..<end).reversed() {
                let seconds = words[end - 1].end - words[first].start
                if seconds > config.maxSeconds { break }
                if gapPrefix[end] - gapPrefix[first + 1] > 0 { break }
                if seconds < config.minSeconds { continue }
                let durationScore = prior?.score(seconds: seconds) ?? 0
                let score = best[first] + prefix[end] - prefix[first]
                    + config.boundaryWeight * (logits.starts[first] + logits.ends[end - 1]) / config.temperature
                    + config.durationWeight * durationScore - config.segmentPenalty
                if score > best[end] + 1e-10 {
                    best[end] = score
                    choice[end] = first
                }
            }
        }
        var spans: [(Int, Int)] = []
        var cursor = count
        while cursor > 0 {
            if let first = choice[cursor] {
                spans.append((first, cursor - 1))
                cursor = first
            } else {
                cursor -= 1
            }
        }
        let intervalDecoder = JSONDecoder()
        return try spans.reversed().map { first, last in
            // AdDetectionCore's interval has a public Codable contract but no
            // public memberwise initializer. Only final blocks use this path.
            let payload = [
                "start": words[first].start,
                "end": words[last].end,
                "start_score": ModernBERTDenseInference.sigmoid(logits.starts[first]),
                "end_score": ModernBERTDenseInference.sigmoid(logits.ends[last]),
                "start_uncertainty": words[first].end - words[first].start,
                "end_uncertainty": words[last].end - words[last].start
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            return try intervalDecoder.decode(ModernBERTDetectedInterval.self, from: data)
        }
    }
}
