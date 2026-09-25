import AdDetectionCore
import Foundation

/// Schema-2 artifact metadata.  It is deliberately separate from the V6
/// `AdModelConfig`; a V6 model can never accidentally satisfy this contract.
struct AdNextGenModelConfig: Codable, Sendable {
    static let baselineHeads: Set<String> = ["adness", "paidness", "skipability", "ad_start", "ad_end", "break_membership"]
    let schemaVersion: Int
    let modelVersion: String
    let experimental: Bool
    let gatePassed: Bool
    let labelBasis: String
    let contextSecondsEachSide: Double
    let temporalBackend: String
    let decoderPolicy: NextGenHSMMDecoder.Policy
    let boundaryPolicy: NextGenBoundaryRefiner.Policy
    let postCutIterations: Int
    let postCutEnabled: Bool
    let residualThreshold: Double
    let modelSHA256: String?
    let priorSHA256: String?
    let retrievalSHA256: String?
    let featureContract: Int
    let targetContract: String?
    let deliveryStyleSupervision: Bool
    let encoderSHA256: String?
    let calibrationSHA256: String?
    let vocabularySHA256: String?
    /// Set only by the artifact validator after checking the bound release gate.
    let qualificationVerified: Bool
    let supportedHeads: Set<String>

    init(schemaVersion: Int = 2, modelVersion: String, experimental: Bool = true,
         gatePassed: Bool = false, labelBasis: String,
         contextSecondsEachSide: Double = 60,
         temporalBackend: String = "tcn",
         decoderPolicy: NextGenHSMMDecoder.Policy = .init(),
         boundaryPolicy: NextGenBoundaryRefiner.Policy = .init(),
         postCutIterations: Int = 2, residualThreshold: Double = 0.78, postCutEnabled: Bool = true,
         modelSHA256: String? = nil, priorSHA256: String? = nil,
         retrievalSHA256: String? = nil, featureContract: Int = 2,
         targetContract: String? = nil, deliveryStyleSupervision: Bool = false,
         encoderSHA256: String? = nil, calibrationSHA256: String? = nil,
         vocabularySHA256: String? = nil, qualificationVerified: Bool = false,
         supportedHeads: Set<String> = AdNextGenModelConfig.baselineHeads) {
        self.schemaVersion = schemaVersion
        self.modelVersion = modelVersion
        self.experimental = experimental
        self.gatePassed = gatePassed
        self.labelBasis = labelBasis
        self.contextSecondsEachSide = contextSecondsEachSide
        self.temporalBackend = temporalBackend
        self.decoderPolicy = decoderPolicy
        self.boundaryPolicy = boundaryPolicy
        self.postCutIterations = postCutIterations
        self.postCutEnabled = postCutEnabled
        self.residualThreshold = residualThreshold
        self.modelSHA256 = modelSHA256
        self.priorSHA256 = priorSHA256
        self.retrievalSHA256 = retrievalSHA256
        self.featureContract = featureContract
        self.targetContract = targetContract
        self.deliveryStyleSupervision = deliveryStyleSupervision
        self.encoderSHA256 = encoderSHA256
        self.calibrationSHA256 = calibrationSHA256
        self.vocabularySHA256 = vocabularySHA256
        self.qualificationVerified = qualificationVerified
        self.supportedHeads = supportedHeads
    }

    var isReleaseEligible: Bool {
        schemaVersion == 2 && featureContract == 2 && !experimental && gatePassed &&
            targetContract == "known-duration-v2" && qualificationVerified
    }

    func validate() throws {
        guard schemaVersion == 2, featureContract == 2, !modelVersion.isEmpty,
              targetContract == nil || ["known-duration-v2", "legacy-unspecified"].contains(targetContract!),
              temporalBackend == "tcn",
              (30.0...120.0).contains(contextSecondsEachSide),
              (0...2).contains(postCutIterations), residualThreshold.isFinite,
              (0...1).contains(residualThreshold) else {
            throw AdNextGenModelAdapterError.invalidConfiguration
        }
        guard Self.baselineHeads.isSubset(of: supportedHeads),
              supportedHeads.isSubset(of: Self.baselineHeads.union(["types", "bridge"])),
              (priorSHA256 == nil) == (retrievalSHA256 == nil),
              priorSHA256.map(Self.isSHA256) ?? true,
              retrievalSHA256.map(Self.isSHA256) ?? true,
              decoderPolicy.minAdSeconds > 0, decoderPolicy.maxAdSeconds > decoderPolicy.minAdSeconds,
              decoderPolicy.maxContentSegmentSeconds > 0, decoderPolicy.maxBridgeSeconds >= 0,
              (1...8192).contains(decoderPolicy.maximumDecodedUnits),
              (1...64).contains(decoderPolicy.maximumBreaks),
              (0...1).contains(decoderPolicy.minimumSkipConfidence),
              (0...1).contains(decoderPolicy.minimumBlockConfidence),
              decoderPolicy.boundaryEventPrior > 0, decoderPolicy.boundaryEventPrior < 1,
              [decoderPolicy.minAdSeconds, decoderPolicy.maxAdSeconds, decoderPolicy.maxContentSegmentSeconds,
               decoderPolicy.maxBridgeSeconds, decoderPolicy.bridgePenaltyPerSecond, decoderPolicy.transitionCost,
               decoderPolicy.adnessWeight, decoderPolicy.paidnessWeight, decoderPolicy.skipabilityWeight,
               decoderPolicy.repeatWeight, decoderPolicy.boundaryWeight, decoderPolicy.durationWeight,
               decoderPolicy.priorWeight, decoderPolicy.contentRiskWeight].allSatisfy(\.isFinite) else {
            throw AdNextGenModelAdapterError.invalidConfiguration
        }
        if gatePassed && !isReleaseEligible {
            throw AdNextGenModelAdapterError.releaseGateFailed(labelBasis)
        }
    }

    private static func isSHA256(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Supervision masks apply before decoding, including for injected/replay
/// adapters. Transcript categories never imply audio delivery style.
enum NextGenOutputContract {
    static func typeScores(_ scores: [String: Double], config: AdNextGenModelConfig) -> [String: Double] {
        guard config.supportedHeads.contains("types") else { return ["unknown": 1] }
        guard !config.deliveryStyleSupervision else { return scores }
        let unsupported: Set<String> = ["paid_host_read", "paid_produced", "dynamic_inserted", "sponsorship_acknowledgment"]
        var result = scores.filter { !unsupported.contains($0.key) }
        result["unknown", default: 0] += scores.filter { unsupported.contains($0.key) }.values.reduce(0, +)
        return result
    }

    static func apply(_ prediction: AdNextGenModelPrediction,
                      config: AdNextGenModelConfig) -> AdNextGenModelPrediction {
        let local = prediction.local.map { row in
            let raw = row.typeScores.isEmpty ? [row.adType.rawValue: 1.0] : row.typeScores
            let scores = typeScores(raw, config: config)
            let type = NextGenAdType.allCases.max {
                scores[$0.rawValue, default: 0] < scores[$1.rawValue, default: 0]
            } ?? .unknown
            return NextGenLocalEvidence(adness: row.adness, paidness: row.paidness,
                skipability: row.skipability, adStart: row.adStart, adEnd: row.adEnd,
                adType: scores.isEmpty ? .unknown : type, sponsor: nil,
                repeatMatch: row.repeatMatch, typeScores: scores, entityScores: [:])
        }
        let temporal = prediction.temporal.map { row in
            NextGenTemporalEvidence(adness: row.adness, paidness: row.paidness,
                adStart: row.adStart, adEnd: row.adEnd, breakMembership: row.breakMembership,
                bridge: config.supportedHeads.contains("bridge") ? row.bridge : 0,
                typeScores: typeScores(row.typeScores, config: config),
                entityScores: [:], skipability: row.skipability)
        }
        return AdNextGenModelPrediction(units: prediction.units, local: local, temporal: temporal,
                                       version: prediction.version, calibrated: prediction.calibrated)
    }
}

struct AdNextGenModelPrediction: Sendable {
    let units: [NextGenEvidenceUnit]
    let local: [NextGenLocalEvidence]
    let temporal: [NextGenTemporalEvidence]
    let version: String
    let calibrated: Bool
}

protocol AdNextGenModelAdapter: Sendable {
    var version: String { get }
    var isCalibrated: Bool { get }
    var config: AdNextGenModelConfig { get }
    var runtimeMemory: AdNextGenRuntimeMemory? { get }

    func prediction(
        for units: [NextGenEvidenceUnit],
        episodeDuration: Double,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> AdNextGenModelPrediction
}

extension AdNextGenModelAdapter {
    var runtimeMemory: AdNextGenRuntimeMemory? { nil }
}

enum AdNextGenModelAdapterError: Error, Equatable, LocalizedError, Sendable {
    case invalidConfiguration
    case releaseGateFailed(String)
    case invalidEvidenceLengths
    case missingExactAudioEvidence

    var errorDescription: String? {
        switch self {
        case .invalidConfiguration: return "The next-generation model configuration is invalid."
        case .releaseGateFailed(let basis): return "The next-generation artifact is not release eligible: \(basis)."
        case .invalidEvidenceLengths: return "The next-generation model did not return dense evidence-aligned outputs."
        case .missingExactAudioEvidence: return "Next-generation scoring requires acoustic features from this episode's exact local audio."
        }
    }
}
