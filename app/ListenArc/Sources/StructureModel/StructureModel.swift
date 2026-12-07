import AdDetectionCore
import CoreML
import CryptoKit
import Foundation
import UIKit

/// What one encoder pass over an episode decodes to.
struct StructureAnalysis: Sendable {
    let textSHA256: String
    let words: [ModernBERTWord]
    /// Per word, the probability of each `ChapterKind`.
    let types: [[Double]]
    /// Per word, the probability that a chapter starts there.
    let starts: [Double]
    let chapters: [StructureChapter]
    let ads: [ModernBERTDetectedInterval]
}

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

private final class FeatureProvider: NSObject, MLFeatureProvider, @unchecked Sendable {
    private let values: [String: MLFeatureValue]
    init(_ values: [String: MLMultiArray]) {
        self.values = values.mapValues(MLFeatureValue.init(multiArray:))
        super.init()
    }
    var featureNames: Set<String> { Set(values.keys) }
    func featureValue(for featureName: String) -> MLFeatureValue? { values[featureName] }
}

private final class ModelBox: @unchecked Sendable {
    let model: MLModel
    init(_ model: MLModel) { self.model = model }
    func predict(_ input: [String: MLMultiArray]) throws -> MLFeatureProvider {
        try model.prediction(from: FeatureProvider(input))
    }
}

enum StructureModelError: LocalizedError {
    case invalidModel(String)
    case invalidOutput

    var errorDescription: String? {
        switch self {
        case .invalidModel(let reason): "The chapter and ad model is not usable: \(reason)."
        case .invalidOutput: "The chapter and ad model returned an unusable result."
        }
    }
}

/// The T5Gemma 2 structure model: an encoder pass per 4K window gives every
/// word a chapter type and a start probability, which decode to chapters and
/// ads; a decoder writes each chapter's title.
///
/// The GPU runs in the foreground and the CPU in the background, where iOS
/// allows no GPU work. The Neural Engine is never used: in FP16 it changes
/// about 4% of type decisions on the Mac.
actor StructureModel {
    nonisolated let version: String
    nonisolated let identity: String
    private let config: StructureConfig
    private let tokenizer: GemmaTokenizer
    private let table: [Int32]
    private let compiledURL: URL
    private var cpu: [String: ModelBox] = [:]
    private var gpu: [String: ModelBox] = [:]
    private var gpuUnavailable = false

    private static let encode = "encode"
    private static let decodeTitle = "decode_title"

    init(version: String, identity: String, config: StructureConfig, tokenizer: GemmaTokenizer, compiledURL: URL) {
        self.version = version
        self.identity = identity
        self.config = config
        self.tokenizer = tokenizer
        self.table = config.prunedTable()
        self.compiledURL = compiledURL
    }

    // MARK: Analysis

    /// Encodes every window, resuming from `checkpoint`, and decodes chapters
    /// and ads. `duration` must be the transcribed asset's (or nil).
    func analyze(transcript: [TranscriptSegment], duration: Double?, checkpoint: StructureCheckpointStore?,
                 progress: (@Sendable (Double) -> Void)? = nil) async throws -> StructureAnalysis {
        try Task.checkCancellation()
        let (text, words) = try ModernBERTTranscriptBuilder.build(transcript)
        let textHash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        guard !words.isEmpty else {
            progress?(1)
            return StructureAnalysis(textSHA256: textHash, words: [], types: [], starts: [], chapters: [], ads: [])
        }
        let plan = try StructurePlan(text: text, words: words, tokenizer: tokenizer,
                                     length: config.window.length, overlap: config.window.overlap)
        let vectors = ModernBERTTimeFeatures.vectors(words: words, duration: duration)
        let key = "\(version)|\(textHash)|\(duration.map { String($0) } ?? "none")"
        let kinds = ChapterKind.allCases.count
        var state = checkpoint?.load(key: key, words: words.count, kinds: kinds)
            ?? StructureCheckpoint(key: key, windows: 0, words: words.count, kinds: kinds)
        let started = ContinuousClock.now
        var gpuWindows = 0
        for index in state.windows..<plan.windows.count {
            try Task.checkCancellation()
            let input = try plan.input(window: index, table: table, pad: config.vocabulary.pad, vectors: vectors)
            let (output, onGPU) = try await run(Self.encode, encodeFeatures(input))
            if onGPU { gpuWindows += 1 }
            let types = try floats(output, "type_logits", shape: [1, plan.length, kinds])
            let starts = try floats(output, "start_logits", shape: [1, plan.length])
            for (word, owner) in plan.owner.enumerated() where owner.window == index {
                state.set(word: word, types: types[(owner.local * kinds)..<((owner.local + 1) * kinds)],
                          start: starts[owner.local])
            }
            state.windows = index + 1
            checkpoint?.save(state)
            progress?(Double(index + 1) / Double(plan.windows.count))
        }
        releaseGPU()
        let elapsed = started.duration(to: .now)
        Diagnostics.emit("structure.encode", outcome: "succeeded", fields: [
            "windows": "\(plan.windows.count)", "gpu_windows": "\(gpuWindows)",
            "seconds": String(format: "%.2f", Double(elapsed.components.seconds)
                + Double(elapsed.components.attoseconds) / 1e18)])

        let types = (0..<words.count).map { word in
            StructureInference.softmax(state.types[(word * kinds)..<((word + 1) * kinds)])
        }
        let starts = state.starts.map { ModernBERTDenseInference.sigmoid(Double($0)) }
        guard types.allSatisfy({ $0.allSatisfy(\.isFinite) }), starts.allSatisfy(\.isFinite) else {
            throw StructureModelError.invalidOutput
        }
        let chapters = StructureInference.chapters(
            times: words.map(\.start), types: types, starts: starts,
            threshold: config.chapters.startThreshold, tolerance: config.chapters.toleranceSeconds)
        let evidence = StructureInference.adEvidence(types: types, starts: starts, clip: config.ads.logitClip)
        let ads = try SemiMarkovAdDecoder.decode(words: words, evidence: evidence, config: config.ads.decoder,
                                                 prior: config.ads.durationPrior)
        checkpoint?.clear()
        return StructureAnalysis(textSHA256: textHash, words: words, types: types, starts: starts,
                                 chapters: chapters, ads: ads)
    }

    // MARK: Titles

    /// Writes titles for the chapters in `pending` (indices into `record`),
    /// handing each to `save` as it is done. Chapters sharing a title window
    /// share one encoder pass.
    func titles(transcript: [TranscriptSegment], duration: Double?, record: StructureRecord, pending: [Int],
                save: @Sendable (Int, String) async throws -> Void) async throws {
        guard !pending.isEmpty else { return }
        let (text, words) = try ModernBERTTranscriptBuilder.build(transcript)
        let textHash = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        guard textHash == record.textSHA256 else { throw StructureModelError.invalidOutput }
        let plan = try StructurePlan(text: text, words: words, tokenizer: tokenizer,
                                     length: config.window.length, overlap: config.window.overlap)
        let vectors = ModernBERTTimeFeatures.vectors(words: words, duration: duration)
        var inputs: [Int: StructureWindowInput] = [:]
        for index in plan.windows.indices {
            inputs[index] = try plan.input(window: index, table: table, pad: config.vocabulary.pad, vectors: vectors)
        }
        var byWindow: [Int: [(chapter: Int, span: [Int32])]] = [:]
        for index in pending {
            guard record.chapters.indices.contains(index),
                  let found = StructureInference.titleWindow(for: record.chapters[index], inputs: inputs,
                                                             length: plan.length) else {
                throw StructureModelError.invalidOutput
            }
            byWindow[found.window, default: []].append((index, found.span))
        }
        let kept = config.vocabulary.kept
        for window in byWindow.keys.sorted() {
            try Task.checkCancellation()
            guard let input = inputs[window] else { throw StructureModelError.invalidOutput }
            let (encoded, _) = try await run(Self.encode, encodeFeatures(input))
            guard let states = encoded.featureValue(for: "states")?.multiArrayValue else {
                throw StructureModelError.invalidOutput
            }
            for (chapter, span) in byWindow[window] ?? [] {
                let kind = record.chapters[chapter].kind
                guard let prefix = config.titles.prefixes[kind.name] else { throw StructureModelError.invalidOutput }
                let ids = try await greedy(prefix: prefix, states: states,
                                           span: try int32Array(span, shape: [1, plan.length]))
                let special = Set([prefix[0], config.vocabulary.pad, config.vocabulary.eos, config.vocabulary.unk]
                    .map { kept[Int($0)] })
                let title = tokenizer.decode(ids.map { kept[Int($0)] }, skipping: special)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                try await save(chapter, String(title.prefix(80)))
            }
        }
        releaseGPU()
    }

    /// Greedy decoding without a cache, as `structure_model.chapters.title`:
    /// each step reruns the decoder on the padded ids and takes the argmax
    /// after the last one. Returns the generated pruned ids.
    private func greedy(prefix: [Int32], states: MLMultiArray, span: MLMultiArray) async throws -> [Int32] {
        let length = config.titles.length
        var ids = prefix
        while ids.count < length {
            try Task.checkCancellation()
            let padded = ids + [Int32](repeating: config.vocabulary.pad, count: length - ids.count)
            let (output, _) = try await run(Self.decodeTitle, [
                "title_ids": try int32Array(padded, shape: [1, length]), "states": states, "span": span])
            let token = try argmax(output, "logits", position: ids.count - 1, length: length)
            if token == config.vocabulary.eos { break }
            ids.append(token)
        }
        return Array(ids.dropFirst(prefix.count))
    }

    // MARK: Core ML

    private func encodeFeatures(_ input: StructureWindowInput) throws -> [String: MLMultiArray] {
        let length = config.window.length
        let time = try MLMultiArray(shape: [1, length, ModernBERTTimeFeatures.count].map(NSNumber.init(value:)),
                                    dataType: .float32)
        guard input.time.count == time.count else { throw ModernBERTInferenceError.invalidInput }
        time.withUnsafeMutableBufferPointer(ofType: Float.self) { buffer, _ in
            _ = buffer.update(fromContentsOf: input.time)
        }
        return ["input_ids": try int32Array(input.ids, shape: [1, length]),
                "attention_mask": try int32Array(input.mask, shape: [1, length]), "time": time]
    }

    /// Runs `function` on the GPU while the app is active, otherwise on the
    /// CPU. A GPU failure (the app just left the foreground) falls back to
    /// the CPU for the rest of this pass.
    private func run(_ function: String, _ input: [String: MLMultiArray]) async throws -> (MLFeatureProvider, Bool) {
        if await Self.appIsActive(), !gpuUnavailable {
            do {
                let box = try gpu[function] ?? load(function, units: .cpuAndGPU)
                gpu[function] = box
                return (try box.predict(input), true)
            } catch {
                gpuUnavailable = true
                gpu = [:]
                Diagnostics.emit("structure.accelerator", outcome: "failed", error: error)
            }
        }
        let box = try cpu[function] ?? load(function, units: .cpuOnly)
        cpu[function] = box
        return (try box.predict(input), false)
    }

    /// The GPU copy holds the weights again; free it between episodes.
    private func releaseGPU() {
        gpu = [:]
        gpuUnavailable = false
    }

    private func load(_ function: String, units: MLComputeUnits) throws -> ModelBox {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        configuration.functionName = function
        return ModelBox(try MLModel(contentsOf: compiledURL, configuration: configuration))
    }

    @MainActor private static func appIsActive() -> Bool {
        UIApplication.shared.applicationState == .active
    }

    private func int32Array(_ values: [Int32], shape: [Int]) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map(NSNumber.init(value:)), dataType: .int32)
        guard values.count == array.count else { throw ModernBERTInferenceError.invalidInput }
        array.withUnsafeMutableBufferPointer(ofType: Int32.self) { buffer, _ in
            _ = buffer.update(fromContentsOf: values)
        }
        return array
    }

    /// A float32 output in row-major order, whatever its strides.
    private func floats(_ output: MLFeatureProvider, _ name: String, shape: [Int]) throws -> [Float] {
        guard let array = output.featureValue(for: name)?.multiArrayValue,
              array.shape.map(\.intValue) == shape, array.dataType == .float32 else {
            throw StructureModelError.invalidOutput
        }
        let strides = array.strides.map(\.intValue)
        let count = shape.reduce(1, *)
        var values = [Float](repeating: 0, count: count)
        array.withUnsafeBufferPointer(ofType: Float.self) { buffer in
            for flat in 0..<count {
                var rest = flat, offset = 0
                for axis in shape.indices.reversed() {
                    offset += (rest % shape[axis]) * strides[axis]
                    rest /= shape[axis]
                }
                values[flat] = buffer[offset]
            }
        }
        guard values.allSatisfy(\.isFinite) else { throw StructureModelError.invalidOutput }
        return values
    }

    /// The highest-scoring token at `position` of a `[1, length, vocabulary]` output.
    private func argmax(_ output: MLFeatureProvider, _ name: String, position: Int, length: Int) throws -> Int32 {
        guard let array = output.featureValue(for: name)?.multiArrayValue,
              array.shape.count == 3, array.shape[0].intValue == 1, array.shape[1].intValue == length,
              array.dataType == .float32 else { throw StructureModelError.invalidOutput }
        let vocabulary = array.shape[2].intValue
        let strides = array.strides.map(\.intValue)
        var best: (index: Int, value: Float) = (0, -.infinity)
        array.withUnsafeBufferPointer(ofType: Float.self) { buffer in
            let base = position * strides[1]
            for token in 0..<vocabulary {
                let value = buffer[base + token * strides[2]]
                if value > best.value { best = (token, value) }
            }
        }
        guard best.value.isFinite else { throw StructureModelError.invalidOutput }
        return Int32(best.index)
    }
}
