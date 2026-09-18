import CoreML
import Foundation

/// Two-stage on-device detector. Both components load with
/// `AdModelStore.preferredComputeUnits`: CPU-only by default, so a
/// preparation pass can safely continue after the app enters the background.
actor AdEpisodeAdapter: AdModelAdapter {
    nonisolated let version: String
    nonisolated let isCalibrated: Bool
    nonisolated let hasVerifier: Bool
    nonisolated let verifierThreshold: Double
    private let verifier: CoreMLModelBox?
    private let verifierCalibration: AdModelCalibration?
    private let encoder: CoreMLModelBox
    private let context: CoreMLModelBox
    private let tokenizer: WordPiece
    private let calibration: AdModelCalibration?
    private let startCalibration: AdModelCalibration?
    private let endCalibration: AdModelCalibration?

    init(encoder: CoreMLModelBox, context: CoreMLModelBox,
         tokenizer: WordPiece, config: AdModelConfig, verifier: CoreMLModelBox? = nil) {
        self.verifierThreshold = config.verifierThreshold ?? 0.8
        self.verifier = verifier
        self.verifierCalibration = config.verifierCalibration
        self.hasVerifier = verifier != nil && config.verifierCalibration != nil
        self.encoder = encoder
        self.context = context
        self.tokenizer = tokenizer
        self.version = config.modelVersion
        self.calibration = config.calibration
        self.startCalibration = config.schemaVersion == 5 ? config.startCalibration : nil
        self.endCalibration = config.schemaVersion == 5 ? config.endCalibration : nil
        self.isCalibrated = config.calibration != nil
    }

    func lineProbabilities(for transcript: [TranscriptSegment],
                           progress: (@Sendable (Double) -> Void)?) async throws -> [Double] {
        try await lineProbabilities(for: transcript, episodeDuration: nil, progress: progress)
    }

    func lineProbabilities(for lines: [TranscriptSegment], episodeDuration: Double?,
                           progress: (@Sendable (Double) -> Void)?) async throws -> [Double] {
        try await prediction(for: lines, episodeDuration: episodeDuration, progress: progress).probabilities
    }

    func prediction(for lines: [TranscriptSegment], episodeDuration: Double?,
                    progress: (@Sendable (Double) -> Void)?) async throws -> AdModelPrediction {
        guard !lines.isEmpty else { progress?(1); return .init(probabilities: []) }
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
        var channels = [[Double]](repeating: [Double](repeating: 0, count: lines.count),
                                  count: startCalibration == nil ? 1 : 3)
        if lines.count <= 2048 {
            channels = try predictRows(pooled, timing: timing, count: lines.count)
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
                    for channel in channels.indices { channels[channel][row] += block[channel][256 + row - start] }
                    counts[row] += 1
                }
                progress?(0.8 + 0.19 * Double(end) / Double(lines.count))
                if end == lines.count { break }
            }
            for channel in channels.indices {
                for row in lines.indices { channels[channel][row] /= counts[row] }
            }
        }
        // Empty rows have no semantic evidence, regardless of global position.
        let rawProbabilities = channels[0].enumerated().map { row, logit in
            encoded[row].isEmpty ? 0 : (logit >= 0 ? 1 / (1 + exp(-logit)) : exp(logit) / (1 + exp(logit)))
        }
        let calibrations = [calibration, startCalibration, endCalibration]
        for channel in channels.indices {
            for row in lines.indices {
                let logit = channels[channel][row]
                let probability = logit >= 0 ? 1 / (1 + exp(-logit)) : exp(logit) / (1 + exp(logit))
                channels[channel][row] = encoded[row].isEmpty ? 0
                    : (calibrations[channel]?.calibratedProbability(for: probability) ?? probability)
            }
        }
        Diagnostics.emit("model.episode_inference", outcome: "succeeded", fields: [
            "release": version, "row_count": "\(lines.count)", "window_count": "\(starts.count)",
            "duration_available": "\(episodeDuration.map { $0.isFinite && $0 > 0 } ?? false)", "elapsed_seconds": "\(Date().timeIntervalSince(started))"])
        progress?(1)
        return .init(probabilities: channels[0], boundaries: .init(
            starts: channels.count == 3 ? channels[1] : [], ends: channels.count == 3 ? channels[2] : []),
            verificationContext: hasVerifier ? .init(release: version, rows: lines, embeddings: pooled,
                rawProbabilities: rawProbabilities, width: 768) : nil)
    }

    func verify(_ spans: [AdVerificationSpan], context: AdVerificationContext) async throws -> [Double] {
        guard let verifier, let verifierCalibration, context.release == version else {
            throw AdModelAdapterError.invalidVerificationContext
        }
        var probabilities = [Double]()
        for span in spans {
            try Task.checkCancellation()
            let features = try context.features(for: span)
            let input = try MLDictionaryFeatureProvider(dictionary: [
                "features": Self.array(features, shape: [1, features.count])])
            let result = try await verifier.value.prediction(from: input)
            guard let output = result.featureValue(for: "verification")?.multiArrayValue,
                  output.count == 1 else { throw AdModelDetectorError.missingOutput("verification") }
            let logit = Double(try Self.value(output, offset: 0))
            guard logit.isFinite else { throw AdModelDetectorError.nonFiniteOutput }
            let raw = logit >= 0 ? 1 / (1 + exp(-logit)) : exp(logit) / (1 + exp(logit))
            probabilities.append(verifierCalibration.calibratedProbability(for: raw))
        }
        return probabilities
    }

    private func predictRows(_ embeddings: [Float], timing: [Float], count: Int) throws -> [[Double]] {
        try Task.checkCancellation()
        let input = try MLDictionaryFeatureProvider(dictionary: [
            "embeddings": Self.array(embeddings, shape: [1, count, 768]),
            "timing": Self.array(timing, shape: [1, count, 24]),
            "mask": Self.array([Float](repeating: 1, count: count), shape: [1, count])])
        let result = try context.value.prediction(from: input)
        return try (startCalibration == nil ? ["scores"] : ["scores", "starts", "ends"]).map { name in
            guard let values = result.featureValue(for: name)?.multiArrayValue,
                  values.shape.map(\.intValue) == [1, count] else {
                throw AdModelDetectorError.missingOutput(name)
            }
            return try (0..<count).map { i in
                let p = Double(try Self.value(values, offset: i * values.strides[1].intValue))
                guard p.isFinite else { throw AdModelDetectorError.nonFiniteOutput }
                return p
            }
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
