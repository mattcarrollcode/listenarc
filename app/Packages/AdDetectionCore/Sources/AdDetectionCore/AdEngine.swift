import Foundation

public enum AdRejectionReason: String, Codable, Equatable, Sendable {
    case uncalibratedModelShadow = "policy:uncalibratedModelShadow"
    case modelOnlyDisabled = "policy:modelOnlyDisabled"
    case counterfactualVeto = "rule:counterfactualVeto"
    case interrogativeVeto = "rule:interrogativeVeto"
    case absoluteDuration = "gate:absoluteDuration"
    case singleLine = "gate:singleLine"
    case score = "gate:score"
    case shortSpan = "gate:shortSpan"
    case spanVerification = "gate:spanVerification"
}

public struct AdEngineRejection: Equatable, Sendable {
    public let start: Double
    public let end: Double
    public let reason: AdRejectionReason

    public init(start: Double, end: Double, reason: AdRejectionReason) {
        self.start = start
        self.end = end
        self.reason = reason
    }
}

/// The immutable output of one pure ad-engine pass. `rejected` and `trace`
/// intentionally retain candidate intervals instead of only counts, so the
/// benchmark census and the engine tests can attribute every decision to a
/// named rule or sanity gate. Production leaves both empty: they are built
/// only when a caller passes `collectTrace: true`.
public struct AdEngineResult: Sendable {
    public struct Block: Sendable, Equatable {
        public let start: Double
        public let end: Double
        public let confidence: Int
        public let source: SegmentSource
        public let evidence: [String]

        /// Exposed for benchmark/replay tooling. Existing persistence only
        /// needs the five fields above, so these have defaults in the init.
        public let score: Double
        public let lineRange: ClosedRange<Int>?

        public init(start: Double, end: Double, confidence: Int,
                    source: SegmentSource, evidence: [String], score: Double = 0,
                    lineRange: ClosedRange<Int>? = nil) {
            self.start = start
            self.end = end
            self.confidence = confidence
            self.source = source
            self.evidence = evidence
            self.score = score
            self.lineRange = lineRange
        }
    }

    public struct LineEvidence: Sendable, Equatable {
        public let lineIndex: Int
        public let start: Double
        public let end: Double
        public let modelProbability: Double?
        public let modelLogOdds: Double
        public let openerHits: Int
        public let ctaHits: Int
        public let commercialHits: Int
        public let position: String
        public let positionLogOdds: Double
        public let secondsSinceLastOpener: Double?
        public let persistentEntityCount: Int
        public let secondsToNearestCTA: Double?
        public let ctaProximityLogOdds: Double
        public let totalLogOdds: Double
    }

    /// One row per fused candidate, including candidates that were rejected.
    /// Keeping the full per-line features makes false alarms diagnosable
    /// without rerunning Core ML.
    public struct Trace: Sendable {
        public let start: Double
        public let end: Double
        public let source: SegmentSource
        public let includesLexical: Bool
        public let score: Double
        public let modelLogOdds: Double
        public let priorLogOdds: Double
        public let phraseCount: Int
        public let lineEvidence: [LineEvidence]
        public let accepted: Bool
        public let reasons: [String]

        public init(start: Double, end: Double, source: SegmentSource,
                    includesLexical: Bool, score: Double, modelLogOdds: Double,
                    priorLogOdds: Double, phraseCount: Int,
                    lineEvidence: [LineEvidence], accepted: Bool,
                    reasons: [String]) {
            self.start = start
            self.end = end
            self.source = source
            self.includesLexical = includesLexical
            self.score = score
            self.modelLogOdds = modelLogOdds
            self.priorLogOdds = priorLogOdds
            self.phraseCount = phraseCount
            self.lineEvidence = lineEvidence
            self.accepted = accepted
            self.reasons = reasons
        }
    }

    public let blocks: [Block]
    public let rejected: [AdEngineRejection]
    public let trace: [Trace]

    public init(blocks: [Block],
                rejected: [AdEngineRejection] = [],
                trace: [Trace] = []) {
        self.blocks = blocks
        self.rejected = rejected
        self.trace = trace
    }
}

public enum AdEngine {
    /// Runs the policy-driven pure engine. The model adapter supplies
    /// calibrated probabilities; this function has no Core ML, SwiftData, or
    /// UI dependencies.
    ///
    /// Runtime knobs are kept separate from the shipped policy so Settings
    /// can change model-only emission and an adapter can accurately report
    /// calibration status. An uncalibrated model is forced into the policy's
    /// auditable path and cannot be silently hidden by the runtime switch.
    public static func detect(
        transcript: [TranscriptSegment],
        episodeDuration: Double,
        lexical: [AdDetector.Block],
        modelProbabilities: [Double]?,
        policy: AdEnginePolicy,
        modelIsCalibrated: Bool = true,
        emitModelOnly: Bool? = nil,
        showTitle: String? = nil,
        signals: [AdDetector.Signal]? = nil,
        collectTrace: Bool = false,
        trainedBoundaries: AdSpanDecoder.Scores = .init()
    ) -> AdEngineResult {
        guard !transcript.isEmpty, !Task.isCancelled else {
            return AdEngineResult(blocks: [])
        }

        if policy.decode.mode == .span && !policy.passthrough {
            func usable(_ scores: [Double]) -> [Double] {
                modelIsCalibrated && scores.count == transcript.count
                    && scores.allSatisfy { $0.isFinite && (0...1).contains($0) } ? scores : []
            }
            return AdSpanDecoder.detect(
                transcript: transcript,
                probabilities: usable(modelProbabilities ?? []),
                lexical: lexical, enter: policy.decode.enterThreshold,
                stay: policy.decode.stayThreshold, policy: policy.decode.span,
                trained: .init(starts: usable(trainedBoundaries.starts), ends: usable(trainedBoundaries.ends),
                               verification: usable(trainedBoundaries.verification),
                               deferVerification: modelIsCalibrated && trainedBoundaries.deferVerification),
                emitModelOnly: modelIsCalibrated && (emitModelOnly ?? policy.modelOnly.emit),
                collectTrace: collectTrace)
        }

        let suppliedModel = modelProbabilities ?? []
        // An uncalibrated release is shadow-only. Keep a separate copy for
        // audit rejection rows below, but never let it alter active line
        // evidence, decoding, confidence, or lexical reconciliation.
        let model = modelIsCalibrated ? suppliedModel : []
        let lineFeatures = policy.passthrough && !collectTrace
            ? []
            : buildLineFeatures(
                transcript: transcript,
                modelProbabilities: modelIsCalibrated ? modelProbabilities : nil,
                episodeDuration: episodeDuration,
                policy: policy,
                signals: signals)

        // Pass-through takes the model at its word: every line at or above the
        // release's operating point is an ad line. The semi-Markov decoder is
        // a structural prior that can drop such lines, so it is bypassed here
        // rather than being asked to pass everything through.
        let modelIntervals = policy.passthrough
            ? thresholdedModelIntervals(
                transcript: transcript,
                modelProbabilities: model,
                policy: policy)
            : decodeModelIntervals(
                transcript: transcript,
                modelProbabilities: model,
                lineFeatures: lineFeatures,
                policy: policy)
        let lexicalIntervals = lexical.compactMap { block -> AdFusion.Interval? in
            guard validInterval(start: block.startSec, end: block.endSec) else { return nil }
            return AdFusion.Interval(start: block.startSec, end: block.endSec)
        }
        let shadowModelIntervals: [AdFusion.Interval]
        if !modelIsCalibrated && !suppliedModel.isEmpty {
            let shadowFeatures = buildLineFeatures(
                transcript: transcript,
                modelProbabilities: modelProbabilities,
                episodeDuration: episodeDuration,
                policy: policy,
                signals: signals)
            shadowModelIntervals = decodeModelIntervals(
                transcript: transcript,
                modelProbabilities: suppliedModel,
                lineFeatures: shadowFeatures,
                policy: policy)
        } else {
            shadowModelIntervals = []
        }
        let shadowRejections = collectTrace ? shadowModelIntervals.map {
            AdEngineRejection(
                start: $0.start,
                end: $0.end,
                reason: .uncalibratedModelShadow)
        } : []
        let fused = AdFusion.union(
            lexical: lexicalIntervals,
            model: modelIntervals,
            mergeGapSeconds: policy.mergeGapSeconds)

        guard !fused.isEmpty else {
            return AdEngineResult(blocks: [], rejected: shadowRejections)
        }

        // Calibration is part of the model release contract. Without it the
        // model remains visible to audit/benchmark traces but can never make
        // an active block, regardless of the runtime switch or policy.
        let shouldEmitModelOnly = modelIsCalibrated
            ? (emitModelOnly ?? policy.modelOnly.emit)
            : false

        var blocks = [AdEngineResult.Block]()
        var rejected = shadowRejections
        var traces = [AdEngineResult.Trace]()

        for candidate in fused {
            guard !Task.isCancelled else { return AdEngineResult(blocks: []) }
            let candidateLines = transcript.indices.filter {
                overlaps(start: candidate.start, end: candidate.end,
                         lineStart: transcript[$0].start, lineEnd: transcript[$0].end)
            }
            let lineIndices: [Int]
            if candidateLines.isEmpty {
                lineIndices = nearestLineIndices(
                    transcript: transcript, start: candidate.start, end: candidate.end)
            } else {
                lineIndices = candidateLines
            }

            let lexicalBlocks = lexical.filter {
                validInterval(start: $0.startSec, end: $0.endSec) &&
                    overlaps(start: candidate.start, end: candidate.end,
                             lineStart: $0.startSec, lineEnd: $0.endSec)
            }
            let includesLexical = candidate.includesLexical
            let source: SegmentSource = includesLexical ? .detector : .model

            // Pass-through production only needs boundaries, source,
            // confidence, and compact evidence. Everything below this branch
            // exists to score or explain a gated decision and cannot affect a
            // persisted row in this mode.
            if policy.passthrough && !collectTrace {
                guard includesLexical || (modelIsCalibrated && shouldEmitModelOnly) else {
                    continue
                }
                let lexicalEvidence = lexicalBlocks.flatMap(\.evidence)
                let probability = meanModelProbability(
                    lineIndices: lineIndices, modelProbabilities: model)
                blocks.append(AdEngineResult.Block(
                    start: candidate.start,
                    end: candidate.end,
                    confidence: confidencePercent(probability: probability),
                    source: source,
                    evidence: deduplicated(
                        lexicalEvidence + ["decode:passthrough", "policy:passthrough"]),
                    lineRange: lineIndices.first.flatMap { first in
                        lineIndices.last.map { first...$0 }
                    }))
                continue
            }

            let lineSignals = lineIndices.map { lineFeatures[$0] }
            let signalOpenerHits = lineSignals.reduce(0) { $0 + $1.openerHits }
            let signalCTAHits = lineSignals.reduce(0) { $0 + $1.ctaHits }
            let signalCommercialHits = lineSignals.reduce(0) { $0 + $1.commercialHits }
            let lexicalOpenerHits = lexicalBlocks.reduce(0) { $0 + $1.openerHits }
            let lexicalCTAHits = lexicalBlocks.reduce(0) { $0 + $1.ctaHits }
            let lexicalCommercialHits = lexicalBlocks.reduce(0) { $0 + $1.commercialHits }
            let openerHits = max(signalOpenerHits, lexicalOpenerHits)
            let ctaHits = max(signalCTAHits, lexicalCTAHits)
            let commercialHits = max(signalCommercialHits, lexicalCommercialHits)
            let phrases = evidencePhrases(lineIndices: lineIndices,
                                          lineFeatures: lineFeatures,
                                          lexicalBlocks: lexicalBlocks)
            let phraseCount = signalOpenerHits + signalCTAHits + signalCommercialHits
                + modelEvidenceLineCount(lineIndices: lineIndices,
                                         modelProbabilities: model,
                                         policy: policy)
            let prior = positionPrior(
                start: candidate.start,
                episodeDuration: episodeDuration,
                policy: policy)
            let modelLogOdds = meanModelLogOdds(lineIndices: lineIndices,
                                                lineFeatures: lineFeatures)
            let lineScore = lineSignals.isEmpty
                ? modelLogOdds + prior.logOdds
                : lineSignals.reduce(0) { $0 + $1.totalLogOdds } /
                    Double(lineSignals.count)
            let metadataContribution = metadataLogOdds(
                lineFeatures: lineSignals,
                openerHits: openerHits,
                ctaHits: ctaHits,
                commercialHits: commercialHits,
                policy: policy)
            var score = lineScore + metadataContribution
            // Counterfactual framing is allowed to sit immediately before an
            // opener. Include that one global context row for rule evaluation
            // only; interval attribution, scoring, confidence, and trace
            // evidence remain strictly limited to positive-overlap rows.
            let candidateRuleLines = lineIndices.map { transcript[$0] }
            let candidateRules = AdRules.evaluate(
                candidateRuleLines, policy: policy, showTitle: showTitle)
            let contextualCounterfactual: Bool
            if let firstLine = lineIndices.first, firstLine > transcript.startIndex {
                contextualCounterfactual = policy.rules.counterfactualVeto &&
                    AdRules.counterfactualVeto(
                        [transcript[firstLine - 1]] + candidateRuleLines,
                        markers: policy.rules.counterfactualMarkers,
                        ifWereWindowCharacters: policy.rules.counterfactualWindowCharacters)
            } else {
                contextualCounterfactual = candidateRules.counterfactualVeto
            }
            // Only the counterfactual rule is specified to inspect the row
            // before a candidate. Keep interrogative, self-promotion, and
            // entity confirmation scoped to the candidate itself.
            let rules = AdRuleEvaluation(
                counterfactualVeto: contextualCounterfactual,
                interrogativeVeto: candidateRules.interrogativeVeto,
                selfPromoDemote: candidateRules.selfPromoDemote,
                entityRepetitionConfirm: candidateRules.entityRepetitionConfirm)
            var reasons = [String]()

            // Rules are evaluated after scoring but before emission. A
            // counterfactual/interrogative opener is not considered an
            // opener for the lexical survival guarantee.
            if rules.counterfactualVeto {
                reasons.append("rule:counterfactualVeto")
            }
            if rules.interrogativeVeto {
                reasons.append("rule:interrogativeVeto")
            }
            if rules.selfPromoDemote {
                score -= policy.rules.selfPromoLogOdds
                reasons.append("rule:selfPromoDemote")
            }
            if rules.entityRepetitionConfirm {
                score += policy.rules.entityRepetitionLogOdds
                reasons.append("rule:entityRepetitionConfirm")
            }

            let hasIndependentOpener = openerHits > 0 &&
                !rules.counterfactualVeto && !rules.interrogativeVeto
            let lexicalOpenerSurvival = includesLexical && hasIndependentOpener
            var rejectionReason: AdRejectionReason?

            if !includesLexical && !modelIsCalibrated {
                rejectionReason = .uncalibratedModelShadow
            } else if !includesLexical && !shouldEmitModelOnly {
                rejectionReason = .modelOnlyDisabled
            } else if policy.passthrough {
                // Everything the detector and the model found is tagged. The
                // two checks above are kept deliberately: they are the release
                // contract and a user setting, not engine filtering.
                rejectionReason = nil
                reasons.append("policy:passthrough")
            } else if rules.counterfactualVeto {
                rejectionReason = .counterfactualVeto
            } else if rules.interrogativeVeto {
                rejectionReason = .interrogativeVeto
            } else if !validInterval(start: candidate.start, end: candidate.end) ||
                        candidate.end - candidate.start < policy.absoluteMinBlockSeconds {
                // This is the non-negotiable safety floor. It applies even
                // to a lexical opener and replaces the old edge waiver.
                rejectionReason = .absoluteDuration
            } else if lineSignals.count == 1 &&
                        !passesSingleLineSanity(
                            duration: candidate.end - candidate.start,
                            openerHits: openerHits,
                            ctaHits: ctaHits,
                            policy: policy) {
                rejectionReason = .singleLine
            } else if !includesLexical && score < policy.acceptLogOdds {
                rejectionReason = .score
            }

            if let rejectionReason {
                if collectTrace {
                    rejected.append(AdEngineRejection(
                        start: candidate.start,
                        end: candidate.end,
                        reason: rejectionReason))
                }
                reasons.append(rejectionReason.rawValue)
            } else {
                if includesLexical {
                    reasons.append(lexicalOpenerSurvival
                        ? "lexical:opener-survival" : "lexical:union-survival")
                }
                let evidence = makeEvidence(
                    phrases: phrases,
                    prior: prior,
                    lineSignals: lineSignals,
                    modelLogOdds: modelLogOdds,
                    score: score,
                    reasons: reasons,
                    decoder: policy.decode.mode,
                    duration: candidate.end - candidate.start,
                    policy: policy)
                let probability = meanModelProbability(
                    lineIndices: lineIndices, modelProbabilities: model)
                let confidence = confidencePercent(probability: probability)
                let range = lineIndices.first.flatMap { first in
                    lineIndices.last.map { first...$0 }
                }
                blocks.append(AdEngineResult.Block(
                    start: candidate.start,
                    end: candidate.end,
                    confidence: confidence,
                    source: source,
                    evidence: evidence,
                    score: score,
                    lineRange: range))
            }

            if collectTrace {
                traces.append(AdEngineResult.Trace(
                    start: candidate.start,
                    end: candidate.end,
                    source: source,
                    includesLexical: includesLexical,
                    score: score,
                    modelLogOdds: modelLogOdds,
                    priorLogOdds: prior.logOdds,
                    phraseCount: phraseCount,
                    lineEvidence: lineSignals.map(\.publicValue),
                    accepted: rejectionReason == nil,
                    reasons: deduplicated(reasons)))
            }
        }

        return AdEngineResult(blocks: blocks, rejected: rejected, trace: traces)
    }

#if DEBUG
    /// Trace-collecting entry point for logic tests and benchmark diagnostics.
    public static func audit(
        transcript: [TranscriptSegment],
        episodeDuration: Double,
        lexical: [AdDetector.Block],
        modelProbabilities: [Double]?,
        policy: AdEnginePolicy,
        modelIsCalibrated: Bool = true,
        emitModelOnly: Bool? = nil,
        showTitle: String? = nil,
        signals: [AdDetector.Signal]? = nil
    ) -> AdEngineResult {
        detect(
            transcript: transcript,
            episodeDuration: episodeDuration,
            lexical: lexical,
            modelProbabilities: modelProbabilities,
            policy: policy,
            modelIsCalibrated: modelIsCalibrated,
            emitModelOnly: emitModelOnly,
            showTitle: showTitle,
            signals: signals,
            collectTrace: true)
    }
#endif
}

// MARK: - Private value types and feature extraction

private extension AdEngine {
    struct PositionPrior {
        let name: String
        let logOdds: Double
    }

    struct LineFeature {
        let lineIndex: Int
        let start: Double
        let end: Double
        let signal: AdDetector.Signal
        let modelProbability: Double?
        let modelLogOdds: Double
        let position: PositionPrior
        let secondsSinceLastOpener: Double?
        let persistentEntityCount: Int
        let secondsToNearestCTA: Double?
        let ctaProximityLogOdds: Double
        let totalLogOdds: Double

        var openerHits: Int { signal.openers.count }
        var ctaHits: Int { signal.ctas.count + signal.actionCtas.count }
        var commercialHits: Int { signal.commercial.count }

        var publicValue: AdEngineResult.LineEvidence {
            AdEngineResult.LineEvidence(
                lineIndex: lineIndex,
                start: start,
                end: end,
                modelProbability: modelProbability,
                modelLogOdds: modelLogOdds,
                openerHits: openerHits,
                ctaHits: ctaHits,
                commercialHits: commercialHits,
                position: position.name,
                positionLogOdds: position.logOdds,
                secondsSinceLastOpener: secondsSinceLastOpener,
                persistentEntityCount: persistentEntityCount,
                secondsToNearestCTA: secondsToNearestCTA,
                ctaProximityLogOdds: ctaProximityLogOdds,
                totalLogOdds: totalLogOdds)
        }
    }

    static func buildLineFeatures(
        transcript: [TranscriptSegment],
        modelProbabilities: [Double]?,
        episodeDuration: Double,
        policy: AdEnginePolicy,
        signals suppliedSignals: [AdDetector.Signal]? = nil
    ) -> [LineFeature] {
        let model = modelProbabilities ?? []
        let signals: [AdDetector.Signal]
        if let suppliedSignals, suppliedSignals.count == transcript.count {
            signals = suppliedSignals.map(\.withoutFollowingText)
        } else {
            signals = transcript.map { AdDetector.evidence($0.text) }
        }
        var lastOpenerEnd: Double?
        var lastEntities = [String: Double]()
        let stopwords = Set(policy.brandStopwords)

        var ctaIndices = [Int]()
        for index in transcript.indices where
            !signals[index].ctas.isEmpty || !signals[index].actionCtas.isEmpty {
            ctaIndices.append(index)
        }

        return transcript.indices.map { index in
            let line = transcript[index]
            let signal = signals[index]
            let p: Double? = index < model.count && validProbability(model[index])
                ? min(max(model[index], 0), 1)
                : nil
            let modelLO = p.map(logOdds) ?? 0
            let prior = positionPrior(start: line.start,
                                      episodeDuration: episodeDuration,
                                      policy: policy)
            let sinceOpener: Double?
            if signal.opener {
                sinceOpener = 0
            } else if let lastOpenerEnd, line.start.isFinite {
                sinceOpener = max(0, line.start - lastOpenerEnd)
            } else {
                sinceOpener = nil
            }
            if signal.opener {
                lastOpenerEnd = finiteTime(line.end, fallback: line.start)
            }

            let entities = Set(AdRules.brandTokens(
                line.text,
                stopwords: stopwords,
                minimumTokenLength: policy.rules.entityMinimumTokenLength))
            var persistentEntities = 0
            for entity in entities {
                if let previous = lastEntities[entity], line.start.isFinite,
                   line.start - previous <= policy.longRange.entityWindowSeconds,
                   line.start >= previous {
                    persistentEntities += 1
                }
            }
            let entityTime = finiteTime(line.end, fallback: line.start)
            for entity in entities { lastEntities[entity] = entityTime }

            let nearestCTA = nearestCTADistance(
                lineIndex: index, transcript: transcript, ctaIndices: ctaIndices)
            let ctaLO = nearestCTA.map {
                exp(-$0 / policy.longRange.ctaDistanceDecaySeconds) *
                    policy.longRange.ctaProximityLogOdds
            } ?? 0
            let openerLO = sinceOpener.map {
                exp(-$0 / policy.longRange.openerDecaySeconds) *
                    policy.longRange.openerRecencyLogOdds
            } ?? 0
            let entityLO = Double(min(
                persistentEntities, policy.longRange.maxEntityPersistenceHits)) *
                policy.longRange.entityPersistenceLogOdds
            let lexicalLO = policy.evidence.openerLogOdds *
                Double(min(signal.openers.count, 1)) +
                policy.evidence.ctaLogOdds * Double(min(signal.ctas.count, 3)) +
                policy.evidence.commercialLogOdds * Double(min(signal.commercial.count, 3))
            let total = modelLO + lexicalLO + prior.logOdds + openerLO + entityLO + ctaLO
            return LineFeature(
                lineIndex: index,
                start: line.start,
                end: line.end,
                signal: signal,
                modelProbability: p,
                modelLogOdds: modelLO,
                position: prior,
                secondsSinceLastOpener: sinceOpener,
                persistentEntityCount: persistentEntities,
                secondsToNearestCTA: nearestCTA,
                ctaProximityLogOdds: ctaLO,
                totalLogOdds: total)
        }
    }

    /// Pass-through model decoding: a line is an ad line when its calibrated
    /// probability reaches `decode.enterThreshold`, and contiguous ad lines
    /// form one interval. No hysteresis, no line-gap merging, no duration
    /// floor — those all drop coverage, which is exactly what pass-through
    /// exists to avoid. Overlapping results are still unioned with the
    /// lexical intervals so a region is tagged once rather than twice.
    static func thresholdedModelIntervals(
        transcript: [TranscriptSegment],
        modelProbabilities: [Double],
        policy: AdEnginePolicy
    ) -> [AdFusion.Interval] {
        let count = min(transcript.count, modelProbabilities.count)
        guard count > 0 else { return [] }
        let threshold = policy.decode.enterThreshold

        var intervals = [AdFusion.Interval]()
        var index = 0
        while index < count {
            guard validProbability(modelProbabilities[index]),
                  modelProbabilities[index] >= threshold else {
                index += 1
                continue
            }
            let start = index
            var end = index
            index += 1
            while index < count,
                  validProbability(modelProbabilities[index]),
                  modelProbabilities[index] >= threshold {
                end = index
                index += 1
            }
            if validInterval(start: transcript[start].start, end: transcript[end].end) {
                intervals.append(AdFusion.Interval(start: transcript[start].start,
                                                   end: transcript[end].end))
            }
        }
        return intervals
    }

    static func decodeModelIntervals(
        transcript: [TranscriptSegment],
        modelProbabilities: [Double],
        lineFeatures: [LineFeature],
        policy: AdEnginePolicy
    ) -> [AdFusion.Interval] {
        guard modelProbabilities.contains(where: validProbability) else { return [] }
        let count = min(transcript.count, modelProbabilities.count)
        guard count > 0 else { return [] }

        if policy.decode.mode == .semiCRF {
            return semiMarkovADIntervals(
                transcript: transcript,
                lineFeatures: lineFeatures,
                lineCount: count,
                policy: policy)
        }

        var runs = [(start: Int, end: Int)]()
        var index = 0
        while index < count {
            guard validProbability(modelProbabilities[index]),
                  modelProbabilities[index] >= policy.decode.enterThreshold else {
                index += 1
                continue
            }
            let start = index
            var end = index
            index += 1
            while index < count,
                  validProbability(modelProbabilities[index]),
                  modelProbabilities[index] >= policy.decode.stayThreshold {
                end = index
                index += 1
            }
            runs.append((start, end))
        }

        guard !runs.isEmpty else { return [] }
        var merged = [runs[0]]
        for run in runs.dropFirst() {
            guard let previous = merged.last else { continue }
            if run.start - previous.end - 1 <= policy.decode.mergeGapLines {
                merged[merged.count - 1] = (previous.start, max(previous.end, run.end))
            } else {
                merged.append(run)
            }
        }
        return merged.compactMap { run in
            guard validInterval(start: transcript[run.start].start,
                                end: transcript[run.end].end) else { return nil }
            return AdFusion.Interval(start: transcript[run.start].start,
                                     end: transcript[run.end].end)
        }
    }

    /// Semi-Markov decoder over AD/CONTENT states. Emissions are the
    /// per-line calibrated log-odds plus lexical and long-range features;
    /// AD segments additionally receive the policy's histogram duration mass.
    /// The dynamic program is O(N * L), where L is the policy cap.
    static func semiMarkovADIntervals(
        transcript: [TranscriptSegment],
        lineFeatures: [LineFeature],
        lineCount: Int? = nil,
        policy: AdEnginePolicy
    ) -> [AdFusion.Interval] {
        let count = min(transcript.count, lineFeatures.count, lineCount ?? Int.max)
        guard count > 0 else { return [] }

        let maxLength = min(count, max(1, policy.decode.maxSegmentLines))
        let negativeInfinity = -Double.greatestFiniteMagnitude
        // State 0 = CONTENT, state 1 = an AD segment shorter than the cap,
        // state 2 = an AD segment exactly at the cap, and state 3 = an AD
        // continuation. The continuation state is deliberately separate:
        // adjacent state segments must not re-award duration mass, while a
        // read longer than the O(N * L) cap still needs one contiguous path.
        let contentState = 0
        let adState = 1
        let fullAdState = 2
        let continuationState = 3
        let stateCount = 4
        let columnCount = count + 1
        func slot(_ state: Int, _ end: Int) -> Int {
            state * columnCount + end
        }
        // These are hot, fixed-shape matrices. Flat storage avoids four heap
        // allocations and repeated bounds/indirection work inside O(N * L).
        var dp = [Double](
            repeating: negativeInfinity, count: stateCount * columnCount)
        struct BackPointer {
            let start: Int
            let previousState: Int
        }
        var back = [BackPointer?](
            repeating: nil, count: stateCount * columnCount)
        dp[slot(contentState, 0)] = 0

        var prefixEmission = [Double](repeating: 0, count: count + 1)
        for index in 0..<count {
            prefixEmission[index + 1] = prefixEmission[index] +
                finiteScore(lineFeatures[index].totalLogOdds)
        }

        for end in 1...count {
            guard !Task.isCancelled else { return [] }
            let firstStart = max(0, end - maxLength)
            for state in 0..<stateCount {
                for start in stride(from: end - 1, through: firstStart, by: -1) {
                    let segmentLength = end - start
                    if state == adState && segmentLength == maxLength {
                        // A segment at the cap is marked `fullAdState` so a
                        // following continuation can be distinguished from a
                        // fresh duration-modelled segment.
                        continue
                    }
                    if state == fullAdState && segmentLength != maxLength {
                        continue
                    }
                    if state == continuationState && start == 0 {
                        continue
                    }

                    let emission: Double
                    let durationScore: Double
                    if state == adState || state == fullAdState {
                        emission = prefixEmission[end] - prefixEmission[start]
                        let duration = transcript[end - 1].end - transcript[start].start
                        durationScore = durationLogMass(
                            seconds: duration, policy: policy)
                    } else if state == continuationState {
                        // The first AD segment already paid the histogram
                        // mass. Continuations hold the state across a long
                        // host-read without multiplying that mass.
                        emission = prefixEmission[end] - prefixEmission[start]
                        durationScore = 0
                    } else {
                        // CONTENT is the reference state; its duration mass is
                        // deliberately zero so an AD segment must earn its
                        // duration and transition costs from evidence.
                        emission = 0
                        durationScore = 0
                    }
                    let segmentScore = finiteScore(emission + durationScore)
                    if start == 0 {
                        guard state != continuationState else { continue }
                        let transition = state == contentState
                            ? 0 : -policy.decode.enterAdCost
                        let candidate = segmentScore + transition
                        if candidate > dp[slot(state, end)] {
                            dp[slot(state, end)] = candidate
                            back[slot(state, end)] = BackPointer(
                                start: start, previousState: -1)
                        }
                        continue
                    }
                    for previousState in 0..<stateCount
                    where dp[slot(previousState, start)] > negativeInfinity {
                        let transition: Double?
                        switch state {
                        case contentState:
                            transition = previousState == contentState
                                ? 0 : (previousState == adState ||
                                        previousState == fullAdState ||
                                        previousState == continuationState
                                    ? -policy.decode.leaveAdCost : nil)
                        case adState, fullAdState:
                            // New duration-modelled AD segments may only begin
                            // after CONTENT. This prevents a single AD run from
                            // accumulating multiple histogram masses.
                            transition = previousState == contentState
                                ? -policy.decode.enterAdCost : nil
                        case continuationState:
                            transition = previousState == fullAdState ||
                                previousState == continuationState ? 0 : nil
                        default:
                            transition = nil
                        }
                        guard let transition else { continue }
                        let candidate = dp[slot(previousState, start)] + segmentScore + transition
                        if candidate > dp[slot(state, end)] {
                            dp[slot(state, end)] = candidate
                            back[slot(state, end)] = BackPointer(
                                start: start, previousState: previousState)
                        }
                    }
                }
            }
        }

        // Prefer CONTENT on an exact tie. It is the conservative reference
        // state and keeps a zero-evidence transcript from becoming an ad.
        var state = contentState
        for candidateState in 1..<stateCount
        where dp[slot(candidateState, count)] > dp[slot(state, count)] {
            state = candidateState
        }
        var end = count
        var segments = [(state: Int, start: Int, end: Int)]()
        while end > 0, let pointer = back[slot(state, end)] {
            segments.append((state: state, start: pointer.start, end: end))
            end = pointer.start
            if pointer.previousState < 0 { break }
            state = pointer.previousState
        }
        guard end == 0 else { return [] }
        segments.reverse()

        // Adjacent segments in one state can arise from the line cap. Merge
        // them before exposing intervals so the cap never fragments a long ad.
        var adRuns = [(start: Int, end: Int)]()
        for segment in segments where segment.state != contentState {
            if var previous = adRuns.last, previous.end == segment.start {
                previous.end = segment.end
                adRuns[adRuns.count - 1] = previous
            } else {
                adRuns.append((segment.start, segment.end))
            }
        }
        return adRuns.compactMap { run in
            guard run.start < run.end,
                  validInterval(start: transcript[run.start].start,
                                end: transcript[run.end - 1].end) else { return nil }
            return AdFusion.Interval(start: transcript[run.start].start,
                                     end: transcript[run.end - 1].end)
        }
    }

    static func durationLogMass(seconds: Double, policy: AdEnginePolicy) -> Double {
        guard seconds.isFinite, seconds >= 0,
              !policy.decode.durationLogMass.isEmpty else { return 0 }
        let bins = policy.decode.durationBinsSeconds
        let index = bins.firstIndex { seconds <= $0 } ?? (bins.count - 1)
        guard index < policy.decode.durationLogMass.count else { return 0 }
        return finiteScore(policy.decode.durationLogMass[index])
    }

    static func finiteScore(_ value: Double) -> Double {
        guard value.isFinite else {
            return value.sign == .minus ? -Double.greatestFiniteMagnitude : Double.greatestFiniteMagnitude
        }
        return value
    }

    static func positionPrior(
        start: Double,
        episodeDuration: Double,
        policy: AdEnginePolicy
    ) -> PositionPrior {
        let measuredDuration = episodeDuration.isFinite ? max(episodeDuration, 1) : 1
        let normalizedPosition = start / measuredDuration
        if start <= policy.prior.preRollSeconds {
            return PositionPrior(name: "pre-roll", logOdds: policy.prior.preRollLogOdds)
        }
        if normalizedPosition >= policy.prior.postRollFraction {
            return PositionPrior(name: "post-roll", logOdds: policy.prior.postRollLogOdds)
        }
        return PositionPrior(name: "mid-roll", logOdds: policy.prior.midRollLogOdds)
    }

    static func meanModelLogOdds(lineIndices: [Int],
                                lineFeatures: [LineFeature]) -> Double {
        let values = lineIndices.compactMap { index -> Double? in
            guard index < lineFeatures.count,
                  lineFeatures[index].modelProbability != nil else { return nil }
            return lineFeatures[index].modelLogOdds
        }
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    static func meanModelProbability(lineIndices: [Int],
                                     modelProbabilities: [Double]) -> Double? {
        let values = lineIndices.compactMap { index -> Double? in
            guard index < modelProbabilities.count,
                  validProbability(modelProbabilities[index]) else { return nil }
            return min(max(modelProbabilities[index], 0), 1)
        }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    static func metadataLogOdds(lineFeatures: [LineFeature], openerHits: Int,
                                ctaHits: Int, commercialHits: Int,
                                policy: AdEnginePolicy) -> Double {
        let lineOpeners = lineFeatures.reduce(0) { $0 + $1.openerHits }
        let lineCTAs = lineFeatures.reduce(0) { $0 + $1.ctaHits }
        let lineCommercial = lineFeatures.reduce(0) { $0 + $1.commercialHits }
        return policy.evidence.openerLogOdds *
            Double(max(0, min(openerHits, 1) - min(lineOpeners, 1))) +
            policy.evidence.ctaLogOdds *
            Double(max(0, min(ctaHits, 3) - min(lineCTAs, 3))) +
            policy.evidence.commercialLogOdds *
            Double(max(0, min(commercialHits, 3) - min(lineCommercial, 3)))
    }

    static func modelEvidenceLineCount(lineIndices: [Int],
                                       modelProbabilities: [Double],
                                       policy: AdEnginePolicy) -> Int {
        lineIndices.reduce(0) { total, index in
            guard index < modelProbabilities.count,
                  validProbability(modelProbabilities[index]),
                  modelProbabilities[index] >= policy.modelCandidateProbabilityFloor else {
                return total
            }
            return total + 1
        }
    }

    static func evidencePhrases(lineIndices: [Int], lineFeatures: [LineFeature],
                                lexicalBlocks: [AdDetector.Block]) -> [String] {
        var values = [String]()
        for index in lineIndices where index < lineFeatures.count {
            let signal = lineFeatures[index].signal
            values.append(contentsOf: signal.openers)
            values.append(contentsOf: signal.ctas)
            values.append(contentsOf: signal.actionCtas)
            values.append(contentsOf: signal.commercial)
        }
        for block in lexicalBlocks { values.append(contentsOf: block.evidence) }
        var unique = [String]()
        var seen = Set<String>()
        for value in values where !value.isEmpty && seen.insert(value).inserted {
            unique.append(value)
        }
        return unique
    }

    static func makeEvidence(
        phrases: [String],
        prior: PositionPrior,
        lineSignals: [LineFeature],
        modelLogOdds: Double,
        score: Double,
        reasons: [String],
        decoder: AdEnginePolicy.Decode.Mode,
        duration: Double,
        policy: AdEnginePolicy
    ) -> [String] {
        var values = phrases
        values.append("prior:\(prior.name)")
        // In pass-through neither decoder ran, so naming one — or attributing
        // a semi-Markov duration bin — would put a claim in the audit trail
        // that nothing produced.
        values.append("decode:\(policy.passthrough ? "passthrough" : decoder.rawValue)")
        if !policy.passthrough, decoder == .semiCRF,
           let index = durationBinIndex(seconds: duration, policy: policy) {
            values.append("duration-bin:\(index)")
        }
        if !lineSignals.isEmpty {
            let recent = lineSignals.filter { $0.secondsSinceLastOpener != nil }.count
            let entities = lineSignals.reduce(0) { $0 + $1.persistentEntityCount }
            let ctaDistances = lineSignals.compactMap(\.secondsToNearestCTA)
            if recent > 0 { values.append("feature:opener-recency") }
            if entities > 0 { values.append("feature:entity-persistence") }
            if !ctaDistances.isEmpty { values.append("feature:cta-proximity") }
        }
        if modelLogOdds != 0 {
            values.append("model:logOdds=\(formatted(modelLogOdds))")
        }
        values.append("score:\(formatted(score))")
        values.append(contentsOf: reasons)
        return deduplicated(values)
    }

    static func durationBinIndex(seconds: Double, policy: AdEnginePolicy) -> Int? {
        guard seconds.isFinite, !policy.decode.durationBinsSeconds.isEmpty else { return nil }
        return policy.decode.durationBinsSeconds.firstIndex { seconds <= $0 }
            ?? policy.decode.durationBinsSeconds.count - 1
    }

    static func passesSingleLineSanity(duration: Double, openerHits: Int,
                                       ctaHits: Int, policy: AdEnginePolicy) -> Bool {
        guard duration >= policy.singleLine.minSeconds else { return false }
        if policy.singleLine.requireOpenerAndCTA {
            return openerHits > 0 && ctaHits > 0
        }
        return true
    }

    static func nearestCTADistance(lineIndex: Int, transcript: [TranscriptSegment],
                                   ctaIndices: [Int]) -> Double? {
        guard !ctaIndices.isEmpty else { return nil }
        let line = transcript[lineIndex]
        let lineStart = finiteTime(line.start, fallback: 0)
        let lineEnd = finiteTime(line.end, fallback: lineStart)

        // CTA indices and transcript rows are time ordered. Only the first CTA
        // at/after this line and its predecessor can be nearest, so locate the
        // insertion point instead of rescanning every CTA for every row.
        var lower = 0
        var upper = ctaIndices.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if finiteTime(transcript[ctaIndices[middle]].start, fallback: 0) < lineStart {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        var candidates = [Int]()
        if lower < ctaIndices.count { candidates.append(ctaIndices[lower]) }
        if lower > 0 { candidates.append(ctaIndices[lower - 1]) }

        var nearest: Double?
        for ctaIndex in candidates {
            let cta = transcript[ctaIndex]
            let ctaStart = finiteTime(cta.start, fallback: lineStart)
            let ctaEnd = finiteTime(cta.end, fallback: ctaStart)
            let distance: Double
            if ctaIndex == lineIndex || (ctaStart <= lineEnd && ctaEnd >= lineStart) {
                distance = 0
            } else if ctaStart > lineEnd {
                distance = ctaStart - lineEnd
            } else {
                distance = lineStart - ctaEnd
            }
            nearest = min(nearest ?? distance, max(0, distance))
        }
        return nearest
    }

    static func nearestLineIndices(transcript: [TranscriptSegment], start: Double,
                                   end: Double) -> [Int] {
        guard let nearest = transcript.indices.min(by: {
            abs(transcript[$0].start - start) < abs(transcript[$1].start - start)
        }) else { return [] }
        return [nearest]
    }

    static func validInterval(start: Double, end: Double) -> Bool {
        start.isFinite && end.isFinite && end >= start
    }

    static func validProbability(_ value: Double) -> Bool {
        value.isFinite && value >= 0 && value <= 1
    }

    static func overlaps(start: Double, end: Double,
                         lineStart: Double, lineEnd: Double) -> Bool {
        guard validInterval(start: start, end: end),
              validInterval(start: lineStart, end: lineEnd) else { return false }
        // Transcript rows meeting at a timestamp are adjacent, not
        // overlapping. A strict intersection keeps a candidate ending at 10s
        // from borrowing the row that begins at 10s (or vice versa); callers
        // use nearest-line fallback when an interval has no positive overlap.
        return max(start, lineStart) < min(end, lineEnd)
    }

    static func finiteTime(_ value: Double, fallback: Double) -> Double {
        value.isFinite ? value : (fallback.isFinite ? fallback : 0)
    }

    static func logOdds(_ probability: Double) -> Double {
        guard probability.isFinite else { return 0 }
        // `ulpOfOne` keeps exact 0/1 predictions finite without introducing
        // a policy threshold. The probability itself remains unchanged in
        // confidence/trace output.
        let epsilon = Double.ulpOfOne
        let p = min(max(probability, epsilon), 1 - epsilon)
        return log(p / (1 - p))
    }

    static func confidencePercent(probability: Double?) -> Int {
        guard let probability, probability.isFinite else { return 100 }
        return min(100, max(0, Int((probability * 100).rounded())))
    }

    static func formatted(_ value: Double) -> String {
        String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), value)
    }

    static func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
