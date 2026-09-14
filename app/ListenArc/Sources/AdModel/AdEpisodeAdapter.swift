import CoreML
import Foundation

/// Two-stage on-device detector. Both components load with
/// `AdModelStore.preferredComputeUnits`: CPU-only by default, so a
/// preparation pass can safely continue after the app enters the background.
actor AdEpisodeAdapter: AdModelAdapter {
    nonisolated let version: String
    nonisolated let isCalibrated: Bool
    private let encoder: CoreMLModelBox
    private let context: CoreMLModelBox
    private let tokenizer: WordPiece
    private let calibration: AdModelCalibration?

    init(encoder: CoreMLModelBox, context: CoreMLModelBox,
         tokenizer: WordPiece, config: AdModelConfig) {
        self.encoder = encoder
        self.context = context
        self.tokenizer = tokenizer
        self.version = config.modelVersion
        self.calibration = config.calibration
        self.isCalibrated = config.calibration != nil
    }

    func lineProbabilities(for transcript: [TranscriptSegment],
                           progress: (@Sendable (Double) -> Void)?) async throws -> [Double] {
        try await lineProbabilities(for: transcript, episodeDuration: nil, progress: progress)
    }

    func lineProbabilities(for lines: [TranscriptSegment], episodeDuration: Double?,
                           progress: (@Sendable (Double) -> Void)?) async throws -> [Double] {
        guard !lines.isEmpty else { progress?(1); return [] }
        guard lines.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start }) else {
            throw AdModelDetectorError.invalidConfiguration
        }
        guard zip(lines, lines.dropFirst()).allSatisfy({ $0.start <= $1.start }) else {
            throw AdModelDetectorError.invalidConfiguration
        }
        let started = Date()
        let encoded = lines.map { tokenizer.encode($0.text) }
        let tokens = encoded.flatMap { $0 }
        let mapping = encoded.enumerated().flatMap { i, ids in Array(repeating: i, count: ids.count) }
        var starts = [Int]()
        var coverage = [Int](repeating: 0, count: tokens.count)
        for start in stride(from: 0, to: tokens.count, by: 384) {
            starts.append(start)
            for i in start..<min(tokens.count, start + 510) { coverage[i] += 1 }
            if start + 510 >= tokens.count { break }
        }
        var pooled = [Float](repeating: 0, count: lines.count * 768)
        progress?(0)
        for (window, start) in starts.enumerated() {
            try Task.checkCancellation()
            let count = min(510, tokens.count - start)
            let ids = try MLMultiArray(shape: [1, 512], dataType: .int32)
            let mask = try MLMultiArray(shape: [1, 512], dataType: .int32)
            for i in 0..<512 { ids[i] = 0; mask[i] = 0 }
            ids[0] = 101; mask[0] = 1
            for i in 0..<count { ids[i + 1] = NSNumber(value: tokens[start + i]); mask[i + 1] = 1 }
            ids[count + 1] = 102; mask[count + 1] = 1
            let input = try MLDictionaryFeatureProvider(dictionary: ["input_ids": ids, "attention_mask": mask])
            let result = try await encoder.value.prediction(from: input)
            guard let hidden = result.featureValue(for: "hidden")?.multiArrayValue,
                  hidden.shape.map(\.intValue) == [1, 512, 768] else {
                throw AdModelDetectorError.missingOutput("hidden [1,512,768]")
            }
            let tokenStride = hidden.strides[1].intValue
            let featureStride = hidden.strides[2].intValue
            let storage = try Self.storage(hidden)
            for i in 0..<count {
                let row = mapping[start + i]
                let weight = Float(coverage[start + i] * encoded[row].count)
                for feature in 0..<768 {
                    let offset = (i + 1) * tokenStride + feature * featureStride
                    pooled[row * 768 + feature] += storage[offset] / weight
                }
            }
            progress?(0.8 * Double(window + 1) / Double(max(1, starts.count)))
        }
        let timing = Self.timeFeatures(lines, duration: episodeDuration)
        var scores = [Double](repeating: 0, count: lines.count)
        if lines.count <= 2048 {
            scores = try predictRows(pooled, timing: timing, count: lines.count)
        } else {
            let summary = Self.summary(pooled, rows: lines.count, width: 768)
            let summaryTime = Self.summary(timing, rows: lines.count, width: 24)
            var counts = [Double](repeating: 0, count: lines.count)
            for start in stride(from: 0, to: lines.count, by: 896) {
                try Task.checkCancellation()
                let end = min(lines.count, start + 1024)
                let embeddings = summary + Array(pooled[start * 768..<end * 768])
                let features = summaryTime + Array(timing[start * 24..<end * 24])
                let block = try predictRows(embeddings, timing: features, count: 256 + end - start)
                for row in start..<end {
                    scores[row] += block[256 + row - start]; counts[row] += 1
                }
                progress?(0.8 + 0.19 * Double(end) / Double(lines.count))
                if end == lines.count { break }
            }
            for row in scores.indices { scores[row] /= counts[row] }
        }
        // Empty rows have no semantic evidence, regardless of global position.
        for row in scores.indices {
            let logit = scores[row]
            let probability = logit >= 0 ? 1 / (1 + exp(-logit)) : exp(logit) / (1 + exp(logit))
            scores[row] = encoded[row].isEmpty ? 0 : (calibration?.calibratedProbability(for: probability) ?? probability)
        }
        Diagnostics.emit("model.episode_inference", outcome: "succeeded", fields: [
            "release": version, "row_count": "\(lines.count)", "window_count": "\(starts.count)",
            "duration_available": "\(episodeDuration.map { $0.isFinite && $0 > 0 } ?? false)", "elapsed_seconds": "\(Date().timeIntervalSince(started))"])
        progress?(1)
        return scores
    }

    private func predictRows(_ embeddings: [Float], timing: [Float], count: Int) throws -> [Double] {
        try Task.checkCancellation()
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "embeddings": Self.array(embeddings, shape: [1, count, 768]),
            "timing": Self.array(timing, shape: [1, count, 24]),
            "mask": Self.array([Float](repeating: 1, count: count), shape: [1, count])])
        let result = try context.value.prediction(from: input)
        guard let values = result.featureValue(for: "scores")?.multiArrayValue,
              values.shape.map(\.intValue) == [1, count] else {
            throw AdModelDetectorError.missingOutput("scores")
        }
        return try (0..<count).map { i in
            let p = Double(try Self.value(values, offset: i * values.strides[1].intValue))
            guard p.isFinite else { throw AdModelDetectorError.nonFiniteOutput }
            return p
        }
    }

    private static func value(_ array: MLMultiArray, offset: Int) throws -> Float {
        switch array.dataType {
        case .float32: return array.dataPointer.assumingMemoryBound(to: Float.self)[offset]
        case .float16: return Float(array.dataPointer.assumingMemoryBound(to: Float16.self)[offset])
        case .double: return Float(array.dataPointer.assumingMemoryBound(to: Double.self)[offset])
        default: throw AdModelDetectorError.invalidConfiguration
        }
    }

    private static func storage(_ array: MLMultiArray) throws -> [Float] {
        let count = zip(array.shape, array.strides).reduce(1) { $0 + ($1.0.intValue - 1) * $1.1.intValue }
        switch array.dataType {
        case .float32:
            return Array(UnsafeBufferPointer(start: array.dataPointer.assumingMemoryBound(to: Float.self), count: count))
        case .float16:
            return UnsafeBufferPointer(start: array.dataPointer.assumingMemoryBound(to: Float16.self), count: count).map(Float.init)
        case .double:
            return UnsafeBufferPointer(start: array.dataPointer.assumingMemoryBound(to: Double.self), count: count).map(Float.init)
        default: throw AdModelDetectorError.invalidConfiguration
        }
    }

    private static func array(_ values: [Float], shape: [Int]) throws -> MLMultiArray {
        let result = try MLMultiArray(shape: shape.map(NSNumber.init), dataType: .float32)
        guard result.count == values.count else { throw AdModelDetectorError.invalidConfiguration }
        let pointer = result.dataPointer.assumingMemoryBound(to: Float.self)
        for i in values.indices { pointer[i] = values[i] }
        return result
    }

    static func summary(_ values: [Float], rows: Int, width: Int) -> [Float] {
        var result = [Float](repeating: 0, count: 256 * width)
        for bin in 0..<256 {
            let start = bin * rows / 256
            let end = ((bin + 1) * rows + 255) / 256
            for row in start..<end {
                for feature in 0..<width { result[bin * width + feature] += values[row * width + feature] / Float(end - start) }
            }
        }
        return result
    }

    static func timeFeatures(_ lines: [TranscriptSegment], duration: Double?) -> [Float] {
        let valid = duration.map { $0.isFinite && $0 > 0 } ?? false
        let total = valid ? duration! : 0
        var result = [Float]()
        for (i, line) in lines.enumerated() {
            let t = line.start
            let p = valid ? min(1, max(0, t / total)) : 0
            let gap = i > 0 ? min(120, max(0, t - lines[i-1].start)) : 0
            var row: [Double] = [p, valid ? 1 : 0, valid ? 1 - p : 0,
                log1p(max(0, t)) / 10, valid ? log1p(max(0, total-t))/10 : 0,
                valid ? log1p(total)/10 : 0]
            row += [0.0, 0.25, 0.5, 0.75, 1.0].map { valid ? abs(p - $0) : 0 }
            row += (0..<8).map { valid ? exp(-32 * pow(p - Double($0)/7, 2)) : 0 }
            row += [gap/120, i == 0 ? 1 : 0, Double(i)/Double(max(1, lines.count-1)),
                    1, min(120, max(0, line.end - t))/120]
            result += row.map(Float.init)
        }
        return result
    }
}
