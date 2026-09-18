import AdDetectionCore

/// App-facing result preserves the persisted `SegmentSource` type while all
/// detection decisions remain owned by the shared pure package.
struct AdEngineResult: Sendable {
    typealias LineEvidence = AdDetectionCore.AdEngineResult.LineEvidence

    struct Block: Sendable, Equatable {
        let start: Double
        let end: Double
        let confidence: Int
        let source: SegmentSource
        let evidence: [String]
        let score: Double
        let lineRange: ClosedRange<Int>?

        init(start: Double, end: Double, confidence: Int,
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

    struct Trace: Sendable {
        let start: Double
        let end: Double
        let source: SegmentSource
        let includesLexical: Bool
        let score: Double
        let modelLogOdds: Double
        let priorLogOdds: Double
        let phraseCount: Int
        let lineEvidence: [LineEvidence]
        let accepted: Bool
        let reasons: [String]
    }

    let blocks: [Block]
    let rejected: [(start: Double, end: Double, reason: String)]
    let trace: [Trace]

    init(blocks: [Block], rejected: [(start: Double, end: Double, reason: String)] = [], trace: [Trace] = []) {
        self.blocks = blocks; self.rejected = rejected; self.trace = trace
    }

    func applyingVerification(_ probabilities: [Double], threshold: Double) throws -> AdEngineResult {
        guard probabilities.count == blocks.count, threshold.isFinite, (0...1).contains(threshold),
              probabilities.allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw AdModelAdapterError.invalidVerificationContext
        }
        var accepted = [Block](); var rejected = self.rejected
        for (block, p) in zip(blocks, probabilities) {
            if p >= threshold {
                accepted.append(.init(start: block.start, end: block.end,
                    confidence: min(block.confidence, Int((p * 100).rounded())), source: block.source,
                    evidence: block.evidence + ["verification:contextual"], score: block.score, lineRange: block.lineRange))
            } else { rejected.append((block.start, block.end, "span:contextualVerification")) }
        }
        return .init(blocks: accepted, rejected: rejected, trace: trace)
    }

    init(_ value: AdDetectionCore.AdEngineResult) {
        blocks = value.blocks.map {
            Block(
                start: $0.start,
                end: $0.end,
                confidence: $0.confidence,
                source: SegmentSource(rawValue: $0.source.rawValue) ?? .detector,
                evidence: $0.evidence,
                score: $0.score,
                lineRange: $0.lineRange)
        }
        rejected = value.rejected.map {
            (start: $0.start, end: $0.end, reason: $0.reason.rawValue)
        }
        trace = value.trace.map {
            Trace(
                start: $0.start,
                end: $0.end,
                source: SegmentSource(rawValue: $0.source.rawValue) ?? .detector,
                includesLexical: $0.includesLexical,
                score: $0.score,
                modelLogOdds: $0.modelLogOdds,
                priorLogOdds: $0.priorLogOdds,
                phraseCount: $0.phraseCount,
                lineEvidence: $0.lineEvidence,
                accepted: $0.accepted,
                reasons: $0.reasons)
        }
    }
}

enum AdEngine {
    static func detect(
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
        trainedBoundaries: AdDetectionCore.AdSpanDecoder.Scores = .init()
    ) -> AdEngineResult {
        AdEngineResult(AdDetectionCore.AdEngine.detect(
            transcript: transcript.map(\.detectionCoreValue),
            episodeDuration: episodeDuration,
            lexical: lexical,
            modelProbabilities: modelProbabilities,
            policy: policy,
            modelIsCalibrated: modelIsCalibrated,
            emitModelOnly: emitModelOnly,
            showTitle: showTitle,
            signals: signals,
            collectTrace: collectTrace, trainedBoundaries: trainedBoundaries))
    }

#if DEBUG
    static func audit(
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
