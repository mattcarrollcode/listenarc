import Foundation

/// The versioned, data-driven policy used by `AdEngine`.
///
/// Detection decisions must be adjustable without rebuilding the app. Keep
/// the shipped values in `Resources/AdModel/engine-policy.json`; the
/// memberwise initializer exists for pure tests and for importer validation.
public struct AdEnginePolicy: Codable, Equatable, Sendable {
    public let policyVersion: String
    public let absoluteMinBlockSeconds: Double
    public let singleLine: SingleLine
    public let mergeGapSeconds: Double
    public let acceptLogOdds: Double
    public let prior: Prior
    public let evidence: Evidence
    public let decode: Decode
    public let rules: Rules

    /// The permissive floor used when a policy does not select the
    /// hysteresis decoder. It is intentionally separate from the model
    /// release's calibrated threshold.
    public let modelCandidateProbabilityFloor: Double
    public let modelOnly: ModelOnly
    public let longRange: LongRange
    public let brandStopwords: [String]

    /// Tag every block the lexical detector and the model produced, with no
    /// engine-side filtering: no rule vetoes, no duration floors, no
    /// single-line sanity check, and no accept-score threshold. Model lines
    /// become intervals by plain thresholding at `decode.enterThreshold`
    /// rather than through the semi-Markov decoder.
    ///
    /// Two properties survive because neither is an engine restriction: an
    /// uncalibrated release still cannot produce an active block, and the
    /// user's "Skip model-detected ads" setting still suppresses model-only
    /// blocks. Production skips gated-only scoring, long-range features,
    /// rules, and traces in this mode. Tests and benchmark tooling request a
    /// trace explicitly when they need the counterfactual gated explanation.
    /// This remains temporary until the matrix benchmark establishes a gated
    /// policy with acceptable recall; `acceptLogOdds` is inert until then.
    public let passthrough: Bool

    public struct SingleLine: Codable, Equatable, Sendable {
        public let minSeconds: Double
        public let requireOpenerAndCTA: Bool

        public init(minSeconds: Double = 12.0, requireOpenerAndCTA: Bool = true) {
            self.minSeconds = minSeconds
            self.requireOpenerAndCTA = requireOpenerAndCTA
        }
    }

    public struct Prior: Codable, Equatable, Sendable {
        public let preRollSeconds: Double
        public let preRollLogOdds: Double
        public let postRollFraction: Double
        public let postRollLogOdds: Double
        public let midRollLogOdds: Double

        public init(preRollSeconds: Double = 180.0,
                    preRollLogOdds: Double = 0.8,
                    postRollFraction: Double = 0.90,
                    postRollLogOdds: Double = 0.6,
                    midRollLogOdds: Double = -0.3) {
            self.preRollSeconds = preRollSeconds
            self.preRollLogOdds = preRollLogOdds
            self.postRollFraction = postRollFraction
            self.postRollLogOdds = postRollLogOdds
            self.midRollLogOdds = midRollLogOdds
        }
    }

    public struct Evidence: Codable, Equatable, Sendable {
        public let openerLogOdds: Double
        public let ctaLogOdds: Double
        public let commercialLogOdds: Double

        public init(openerLogOdds: Double = 1.6,
                    ctaLogOdds: Double = 0.7,
                    commercialLogOdds: Double = 0.4) {
            self.openerLogOdds = openerLogOdds
            self.ctaLogOdds = ctaLogOdds
            self.commercialLogOdds = commercialLogOdds
        }
    }

    /// Decoder settings are in policy so hysteresis and semiCRF can be
    /// selected without a rebuild. Duration masses are required whenever the
    /// semiCRF mode is selected.
    public struct Decode: Codable, Equatable, Sendable {
        public enum Mode: String, Codable, Equatable, Sendable {
            case hysteresis
            case semiCRF
            case span
        }

        public let mode: Mode
        public let enterThreshold: Double
        public let stayThreshold: Double
        public let mergeGapLines: Int
        public let maxSegmentLines: Int
        public let enterAdCost: Double
        public let leaveAdCost: Double
        public let durationBinsSeconds: [Double]
        public let durationLogMass: [Double]
        public let span: AdSpanDecoder.Policy

        public init(mode: Mode = .hysteresis,
                    enterThreshold: Double = 0.96,
                    stayThreshold: Double = 0.50,
                    mergeGapLines: Int = 3,
                    maxSegmentLines: Int = 250,
                    enterAdCost: Double = 2.5,
                    leaveAdCost: Double = 2.5,
                    durationBinsSeconds: [Double] =
                        [4, 8, 15, 25, 40, 60, 90, 150, 250, 400, 700, 1300],
                    durationLogMass: [Double] = [],
                    span: AdSpanDecoder.Policy = .init()) {
            self.mode = mode
            self.enterThreshold = enterThreshold
            self.stayThreshold = stayThreshold
            self.mergeGapLines = mergeGapLines
            self.maxSegmentLines = maxSegmentLines
            self.enterAdCost = enterAdCost
            self.leaveAdCost = leaveAdCost
            self.durationBinsSeconds = durationBinsSeconds
            self.durationLogMass = durationLogMass
            self.span = span
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let modeValue = try c.decodeIfPresent(String.self, forKey: .mode)
            let mode: Mode
            if let modeValue {
                guard let decodedMode = Mode(rawValue: modeValue) else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .mode,
                        in: c,
                        debugDescription: "Unknown ad-engine decode mode: \(modeValue)")
                }
                mode = decodedMode
            } else {
                mode = .hysteresis
            }
            self.init(
                mode: mode,
                enterThreshold: try c.decodeIfPresent(Double.self, forKey: .enterThreshold)
                    ?? 0.96,
                stayThreshold: try c.decodeIfPresent(Double.self, forKey: .stayThreshold)
                    ?? 0.50,
                mergeGapLines: try c.decodeIfPresent(Int.self, forKey: .mergeGapLines) ?? 3,
                maxSegmentLines: try c.decodeIfPresent(Int.self, forKey: .maxSegmentLines)
                    ?? 250,
                enterAdCost: try c.decodeIfPresent(Double.self, forKey: .enterAdCost) ?? 2.5,
                leaveAdCost: try c.decodeIfPresent(Double.self, forKey: .leaveAdCost) ?? 2.5,
                durationBinsSeconds: try c.decodeIfPresent([Double].self,
                    forKey: .durationBinsSeconds)
                    ?? [4, 8, 15, 25, 40, 60, 90, 150, 250, 400, 700, 1300],
                durationLogMass: try c.decodeIfPresent([Double].self,
                    forKey: .durationLogMass) ?? [],
                span: try c.decodeIfPresent(AdSpanDecoder.Policy.self, forKey: .span) ?? .init())
        }

        private enum CodingKeys: String, CodingKey {
            case mode, enterThreshold, stayThreshold, mergeGapLines, maxSegmentLines
            case enterAdCost, leaveAdCost, durationBinsSeconds, durationLogMass, span
        }

    }

    public struct Rules: Codable, Equatable, Sendable {
        public let counterfactualVeto: Bool
        public let interrogativeVeto: Bool
        public let selfPromoDemote: Bool
        public let entityRepetitionConfirm: Bool
        public let entityRepetitionMinimum: Int
        public let entityMinimumTokenLength: Int
        public let counterfactualMarkers: [String]
        public let counterfactualWindowCharacters: Int
        public let interrogativeLeads: [String]
        public let selfPromotionPhrases: [String]
        public let selfPromotionActionWords: [String]
        /// Positive penalty applied when `selfPromoDemote` fires.
        public let selfPromoLogOdds: Double
        /// Positive confirmation contribution for persistent brand entities.
        public let entityRepetitionLogOdds: Double

        public init(counterfactualVeto: Bool = true,
             interrogativeVeto: Bool = true,
             selfPromoDemote: Bool = true,
             entityRepetitionConfirm: Bool = true,
             entityRepetitionMinimum: Int = 3,
             entityMinimumTokenLength: Int = 3,
             counterfactualMarkers: [String] = [],
             counterfactualWindowCharacters: Int = 0,
             interrogativeLeads: [String] = [],
             selfPromotionPhrases: [String] = [],
             selfPromotionActionWords: [String] = [],
             selfPromoLogOdds: Double = 1.0,
             entityRepetitionLogOdds: Double = 1.0) {
            self.counterfactualVeto = counterfactualVeto
            self.interrogativeVeto = interrogativeVeto
            self.selfPromoDemote = selfPromoDemote
            self.entityRepetitionConfirm = entityRepetitionConfirm
            self.entityRepetitionMinimum = entityRepetitionMinimum
            self.entityMinimumTokenLength = entityMinimumTokenLength
            self.counterfactualMarkers = counterfactualMarkers
            self.counterfactualWindowCharacters = counterfactualWindowCharacters
            self.interrogativeLeads = interrogativeLeads
            self.selfPromotionPhrases = selfPromotionPhrases
            self.selfPromotionActionWords = selfPromotionActionWords
            self.selfPromoLogOdds = selfPromoLogOdds
            self.entityRepetitionLogOdds = entityRepetitionLogOdds
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                counterfactualVeto: try c.decodeIfPresent(Bool.self,
                    forKey: .counterfactualVeto) ?? true,
                interrogativeVeto: try c.decodeIfPresent(Bool.self,
                    forKey: .interrogativeVeto) ?? true,
                selfPromoDemote: try c.decodeIfPresent(Bool.self,
                    forKey: .selfPromoDemote) ?? true,
                entityRepetitionConfirm: try c.decodeIfPresent(Bool.self,
                    forKey: .entityRepetitionConfirm) ?? true,
                entityRepetitionMinimum: try c.decodeIfPresent(Int.self,
                    forKey: .entityRepetitionMinimum) ?? 3,
                entityMinimumTokenLength: try c.decodeIfPresent(Int.self,
                    forKey: .entityMinimumTokenLength) ?? 3,
                counterfactualMarkers: try c.decodeIfPresent([String].self,
                    forKey: .counterfactualMarkers) ?? [],
                counterfactualWindowCharacters: try c.decodeIfPresent(Int.self,
                    forKey: .counterfactualWindowCharacters) ?? 0,
                interrogativeLeads: try c.decodeIfPresent([String].self,
                    forKey: .interrogativeLeads) ?? [],
                selfPromotionPhrases: try c.decodeIfPresent([String].self,
                    forKey: .selfPromotionPhrases) ?? [],
                selfPromotionActionWords: try c.decodeIfPresent([String].self,
                    forKey: .selfPromotionActionWords) ?? [],
                selfPromoLogOdds: try c.decodeIfPresent(Double.self,
                    forKey: .selfPromoLogOdds) ?? 1.0,
                entityRepetitionLogOdds: try c.decodeIfPresent(Double.self,
                    forKey: .entityRepetitionLogOdds) ?? 1.0)
        }

        private enum CodingKeys: String, CodingKey {
            case counterfactualVeto, interrogativeVeto, selfPromoDemote
            case entityRepetitionConfirm, entityRepetitionMinimum
            case entityMinimumTokenLength, counterfactualMarkers, counterfactualWindowCharacters
            case interrogativeLeads, selfPromotionPhrases, selfPromotionActionWords
            case selfPromoLogOdds, entityRepetitionLogOdds
        }
    }

    public struct ModelOnly: Codable, Equatable, Sendable {
        /// Whether model-only candidates may be emitted. Lexical candidates
        /// are never affected by this switch.
        public let emit: Bool
        public init(emit: Bool = true) {
            self.emit = emit
        }
    }

    public struct LongRange: Codable, Equatable, Sendable {
        public let openerDecaySeconds: Double
        public let openerRecencyLogOdds: Double
        public let entityWindowSeconds: Double
        public let entityPersistenceLogOdds: Double
        public let maxEntityPersistenceHits: Int
        public let ctaDistanceDecaySeconds: Double
        public let ctaProximityLogOdds: Double

        public init(openerDecaySeconds: Double = 180.0,
             openerRecencyLogOdds: Double = 0.35,
             entityWindowSeconds: Double = 300.0,
             entityPersistenceLogOdds: Double = 0.25,
             maxEntityPersistenceHits: Int = 3,
             ctaDistanceDecaySeconds: Double = 180.0,
             ctaProximityLogOdds: Double = 0.25) {
            self.openerDecaySeconds = openerDecaySeconds
            self.openerRecencyLogOdds = openerRecencyLogOdds
            self.entityWindowSeconds = entityWindowSeconds
            self.entityPersistenceLogOdds = entityPersistenceLogOdds
            self.maxEntityPersistenceHits = maxEntityPersistenceHits
            self.ctaDistanceDecaySeconds = ctaDistanceDecaySeconds
            self.ctaProximityLogOdds = ctaProximityLogOdds
        }
    }

    public init(policyVersion: String,
         absoluteMinBlockSeconds: Double,
         singleLine: SingleLine,
         mergeGapSeconds: Double,
         acceptLogOdds: Double,
         prior: Prior,
         evidence: Evidence,
         decode: Decode = Decode(),
         rules: Rules = Rules(),
         modelCandidateProbabilityFloor: Double = 0.5,
         modelOnly: ModelOnly = ModelOnly(),
         longRange: LongRange = LongRange(),
         brandStopwords: [String],
         passthrough: Bool = false) {
        self.passthrough = passthrough
        self.policyVersion = policyVersion
        self.absoluteMinBlockSeconds = absoluteMinBlockSeconds
        self.singleLine = singleLine
        self.mergeGapSeconds = mergeGapSeconds
        self.acceptLogOdds = acceptLogOdds
        self.prior = prior
        self.evidence = evidence
        self.decode = decode
        self.rules = rules
        self.modelCandidateProbabilityFloor = modelCandidateProbabilityFloor
        self.modelOnly = modelOnly
        self.longRange = longRange
        self.brandStopwords = brandStopwords
    }

    /// Decode and validate a policy before it can affect detection.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.policyVersion = try c.decode(String.self, forKey: .policyVersion)
        self.absoluteMinBlockSeconds = try c.decode(Double.self, forKey: .absoluteMinBlockSeconds)
        self.singleLine = try c.decode(SingleLine.self, forKey: .singleLine)
        self.mergeGapSeconds = try c.decode(Double.self, forKey: .mergeGapSeconds)
        self.acceptLogOdds = try c.decode(Double.self, forKey: .acceptLogOdds)
        self.prior = try c.decode(Prior.self, forKey: .prior)
        self.evidence = try c.decode(Evidence.self, forKey: .evidence)
        self.decode = try c.decodeIfPresent(Decode.self, forKey: .decode) ?? Decode()
        self.rules = try c.decodeIfPresent(Rules.self, forKey: .rules) ?? Rules()
        self.modelCandidateProbabilityFloor = try c.decodeIfPresent(
            Double.self, forKey: .modelCandidateProbabilityFloor) ?? 0.5
        self.modelOnly = try c.decodeIfPresent(ModelOnly.self, forKey: .modelOnly) ?? ModelOnly()
        self.longRange = try c.decodeIfPresent(LongRange.self, forKey: .longRange) ?? LongRange()
        self.brandStopwords = try c.decode([String].self, forKey: .brandStopwords)
        // Absent means "gated", so an older or imported policy cannot acquire
        // pass-through behaviour by omission.
        self.passthrough = try c.decodeIfPresent(Bool.self, forKey: .passthrough) ?? false
        try validate()
    }

    public func validate() throws {
        try decode.span.validate()
        guard !policyVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              absoluteMinBlockSeconds.isFinite,
              absoluteMinBlockSeconds >= 0,
              singleLine.minSeconds.isFinite,
              singleLine.minSeconds >= absoluteMinBlockSeconds,
              mergeGapSeconds.isFinite, mergeGapSeconds >= 0,
              acceptLogOdds.isFinite,
              prior.preRollSeconds.isFinite, prior.preRollSeconds >= 0,
              prior.postRollFraction >= 0, prior.postRollFraction <= 1,
              prior.preRollLogOdds.isFinite,
              prior.postRollLogOdds.isFinite,
              prior.midRollLogOdds.isFinite,
              evidence.openerLogOdds.isFinite,
              evidence.ctaLogOdds.isFinite,
              evidence.commercialLogOdds.isFinite,
              modelCandidateProbabilityFloor >= 0,
              modelCandidateProbabilityFloor <= 1,
              decode.enterThreshold >= 0, decode.enterThreshold <= 1,
              decode.stayThreshold >= 0, decode.stayThreshold <= 1,
              decode.stayThreshold <= decode.enterThreshold,
              decode.mergeGapLines >= 0,
              decode.maxSegmentLines > 0,
              decode.enterAdCost.isFinite, decode.enterAdCost >= 0,
              decode.leaveAdCost.isFinite, decode.leaveAdCost >= 0,
              rules.selfPromoLogOdds.isFinite, rules.selfPromoLogOdds >= 0,
              rules.entityRepetitionLogOdds.isFinite, rules.entityRepetitionLogOdds >= 0,
              rules.entityRepetitionMinimum > 0,
              rules.entityMinimumTokenLength > 0,
              rules.counterfactualWindowCharacters >= 0,
              longRange.openerDecaySeconds.isFinite, longRange.openerDecaySeconds > 0,
              longRange.entityWindowSeconds.isFinite, longRange.entityWindowSeconds > 0,
              longRange.maxEntityPersistenceHits > 0,
              longRange.ctaDistanceDecaySeconds.isFinite, longRange.ctaDistanceDecaySeconds > 0,
              longRange.openerRecencyLogOdds.isFinite,
              longRange.entityPersistenceLogOdds.isFinite,
              longRange.ctaProximityLogOdds.isFinite,
              decode.durationBinsSeconds.allSatisfy({ $0.isFinite && $0 > 0 }),
              !brandStopwords.isEmpty,
              brandStopwords.allSatisfy({
                  !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }),
              !rules.counterfactualVeto ||
                (!rules.counterfactualMarkers.isEmpty &&
                 rules.counterfactualWindowCharacters > 0),
              !rules.interrogativeVeto || !rules.interrogativeLeads.isEmpty,
              !rules.selfPromoDemote || !rules.selfPromotionPhrases.isEmpty else {
            throw AdEnginePolicyError.invalidValues
        }
        if decode.durationBinsSeconds.count > 1 {
            for pair in zip(decode.durationBinsSeconds, decode.durationBinsSeconds.dropFirst())
            where pair.1 <= pair.0 {
                throw AdEnginePolicyError.invalidValues
            }
        }
        guard decode.durationLogMass.isEmpty ||
                decode.durationLogMass.count == decode.durationBinsSeconds.count else {
            throw AdEnginePolicyError.invalidValues
        }
        guard decode.durationLogMass.allSatisfy(\.isFinite) else {
            throw AdEnginePolicyError.invalidValues
        }
        if decode.mode == .semiCRF && decode.durationLogMass.isEmpty {
            throw AdEnginePolicyError.invalidValues
        }
    }

    public static func load(from url: URL) throws -> AdEnginePolicy {
        let data = try Data(contentsOf: url)
        let policy = try JSONDecoder().decode(AdEnginePolicy.self, from: data)
        try policy.validate()
        return policy
    }

    public static func loadBundled(in bundle: Bundle = .main) throws -> AdEnginePolicy {
        let url = bundle.url(forResource: "engine-policy", withExtension: "json",
                             subdirectory: "AdModel")
            ?? bundle.url(forResource: "engine-policy", withExtension: "json")
        guard let url else { throw AdEnginePolicyError.missingBundledPolicy }
        return try load(from: url)
    }
}

public enum AdEnginePolicyError: Error, Equatable, LocalizedError, Sendable {
    case missingBundledPolicy
    case invalidValues
    case unreadable(URL)

    public var errorDescription: String? {
        switch self {
        case .missingBundledPolicy:
            return "The bundled ad-engine policy is missing."
        case .invalidValues:
            return "The ad-engine policy contains invalid values."
        case .unreadable(let url):
            return "The ad-engine policy could not be read at \(url.path)."
        }
    }
}
