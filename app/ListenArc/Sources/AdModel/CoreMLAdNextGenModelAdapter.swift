import AdDetectionCore
import CoreML
import CryptoKit
import Foundation

private final class NextGenCoreMLInput: NSObject, MLFeatureProvider, @unchecked Sendable {
    private let values: [String: MLFeatureValue]

    init(_ arrays: [String: MLMultiArray]) {
        values = arrays.mapValues { MLFeatureValue(multiArray: $0) }
        super.init()
    }

    var featureNames: Set<String> { Set(values.keys) }
    func featureValue(for featureName: String) -> MLFeatureValue? { values[featureName] }
}

private final class NextGenCoreMLModelBox: @unchecked Sendable {
    private let model: MLModel

    init(_ model: MLModel) { self.model = model }

    func prediction(from input: NextGenCoreMLInput) async throws -> MLFeatureProvider {
        try await model.prediction(from: input)
    }
}

struct NextGenExportReport: Decodable, Sendable {
    let schema: Int
    let modelVersion: String
    let contextSecondsEachSide: Double
    let temporalBackend: String
    let experimental: Bool
    let installed: Bool
    let releaseEligible: Bool
    let labelBasis: String
    let packageSha256: [String: String]
    let outputs: [String]
    let assetSha256: [String: String]?
    let textEncoderContract: String?
    let featureContract: Int?
    let temporalSkipability: Bool?
    let decoderPolicy: NextGenHSMMDecoder.Policy?
    let boundaryPolicy: NextGenBoundaryRefiner.Policy?
    let targetContract: String?
    let deliveryStyleSupervision: Bool?
    let supportedHeads: [String]?
    let checkpointSha256: String?
    let backboneFingerprint: String?
    let verificationPolicy: VerificationPolicy?

    struct VerificationPolicy: Decodable, Equatable, Sendable {
        let enabled: Bool
        let maxIterations: Int
        let repairThreshold: Double

        private enum CodingKeys: String, CodingKey { case enabled, maxIterations, repairThreshold }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled)
                ?? (values.contains(.maxIterations) || values.contains(.repairThreshold))
            let iterations = try values.decodeIfPresent(Int.self, forKey: .maxIterations) ?? (enabled ? 2 : 0)
            guard (0...2).contains(iterations) else { throw AdNextGenModelAdapterError.invalidConfiguration }
            maxIterations = enabled ? iterations : 0
            repairThreshold = try values.decodeIfPresent(Double.self, forKey: .repairThreshold) ?? 0.78
        }
    }
}

struct NextGenCalibrationFile: Decodable {
    let maps: [String: NextGenPlattMap]
}

/// Concrete runtime used by AdModelStore and explicit experimental parity runs.
/// The same artifact validation precedes both routes; only a qualified release
/// can be selected by normal preparation.
actor CoreMLAdNextGenModelAdapter: AdNextGenModelAdapter {
    static let outputNames = [
        "local_adness", "local_boundary", "local_type", "local_entity", "local_signals",
        "temporal_adness", "temporal_boundary", "temporal_break_membership", "temporal_type", "temporal_entity",
    ]
    private static let maximumUnits = 8_192
    private static let tokenWidth = 512

    nonisolated let version: String
    nonisolated let isCalibrated: Bool
    nonisolated let config: AdNextGenModelConfig
    nonisolated let runtimeMemory: AdNextGenRuntimeMemory?

    private let textModel: NextGenCoreMLModelBox
    private let scorerModel: NextGenCoreMLModelBox
    private let tokenizer: WordPiece
    private let embeddingWidth: Int
    private let featureWidth: Int
    private let centerPooling: Bool
    private let calibration: [String: NextGenPlattMap]
    private let temporalAdWidth: Int

    init(directory: URL, vocabularyURL: URL? = nil) throws {
        let artifact = try AdNextGenArtifact(directory: directory)
        let report = artifact.report
        let calibration = artifact.calibration

        let textPackage = directory.appending(path: "AdNextGenText.mlpackage")
        let scorerPackage = directory.appending(path: "AdNextGenScorer.mlpackage")
        let loadedText = try Self.loadModel(at: textPackage, cacheKey: report.packageSha256["AdNextGenText.mlpackage"]!)
        let loadedScorer = try Self.loadModel(at: scorerPackage, cacheKey: report.packageSha256["AdNextGenScorer.mlpackage"]!)
        guard Self.hasFeatures(
            model: loadedText,
            inputs: report.schema == 2 ? ["input_ids", "attention_mask", "pooling_mask"] : ["input_ids", "attention_mask"],
            outputs: ["context_embedding"]
        ), Self.hasFeatures(
            model: loadedScorer,
            inputs: ["embeddings", "features"],
            outputs: Set(Self.outputNames)
        ),
        let scorerEmbeddingShape = loadedScorer.modelDescription.inputDescriptionsByName["embeddings"]?.multiArrayConstraint?.shape,
        let scorerFeatureShape = loadedScorer.modelDescription.inputDescriptionsByName["features"]?.multiArrayConstraint?.shape,
        let scorerEmbeddingWidth = scorerEmbeddingShape.last?.intValue,
        let scorerFeatureWidth = scorerFeatureShape.last?.intValue,
        scorerEmbeddingWidth > 0,
        scorerFeatureWidth == 32 else {
            throw AdNextGenModelAdapterError.invalidConfiguration
        }

        self.version = report.modelVersion
        self.calibration = calibration
        self.isCalibrated = !calibration.isEmpty
        self.centerPooling = report.schema == 2
        self.temporalAdWidth = report.temporalSkipability == true ? 3 : 2
        self.config = artifact.config
        self.runtimeMemory = artifact.runtimeMemory
        self.textModel = NextGenCoreMLModelBox(loadedText)
        self.scorerModel = NextGenCoreMLModelBox(loadedScorer)
        // The exported text encoder has a flexible sequence axis; Core ML may
        // omit a fixed output shape for that embedding. The scorer input is the
        // authoritative fixed-width contract, and prediction validates the
        // actual output count against it for every batch.
        self.embeddingWidth = scorerEmbeddingWidth
        self.featureWidth = scorerFeatureWidth
        let selectedVocabulary = report.schema == 2 ? directory.appending(path: "vocab.txt") : vocabularyURL
        self.tokenizer = try selectedVocabulary.map {
            try WordPiece(vocabularyURL: $0, bertCompatible: true)
        } ?? WordPiece(bertCompatible: true)
    }

    func prediction(
        for units: [NextGenEvidenceUnit],
        episodeDuration: Double,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> AdNextGenModelPrediction {
        try Task.checkCancellation()
        guard episodeDuration.isFinite, episodeDuration > 0,
              units.count <= Self.maximumUnits else {
            throw AdNextGenModelAdapterError.invalidConfiguration
        }
        if units.isEmpty {
            return AdNextGenModelPrediction(units: [], local: [], temporal: [], version: version, calibrated: isCalibrated)
        }
        guard units.allSatisfy({
            $0.audio["missing"] == 0 && $0.audio["feature_version"] == 1
                && $0.audio["rms"] != nil && $0.audio["spectral_centroid"] != nil
        }) else {
            throw AdNextGenModelAdapterError.missingExactAudioEvidence
        }

        let tokenized = units.map { tokenizer.encode($0.text) }
        var embeddings = [Float](repeating: 0, count: units.count * embeddingWidth)
        let batchLimit = 16
        let batchCount = (units.count + batchLimit - 1) / batchLimit
        for batchIndex in 0..<batchCount {
            try Task.checkCancellation()
            let start = batchIndex * batchLimit
            let end = min(units.count, start + batchLimit)
            let count = end - start
            let ids = try MLMultiArray(
                shape: [NSNumber(value: count), NSNumber(value: Self.tokenWidth)], dataType: .int32)
            let mask = try MLMultiArray(
                shape: [NSNumber(value: count), NSNumber(value: Self.tokenWidth)], dataType: .int32)
            let poolingMask = try MLMultiArray(
                shape: [NSNumber(value: count), NSNumber(value: Self.tokenWidth)], dataType: .int32)
            for row in 0..<count {
                let context = Self.contextTokens(
                    for: start + row, units: units, tokenized: tokenized,
                    secondsEachSide: config.contextSecondsEachSide)
                let sequence = context.ids
                for column in 0..<Self.tokenWidth {
                    let value = column < sequence.count ? sequence[column] : 0
                    ids[[NSNumber(value: row), NSNumber(value: column)]] = NSNumber(value: value)
                    mask[[NSNumber(value: row), NSNumber(value: column)]] = NSNumber(value: column < sequence.count ? 1 : 0)
                    poolingMask[[NSNumber(value: row), NSNumber(value: column)]] = NSNumber(value: column < context.pooling.count ? context.pooling[column] : 0)
                }
            }
            var inputArrays = ["input_ids": ids, "attention_mask": mask]
            if centerPooling { inputArrays["pooling_mask"] = poolingMask }
            let provider = NextGenCoreMLInput(inputArrays)
            let output = try await textModel.prediction(from: provider)
            let values = try Self.output(output, named: "context_embedding")
            guard values.count == count * embeddingWidth else {
                throw AdNextGenModelAdapterError.invalidEvidenceLengths
            }
            embeddings.replaceSubrange(start * embeddingWidth..<end * embeddingWidth, with: values)
            progress?(0.65 * Double(batchIndex + 1) / Double(batchCount))
        }

        let features = units.enumerated().flatMap { index, unit in
            Self.featureRow(unit: unit, index: index, units: units, duration: episodeDuration)
        }
        guard features.count == units.count * featureWidth else {
            throw AdNextGenModelAdapterError.invalidEvidenceLengths
        }
        let embeddingArray = try MLMultiArray(
            shape: [1, units.count, embeddingWidth].map { NSNumber(value: $0) }, dataType: .float32)
        let featureArray = try MLMultiArray(
            shape: [1, units.count, featureWidth].map { NSNumber(value: $0) }, dataType: .float32)
        for index in embeddings.indices {
            let row = index / embeddingWidth
            let column = index % embeddingWidth
            embeddingArray[[0, row, column].map { NSNumber(value: $0) }] = NSNumber(value: embeddings[index])
        }
        for index in features.indices {
            let row = index / featureWidth
            let column = index % featureWidth
            featureArray[[0, row, column].map { NSNumber(value: $0) }] = NSNumber(value: features[index])
        }
        progress?(0.70)
        try Task.checkCancellation()
        let scorerInput = NextGenCoreMLInput(["embeddings": embeddingArray, "features": featureArray])
        let scores = try await scorerModel.prediction(from: scorerInput)
        try Task.checkCancellation()
        let localAd = try Self.output(scores, named: "local_adness")
        let localBoundary = try Self.output(scores, named: "local_boundary")
        let localType = try Self.output(scores, named: "local_type")
        let localEntity = try Self.output(scores, named: "local_entity")
        let temporalAd = try Self.output(scores, named: "temporal_adness")
        let temporalBoundary = try Self.output(scores, named: "temporal_boundary")
        let temporalBreak = try Self.output(scores, named: "temporal_break_membership")
        let temporalType = try Self.output(scores, named: "temporal_type")
        let temporalEntity = try Self.output(scores, named: "temporal_entity")
        let typeCount = NextGenAdType.allCases.count
        guard localAd.count == units.count * 3,
              localBoundary.count == units.count * 2,
              localType.count == units.count * typeCount,
              localEntity.count % units.count == 0,
              temporalAd.count == units.count * temporalAdWidth,
              temporalBoundary.count == units.count * 3,
              temporalBreak.count == units.count,
              temporalType.count == units.count * typeCount,
              temporalEntity.count % units.count == 0 else {
            throw AdNextGenModelAdapterError.invalidEvidenceLengths
        }
        let local = units.indices.map { index in
            NextGenLocalEvidence(
                adness: probability("local.adness", localAd[index * 3]),
                paidness: probability("local.paidness", localAd[index * 3 + 1]),
                skipability: probability("local.skipability", localAd[index * 3 + 2]),
                adStart: probability("local.ad_start", localBoundary[index * 2]),
                adEnd: probability("local.ad_end", localBoundary[index * 2 + 1]),
                adType: .unknown,
                typeScores: Self.typeScores(localType, row: index, width: typeCount),
                entityScores: [:])
        }
        let temporal = units.indices.map { index in
            NextGenTemporalEvidence(
                adness: probability("temporal.adness", temporalAd[index * temporalAdWidth]),
                paidness: probability("temporal.paidness", temporalAd[index * temporalAdWidth + 1]),
                adStart: probability("temporal.ad_start", temporalBoundary[index * 3]),
                adEnd: probability("temporal.ad_end", temporalBoundary[index * 3 + 1]),
                breakMembership: Self.sigmoid(temporalBreak[index]),
                bridge: probability("temporal.bridge", temporalBoundary[index * 3 + 2]),
                typeScores: Self.typeScores(temporalType, row: index, width: typeCount),
                entityScores: [:],
                skipability: temporalAdWidth == 3 ? probability("temporal.skipability", temporalAd[index * temporalAdWidth + 2]) : nil)
        }
        progress?(1)
        return NextGenOutputContract.apply(AdNextGenModelPrediction(
            units: units, local: local, temporal: temporal, version: version, calibrated: isCalibrated), config: config)
    }

    private func probability(_ name: String, _ logit: Float) -> Double {
        calibration[name]?.probability(logit: Double(logit)) ?? Self.sigmoid(logit)
    }

    static func contextTokens(
        for index: Int,
        units: [NextGenEvidenceUnit],
        tokenized: [[Int32]],
        secondsEachSide: Double
    ) -> (ids: [Int32], pooling: [Int32]) {
        let target = units[index]
        let midpoint = (target.quality["virtual_context_start", default: target.start] + target.quality["virtual_context_end", default: target.end]) / 2
        let left = units.indices.filter {
            $0 < index && units[$0].quality["virtual_context_end", default: units[$0].end] >= midpoint - secondsEachSide
        }.flatMap { tokenized[$0] }
        let center = tokenized[index]
        let right = units.indices.filter {
            $0 > index && units[$0].quality["virtual_context_start", default: units[$0].start] <= midpoint + secondsEachSide
        }.flatMap { tokenized[$0] }
        let contentLimit = Self.tokenWidth - 2
        let centerTokens = Array(center.prefix(contentLimit))
        let contextBudget = max(0, contentLimit - centerTokens.count)
        var leftCount = min(left.count, contextBudget / 2)
        var rightCount = min(right.count, contextBudget - leftCount)
        let leftRemaining = contextBudget - leftCount - rightCount
        if leftRemaining > 0 { leftCount += min(left.count - leftCount, leftRemaining) }
        let rightRemaining = contextBudget - leftCount - rightCount
        if rightRemaining > 0 { rightCount += min(right.count - rightCount, rightRemaining) }
        let ids: [Int32] = [101] + Array(left.suffix(leftCount)) + centerTokens
            + Array(right.prefix(rightCount)) + [102]
        var pooling = [Int32](repeating: 0, count: ids.count)
        if centerTokens.isEmpty { pooling[0] = 1 }
        else { for position in (1 + leftCount)..<(1 + leftCount + centerTokens.count) { pooling[position] = 1 } }
        return (ids, pooling)
    }

    static func featureRow(
        unit: NextGenEvidenceUnit, index: Int, units: [NextGenEvidenceUnit], duration: Double
    ) -> [Float] {
        let text = unit.text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
        let openers = ["this episode is brought to you by", "this portion is sponsored by",
                       "today's episode is sponsored by", "we're sponsored by", "our sponsor",
                       "a word from our sponsor"]
        let opener = openers.contains(where: text.contains)
        let cta = ["visit ", "learn more", "sign up", "get ", "try ", "save "].contains(where: text.contains)
            || text.range(of: #"\b(?:use|code|promo|offer)\b"#, options: .regularExpression) != nil
        let commercial = ["sponsored", "sponsor", "brought to you", "discount", "subscription",
                          "free trial", "limited time", "ingredients", "clinically", "shipping",
                          "customers", "available at"].contains(where: text.contains)
        let url = text.range(of: #"\b(?:https?://|www\.)\S+"#,
                             options: .regularExpression) != nil
        let selfPromo = ["subscribe to the show", "support the show", "our patreon", "our merch"]
            .contains(where: text.contains)
        var row = [Float](repeating: 0, count: 32)
        row[0] = Float(unit.start / max(1e-6, duration))
        row[1] = Float(log1p(unit.start) / 10)
        row[2] = Float(log1p(max(0, duration - unit.end)) / 10)
        row[3] = Float(unit.duration / 5)
        row[4] = index == 0 ? 1 : 0
        row[5] = index == units.count - 1 ? 1 : 0
        row[6] = opener ? 1 : 0
        row[7] = cta ? 1 : 0
        row[8] = commercial ? 1 : 0
        row[9] = url ? 1 : 0
        row[10] = selfPromo ? 1 : 0
        row[11] = 0 // No exact-creative registry is bound to this export.
        row[12] = Float(unit.quality["synthetic_word_timing", default: 0])
        row[13] = Float(unit.audio["music_likelihood", default: 0])
        row[14] = Float(unit.audio["acoustic_change", default: 0])
        row[15] = Float(unit.audio["rms", default: 0])
        row[16] = Float(unit.audio["spectral_centroid", default: 0])
        row[17] = Float(unit.audio["spectral_flatness", default: 0])
        row[18] = Float(unit.audio["acoustic_change", default: 0])
        row[19] = Float(unit.audio["missing", default: 1])
        row[20] = 0
        return row
    }

    private static func typeScores(_ values: [Float], row: Int, width: Int) -> [String: Double] {
        let logits = values[(row * width)..<((row + 1) * width)]
        let maximum = logits.max() ?? 0
        let probabilities = logits.map { exp(Double($0 - maximum)) }
        let total = max(1e-12, probabilities.reduce(0, +))
        return Dictionary(uniqueKeysWithValues: zip(NextGenAdType.allCases, probabilities).map {
            ($0.0.rawValue, $0.1 / total)
        })
    }

    private static func argmax(_ values: ArraySlice<Float>) -> Int {
        values.enumerated().max(by: { $0.element < $1.element })?.offset ?? 0
    }

    private static func sigmoid(_ value: Float) -> Double {
        let bounded = max(-30, min(30, Double(value)))
        return 1 / (1 + exp(-bounded))
    }

    private static func output(_ provider: MLFeatureProvider, named name: String) throws -> [Float] {
        guard let array = provider.featureValue(for: name)?.multiArrayValue else {
            throw AdModelDetectorError.missingOutput(name)
        }
        let count = array.count
        switch array.dataType {
        case .float32:
            let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: count)
            let values = Array(UnsafeBufferPointer(start: pointer, count: count))
            guard values.allSatisfy(\.isFinite) else { throw AdModelDetectorError.nonFiniteOutput }
            return values
        case .float16:
            let pointer = array.dataPointer.bindMemory(to: Float16.self, capacity: count)
            let values = UnsafeBufferPointer(start: pointer, count: count).map(Float.init)
            guard values.allSatisfy(\.isFinite) else { throw AdModelDetectorError.nonFiniteOutput }
            return values
        case .double:
            let pointer = array.dataPointer.bindMemory(to: Double.self, capacity: count)
            let values = UnsafeBufferPointer(start: pointer, count: count).map(Float.init)
            guard values.allSatisfy(\.isFinite) else { throw AdModelDetectorError.nonFiniteOutput }
            return values
        default:
            throw AdModelDetectorError.invalidOutputShape(array.shape.map(\.intValue))
        }
    }

    private static func hasFeatures(model: MLModel, inputs: Set<String>, outputs: Set<String>) -> Bool {
        inputs.isSubset(of: Set(model.modelDescription.inputDescriptionsByName.keys))
            && outputs.isSubset(of: Set(model.modelDescription.outputDescriptionsByName.keys))
    }

    private static func loadModel(at package: URL, cacheKey: String) throws -> MLModel {
        let cache = URL.cachesDirectory.appending(path: "AdNextGenModels", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let compiled = cache.appending(path: cacheKey + ".mlmodelc", directoryHint: .isDirectory)
        if !FileManager.default.fileExists(atPath: compiled.path) {
            let temporary = try MLModel.compileModel(at: package)
            do { try FileManager.default.moveItem(at: temporary, to: compiled) }
            catch {
                if !FileManager.default.fileExists(atPath: compiled.path) { throw error }
            }
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        return try MLModel(contentsOf: compiled, configuration: configuration)
    }

    static func packageSHA256(_ package: URL) throws -> String {
        guard FileManager.default.fileExists(atPath: package.path) else {
            throw AdNextGenModelAdapterError.invalidConfiguration
        }
        let enumerator = FileManager.default.enumerator(
            at: package, includingPropertiesForKeys: [.isRegularFileKey])
        let files = (enumerator?.allObjects as? [URL] ?? []).filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.path < $1.path }
        guard !files.isEmpty else { throw AdNextGenModelAdapterError.invalidConfiguration }
        var digest = CryptoKit.SHA256()
        for file in files {
            let relative = String(file.path.dropFirst(package.path.count + 1))
            digest.update(data: Data(relative.utf8))
            digest.update(data: Data([0]))
            let handle = try FileHandle(forReadingFrom: file)
            do {
                while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty {
                    digest.update(data: data)
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            digest.update(data: Data([0]))
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
