import AdDetectionCore
import CoreFoundation
import CryptoKit
import Foundation

struct ModernBERTDensePrediction: Codable, Sendable {
    let textSHA256: String
    let words: [ModernBERTWord]
    let tokens: [ModernBERTToken]
    let windows: [ModernBERTWindow]
    let logits: ModernBERTLogits
    let adness: [Double]
    let intervals: [ModernBERTDetectedInterval]
    /// Timed models only (omitted from encoded text-only receipts): the timing
    /// schema, a hash of every window's time_features, and the asset duration used.
    var timeFeatureSchema: String? = nil
    var timeFeaturesSHA256: String? = nil
    var episodeDuration: Double? = nil
}

/// App-side bridge for the dense ModernBERT contract. It preserves the
/// decoder's exact time bounds and derives block confidence from the dense
/// word probabilities inside each interval; it never re-decodes line scores.
enum ModernBERTPipelineIntegration {
    static func detectionResult(from prediction: ModernBERTDensePrediction) throws -> AdEngineResult {
        guard prediction.words.count == prediction.adness.count,
              prediction.adness.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw ModernBERTInferenceError.invalidOutput
        }

        var previousEnd = -Double.infinity
        let blocks = try prediction.intervals.map { interval -> AdEngineResult.Block in
            guard interval.start.isFinite, interval.end.isFinite,
                  interval.start >= 0, interval.end > interval.start,
                  interval.start >= previousEnd,
                  [interval.startScore, interval.endScore,
                   interval.startUncertainty, interval.endUncertainty].allSatisfy(\.isFinite),
                  (0...1).contains(interval.startScore), (0...1).contains(interval.endScore),
                  interval.startUncertainty >= 0, interval.endUncertainty >= 0 else {
                throw ModernBERTInferenceError.invalidOutput
            }
            previousEnd = interval.end

            var weightedAdness = 0.0
            var coveredSeconds = 0.0
            for (word, probability) in zip(prediction.words, prediction.adness) {
                let overlap = max(0, min(interval.end, word.end) - max(interval.start, word.start))
                if overlap > 0 {
                    weightedAdness += overlap * probability
                    coveredSeconds += overlap
                }
            }
            guard coveredSeconds > 0 else { throw ModernBERTInferenceError.invalidOutput }
            let confidence = Int((weightedAdness / coveredSeconds * 100).rounded())
            return AdEngineResult.Block(start: interval.start, end: interval.end,
                confidence: confidence, source: .model,
                evidence: ["modernbert:dense-word-interval"],
                score: weightedAdness / coveredSeconds)
        }
        return AdEngineResult(blocks: blocks)
    }
}

enum ModernBERTTranscriptBuilder {
    static func build(_ transcript: [TranscriptSegment]) throws -> (text: String, words: [ModernBERTWord]) {
        var text = "", words: [ModernBERTWord] = [], length = 0
        func append(_ value: String, start: Double, end: Double, id: String, segment: Int) throws {
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            guard start.isFinite, end.isFinite, start >= 0, end > start else { throw ModernBERTInferenceError.invalidInput }
            if !words.isEmpty { text += " "; length += 1 }
            let begin = length
            text += value; length += value.unicodeScalars.count
            words.append(ModernBERTWord(text: value, start: start, end: end, charStart: begin,
                charEnd: length, wordID: id, segmentIndex: segment))
        }
        for (s, segment) in transcript.enumerated() {
            for (w, word) in (segment.words ?? []).enumerated() {
                try append(word.text, start: word.start, end: word.end, id: "s\(s):w\(w)", segment: s)
            }
        }
        // Python falls back to phrase timings only when the WHOLE episode has
        // no words. Mixing phrase and word rows would change its input stream.
        if words.isEmpty {
            for (s, segment) in transcript.enumerated() {
                try append(segment.text, start: segment.start, end: segment.end, id: "s\(s)", segment: s)
            }
        }
        return (text, words)
    }
}

struct ModernBERTRuntimeConfig: Decodable, Sendable {
    /// Declares a timed model's third Core ML input (text_ads/time_features.py).
    struct TimeFeatures: Decodable, Equatable, Sendable {
        let schema: String
        let digest: String
        let count: Int
    }
    let schemaVersion: Int?
    let pretrainedRevision: String?
    let maxSequenceLength: Int?
    let overlapTokens: Int?
    let calibrationTemperature: Double?
    let calibrated: Bool?
    let decoder: ModernBERTSemiMarkovConfig?
    let durationPrior: ModernBERTDurationPrior?
    let timeFeatures: TimeFeatures?
    func resolved(sequenceLength: Int) throws ->
        (overlap: Int, temperature: Double, decoder: ModernBERTSemiMarkovConfig,
         durationPrior: ModernBERTDurationPrior?, timed: Bool) {
        // Schema 1 is text-only; schema 2 adds time_features and must declare
        // exactly the timing contract this build implements.
        let timed = schemaVersion == 2
        let expected = TimeFeatures(schema: ModernBERTTimeFeatures.schema,
                                    digest: ModernBERTTimeFeatures.digest,
                                    count: ModernBERTTimeFeatures.count)
        guard (schemaVersion == 1 && timeFeatures == nil) || (timed && timeFeatures == expected) else {
            throw ModernBERTInferenceError.invalidConfiguration
        }
        // Never guess an omitted stride or reuse the old segment span policy.
        // These values must be bound into the candidate configuration bytes.
        guard pretrainedRevision == "8949b909ec900327062f0ebf497f51aef5e6f0c8",
              let overlap = overlapTokens, let temperature = calibrationTemperature, let decoder,
              maxSequenceLength == sequenceLength,
              sequenceLength >= 3, overlap >= 0, overlap < sequenceLength - 2,
              temperature.isFinite, temperature > 0,
              decoder.temperature == temperature else { throw ModernBERTInferenceError.invalidConfiguration }
        try decoder.validate()
        try durationPrior?.validate()
        return (overlap, temperature, decoder, durationPrior, timed)
    }
}
