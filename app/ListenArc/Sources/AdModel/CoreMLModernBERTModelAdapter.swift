import CoreML
import AdDetectionCore
import CryptoKit
import Foundation
import UIKit

private final class ModernBERTFeatureProvider: NSObject, MLFeatureProvider, @unchecked Sendable {
    private let values: [String: MLFeatureValue]
    init(ids: MLMultiArray, mask: MLMultiArray, positions: MLMultiArray?, time: MLMultiArray?) {
        var features = ["input_ids": MLFeatureValue(multiArray: ids),
                        "attention_mask": MLFeatureValue(multiArray: mask)]
        if let positions { features["position_ids"] = MLFeatureValue(multiArray: positions) }
        if let time { features["time_features"] = MLFeatureValue(multiArray: time) }
        values = features
        super.init()
    }
    var featureNames: Set<String> { Set(values.keys) }
    func featureValue(for featureName: String) -> MLFeatureValue? { values[featureName] }
}

private final class ModernBERTModelBox: @unchecked Sendable {
    let model: MLModel
    init(_ model: MLModel) { self.model = model }
    func predict(_ input: ModernBERTFeatureProvider) throws -> MLFeatureProvider { try model.prediction(from: input) }
}

/// Whole-episode body tokens -> overlapping windows with per-window CLS/SEP
/// -> first-subword word logits -> the Python-equivalent word decoder.
actor CoreMLModernBERTModelAdapter: AdModelAdapter {
    nonisolated let version: String
    nonisolated let isCalibrated: Bool
    nonisolated let hasVerifier = false
    nonisolated let verifierThreshold = 0.8
    nonisolated let modernBERTDecoder: ModernBERTDecoderConfiguration?
    /// Background-safe model (CPU, or CPU+Neural Engine when enabled).
    private let model: ModernBERTModelBox
    /// GPU model for the foreground, loaded on first foreground use. iOS
    /// forbids GPU work in the background, and FP32 cannot use the Neural
    /// Engine, so the GPU is only the foreground accelerator (~4x on a Mac).
    private let compiledURL: URL
    private var foregroundModel: ModernBERTModelBox?
    private var foregroundUnavailable = false
    private let tokenizer: ModernBERTTokenizer
    private let maxSequenceLength: Int
    private let requiresPositionIDs: Bool
    /// Timed models (runtime config schema 2) take a float32 time_features
    /// [1,T,5] input built from word starts and the transcribed asset duration.
    private let timed: Bool
    private let overlap: Int
    private let temperature: Double
    private let decoder: ModernBERTSemiMarkovConfig
    private let durationPrior: ModernBERTDurationPrior?

    init(artifact: ModernBERTValidatedArtifact) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = AdModelStore.preferredComputeUnits
        let url = artifact.modelURL.pathExtension == "mlpackage"
            ? try Self.compiledModel(for: artifact) : artifact.modelURL
        let loaded = try MLModel(contentsOf: url, configuration: configuration)
        self.compiledURL = url
        let config = try JSONDecoder().decode(ModernBERTRuntimeConfig.self, from: Data(contentsOf: artifact.configurationURL))
        let resolved = try config.resolved(sequenceLength: artifact.manifest.maxSequenceLength)
        let inputNames = Set(loaded.modelDescription.inputDescriptionsByName.keys)
        let textInputs: Set<String> = ["input_ids", "attention_mask"]
        // The model's inputs and the runtime config must agree on timing both ways.
        guard resolved.timed ? inputNames == textInputs.union(["time_features"])
                             : (inputNames == textInputs || inputNames == textInputs.union(["position_ids"])) else {
            throw ModernBERTArtifactError.invalidManifest
        }
        for name in inputNames {
            guard let constraint = loaded.modelDescription.inputDescriptionsByName[name]?.multiArrayConstraint else {
                throw ModernBERTArtifactError.invalidManifest
            }
            let shape = constraint.shape.map(\.intValue)
            if name == "time_features" {
                guard shape == [1, artifact.manifest.maxSequenceLength, ModernBERTTimeFeatures.count],
                      constraint.dataType == .float32 else { throw ModernBERTArtifactError.invalidManifest }
            } else {
                guard shape == [1, artifact.manifest.maxSequenceLength],
                      constraint.dataType == .int32 else { throw ModernBERTArtifactError.invalidManifest }
            }
        }
        guard Set(loaded.modelDescription.outputDescriptionsByName.keys) ==
            Set(["adness_logits", "start_logits", "end_logits"]) else {
            throw ModernBERTArtifactError.invalidManifest
        }
        for name in ["adness_logits", "start_logits", "end_logits"] {
            guard let constraint = loaded.modelDescription.outputDescriptionsByName[name]?.multiArrayConstraint,
                  [ [1, artifact.manifest.maxSequenceLength],
                    [1, artifact.manifest.maxSequenceLength, 1] ].contains(constraint.shape.map(\.intValue)) else {
                throw ModernBERTArtifactError.invalidManifest
            }
        }
        self.model = ModernBERTModelBox(loaded)
        self.requiresPositionIDs = inputNames.contains("position_ids")
        self.timed = resolved.timed
        self.tokenizer = try ModernBERTTokenizer(url: artifact.tokenizerURL)
        self.maxSequenceLength = artifact.manifest.maxSequenceLength
        self.version = artifact.manifest.artifactID
        self.temperature = resolved.temperature
        self.overlap = resolved.overlap
        self.decoder = resolved.decoder
        self.durationPrior = resolved.durationPrior
        self.isCalibrated = config.calibrated == true
        self.modernBERTDecoder = nil
    }

    /// Compiling the 600 MB package takes seconds and writes a new temporary
    /// copy each time, so keep one compiled model per package hash and OS build
    /// in Caches (the system may purge it; it is then recompiled).
    private static func compiledModel(for artifact: ModernBERTValidatedArtifact) throws -> URL {
        let fileManager = FileManager.default
        let root = URL.cachesDirectory.appending(path: "ModernBERTCompiled", directoryHint: .isDirectory)
        let os = ProcessInfo.processInfo.operatingSystemVersionString
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
        let name = "\(artifact.manifest.model.sha256)-\(os).mlmodelc"
        let target = root.appending(path: name, directoryHint: .isDirectory)
        if fileManager.fileExists(atPath: target.path) { return target }
        let compiled = try MLModel.compileModel(at: artifact.modelURL)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        // Only one compiled model is kept; older packages or OS builds are removed.
        for stale in (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where stale.lastPathComponent != name {
            try? fileManager.removeItem(at: stale)
        }
        do {
            try fileManager.moveItem(at: compiled, to: target)
        } catch where fileManager.fileExists(atPath: target.path) {
            try? fileManager.removeItem(at: compiled)  // another load cached it first
        }
        return target
    }

    func densePrediction(for transcript: [TranscriptSegment], episodeDuration: Double?,
                         progress: (@Sendable (Double) -> Void)? = nil) async throws -> ModernBERTDensePrediction {
        try Task.checkCancellation()
        let (text, words) = try ModernBERTTranscriptBuilder.build(transcript)
        let textHash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        guard !words.isEmpty else {
            progress?(1)
            return ModernBERTDensePrediction(textSHA256: textHash, words: [], tokens: [], windows: [],
                logits: .init(adness: [], starts: [], ends: []), adness: [], intervals: [])
        }
        let tokens = tokenizer.tokenize(text, addSpecialTokens: false)
        let alignment = try ModernBERTDenseInference.align(tokens: tokens, words: words, textLength: text.unicodeScalars.count)
        let windows = try ModernBERTDenseInference.windows(tokenCount: tokens.count,
            size: maxSequenceLength - 2, overlap: overlap)
        // `episodeDuration` must be the duration of the exact transcribed asset
        // (or nil, which gives every word the absent timing state).
        let vectors = timed ? ModernBERTTimeFeatures.vectors(words: words, duration: episodeDuration) : nil
        var timeHash = SHA256()
        var outputs: [ModernBERTLogits] = []
        outputs.reserveCapacity(windows.count)
        let started = ContinuousClock.now
        var foregroundWindows = 0
        for (index, window) in windows.enumerated() {
            try Task.checkCancellation()
            let features = try vectors.map {
                try ModernBERTTimeFeatures.windowFeatures(window: window, alignment: alignment,
                    vectors: $0, sequenceLength: maxSequenceLength)
            }
            if let features { features.withUnsafeBytes { timeHash.update(bufferPointer: $0) } }
            // Chosen per window: the app may move between foreground and
            // background during a long episode.
            if await Self.appIsActive(), let accelerated = acceleratedModel() {
                do {
                    outputs.append(try score(tokens: tokens, window: window, timeFeatures: features, with: accelerated))
                    foregroundWindows += 1
                } catch {
                    // GPU refused (for example, the app just left the
                    // foreground): stay on the background-safe model.
                    foregroundUnavailable = true
                    foregroundModel = nil
                    Diagnostics.emit("detection.accelerator", outcome: "failed", error: error)
                    outputs.append(try score(tokens: tokens, window: window, timeFeatures: features, with: model))
                }
            } else {
                outputs.append(try score(tokens: tokens, window: window, timeFeatures: features, with: model))
            }
            progress?(Double(index + 1) / Double(windows.count))
        }
        // The GPU copy holds ~1.1 GB of FP32 weights; free it between
        // episodes instead of keeping it resident for the app's lifetime.
        foregroundModel = nil
        let elapsed = started.duration(to: .now)
        Diagnostics.emit("detection.inference", outcome: "succeeded", fields: [
            "windows": "\(windows.count)", "gpu_windows": "\(foregroundWindows)",
            "seconds": String(format: "%.2f", Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18)])
        let logits = try ModernBERTTextWindowing.reconcile(windows: windows, outputs: outputs,
            tokenCount: tokens.count, alignment: alignment, wordCount: words.count)
        let probabilities = logits.adness.map {
            ModernBERTDenseInference.sigmoid($0 / temperature - decoder.threshold)
        }
        let intervals = try ModernBERTSemiMarkovDecoder.decode(words: words, logits: logits,
            config: decoder, prior: durationPrior)
        return ModernBERTDensePrediction(textSHA256: textHash, words: words, tokens: tokens, windows: windows,
                                        logits: logits, adness: probabilities, intervals: intervals,
                                        timeFeatureSchema: timed ? ModernBERTTimeFeatures.schema : nil,
                                        timeFeaturesSHA256: timed ? timeHash.finalize().map { String(format: "%02x", $0) }.joined() : nil,
                                        episodeDuration: timed ? episodeDuration : nil)
    }

    func densePredictionIfAvailable(
        for transcript: [TranscriptSegment], episodeDuration: Double?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> ModernBERTDensePrediction? {
        try await densePrediction(for: transcript, episodeDuration: episodeDuration, progress: progress)
    }

    func prediction(for transcript: [TranscriptSegment], episodeDuration: Double?,
                    progress: (@Sendable (Double) -> Void)? = nil) async throws -> AdModelPrediction {
        let dense = try await densePrediction(for: transcript, episodeDuration: episodeDuration, progress: progress)
        // Preserve the old protocol's line-count contract; dense consumers must
        // use densePrediction.intervals rather than re-decode these summaries.
        var adness = Array(repeating: 0.0, count: transcript.count)
        var starts = adness, ends = adness, counts = adness
        for i in dense.words.indices {
            let segment = dense.words[i].segmentIndex
            adness[segment] += dense.adness[i]
            starts[segment] = max(starts[segment], ModernBERTDenseInference.sigmoid(dense.logits.starts[i]))
            ends[segment] = max(ends[segment], ModernBERTDenseInference.sigmoid(dense.logits.ends[i]))
            counts[segment] += 1
        }
        for i in transcript.indices where counts[i] > 0 { adness[i] /= counts[i] }
        return AdModelPrediction(probabilities: adness, boundaries: AdBoundaryPrediction(starts: starts, ends: ends))
    }

    func lineProbabilities(for transcript: [TranscriptSegment], episodeDuration: Double?,
                           progress: (@Sendable (Double) -> Void)?) async throws -> [Double] {
        try await prediction(for: transcript, episodeDuration: episodeDuration, progress: progress).probabilities
    }
    func lineProbabilities(for transcript: [TranscriptSegment],
                           progress: (@Sendable (Double) -> Void)?) async throws -> [Double] {
        try await lineProbabilities(for: transcript, episodeDuration: nil, progress: progress)
    }

    @MainActor private static func appIsActive() -> Bool {
        UIApplication.shared.applicationState == .active
    }

    private func acceleratedModel() -> ModernBERTModelBox? {
        if foregroundUnavailable { return nil }
        if let foregroundModel { return foregroundModel }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = AdModelSettings.usesNeuralEngine ? .all : .cpuAndGPU
        do {
            let box = ModernBERTModelBox(try MLModel(contentsOf: compiledURL, configuration: configuration))
            foregroundModel = box
            return box
        } catch {
            foregroundUnavailable = true
            Diagnostics.emit("detection.accelerator", outcome: "failed", error: error)
            return nil
        }
    }

    private func score(tokens: [ModernBERTToken], window: ModernBERTWindow,
                       timeFeatures: [Float]?, with model: ModernBERTModelBox) throws -> ModernBERTLogits {
        let prepared = try ModernBERTTextWindowing.modelInput(
            tokens: tokens, window: window, sequenceLength: maxSequenceLength,
            clsID: tokenizer.clsID, sepID: tokenizer.sepID, padID: tokenizer.padID)
        let shape = [1, maxSequenceLength].map(NSNumber.init(value:))
        let ids = try MLMultiArray(shape: shape, dataType: .int32)
        let mask = try MLMultiArray(shape: shape, dataType: .int32)
        let positions: MLMultiArray? = requiresPositionIDs
            ? try MLMultiArray(shape: shape, dataType: .int32) : nil
        for local in 0..<maxSequenceLength {
            let coordinate = [NSNumber(value: 0), NSNumber(value: local)]
            ids[coordinate] = NSNumber(value: prepared.ids[local])
            mask[coordinate] = NSNumber(value: prepared.mask[local])
            positions?[coordinate] = NSNumber(value: prepared.positions[local])
        }
        var time: MLMultiArray?
        if let timeFeatures {
            let array = try MLMultiArray(shape: [1, maxSequenceLength, ModernBERTTimeFeatures.count]
                .map(NSNumber.init(value:)), dataType: .float32)
            guard timeFeatures.count == array.count else { throw ModernBERTInferenceError.invalidInput }
            array.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
                _ = buffer.update(fromContentsOf: timeFeatures)
            }
            time = array
        }
        let output = try model.predict(ModernBERTFeatureProvider(ids: ids, mask: mask, positions: positions, time: time))
        func values(_ name: String) throws -> [Double] {
            guard let array = output.featureValue(for: name)?.multiArrayValue else { throw ModernBERTInferenceError.invalidOutput }
            let shape = array.shape.map(\.intValue)
            guard shape == [1, maxSequenceLength] || shape == [1, maxSequenceLength, 1] else {
                throw ModernBERTInferenceError.invalidOutput
            }
            let values = (0..<window.count).map { i -> Double in
                let indices = shape.count == 3 ? [0, i + 1, 0] : [0, i + 1]
                return array[indices.map(NSNumber.init(value:))].doubleValue
            }
            guard values.allSatisfy(\.isFinite) else { throw ModernBERTInferenceError.invalidOutput }
            return values
        }
        return try ModernBERTLogits(adness: values("adness_logits"), starts: values("start_logits"), ends: values("end_logits"))
    }
}

/// Python windows.py weights the FIRST subword of each word in every window
/// by its distance from that window's padded special-token edges.
enum ModernBERTTextWindowing {
    struct ModelInput: Sendable {
        let ids: [Int32]
        let mask: [Int32]
        let positions: [Int32]
    }

    /// Python windows.make_windows builds a fresh single-sequence template
    /// for each body span. Positions restart at zero in every window.
    static func modelInput(tokens: [ModernBERTToken], window: ModernBERTWindow,
                           sequenceLength: Int, clsID: Int32, sepID: Int32,
                           padID: Int32) throws -> ModelInput {
        guard sequenceLength >= 3, window.start >= 0, window.end <= tokens.count,
              window.count > 0, window.count + 2 <= sequenceLength else {
            throw ModernBERTInferenceError.invalidInput
        }
        let active = window.count + 2
        let ids = [clsID] + tokens[window.start..<window.end].map(\.id) + [sepID]
            + Array(repeating: padID, count: sequenceLength - active)
        let mask = Array(repeating: Int32(1), count: active)
            + Array(repeating: Int32(0), count: sequenceLength - active)
        let positions = (0..<active).map(Int32.init)
            + Array(repeating: Int32(0), count: sequenceLength - active)
        return ModelInput(ids: ids, mask: mask, positions: positions)
    }

    static func reconcile(windows: [ModernBERTWindow], outputs: [ModernBERTLogits],
                          tokenCount: Int, alignment: [Int?], wordCount: Int) throws -> ModernBERTLogits {
        guard windows.count == outputs.count, alignment.count == tokenCount, wordCount > 0 else {
            throw ModernBERTInferenceError.invalidOutput
        }
        var first = [Int?](repeating: nil, count: wordCount)
        for (token, word) in alignment.enumerated() {
            if let word, (0..<wordCount).contains(word), first[word] == nil { first[word] = token }
        }
        guard first.allSatisfy({ $0 != nil }) else { throw ModernBERTInferenceError.invalidOutput }
        var sums = Array(repeating: Array(repeating: 0.0, count: wordCount), count: 3)
        var weights = Array(repeating: 0.0, count: wordCount)
        for (window, output) in zip(windows, outputs) {
            try output.validate(count: window.count)
            for word in 0..<wordCount {
                guard let token = first[word], (window.start..<window.end).contains(token) else { continue }
                let local = token - window.start
                let depth = Double(max(1, min(local + 2, window.count + 1 - local)))
                weights[word] += depth
                sums[0][word] += output.adness[local] * depth
                sums[1][word] += output.starts[local] * depth
                sums[2][word] += output.ends[local] * depth
            }
        }
        guard weights.allSatisfy({ $0 > 0 && $0.isFinite }) else {
            throw ModernBERTInferenceError.invalidOutput
        }
        for head in 0..<3 {
            for word in 0..<wordCount { sums[head][word] /= weights[word] }
        }
        return ModernBERTLogits(adness: sums[0], starts: sums[1], ends: sums[2])
    }
}
