import AdDetectionCore
import Foundation

struct AdNextGenPipelinePass: Codable, Sendable {
    let iteration: Int
    let decoded: NextGenDetectionResult
    let refined: NextGenDetectionResult
    let elapsedSeconds: Double?
}

/// App-side orchestration selected by AdModelStore for qualified artifacts.
enum AdNextGenPipeline {
    static func detect(
        transcript: [TranscriptSegment],
        episodeDuration: Double,
        audioURL: URL,
        adapter: any AdNextGenModelAdapter,
        memoryContext: AdNextGenRuntimeMemory.Context? = nil,
        allowExperimental: Bool = false,
        progress: (@Sendable (Double) -> Void)? = nil,
        trace: (@Sendable (AdNextGenPipelinePass) -> Void)? = nil
    ) async throws -> NextGenDetectionResult {
        try Task.checkCancellation()
        let passStarted = ProcessInfo.processInfo.systemUptime
        try adapter.config.validate()
        guard allowExperimental || adapter.config.isReleaseEligible else {
            throw AdNextGenModelAdapterError.releaseGateFailed(adapter.config.labelBasis)
        }
        guard episodeDuration.isFinite, episodeDuration > 0 else {
            throw AdNextGenModelAdapterError.invalidConfiguration
        }
        let coreTranscript = transcript.map {
            AdDetectionCore.TranscriptSegment(
                start: $0.start,
                end: $0.end,
                text: $0.text,
                words: $0.words?.map {
                    AdDetectionCore.TranscriptWordTiming(
                        start: $0.start,
                        end: $0.end,
                        text: $0.text,
                        confidence: $0.confidence ?? 0)
                })
        }
        let transcriptUnits = NextGenEvidenceBuilder.build(coreTranscript, duration: episodeDuration)
        let units = try NextGenAudioFeatureExtractor.attach(to: transcriptUnits, from: audioURL)
        let rawPrediction = try await adapter.prediction(
            for: units, episodeDuration: episodeDuration, progress: { value in
                progress?(0.75 * value)
            })
        try Task.checkCancellation()
        try validate(prediction: rawPrediction, units: units, adapter: adapter)
        let prediction = NextGenOutputContract.apply(rawPrediction, config: adapter.config)
        let memoryPrediction = adapter.runtimeMemory?.applyingSoftRepeatEvidence(
            to: prediction, context: memoryContext) ?? prediction
        let initial = decode(memoryPrediction, config: adapter.config, iteration: 0, started: passStarted,
                            memory: adapter.runtimeMemory, memoryContext: memoryContext,
                            episodeDuration: episodeDuration, trace: trace)
        try Task.checkCancellation()
        guard !initial.skipSpans.isEmpty, adapter.config.postCutEnabled else {
            progress?(1)
            return initial
        }

        var spans = initial.skipSpans
        var blocks = initial.blocks
        var residual = [NextGenBlock]()
        var repaired = [AdInterval]()
        var unresolved = [String]()
        var iterations = 0
        for iteration in 0...adapter.config.postCutIterations {
            try Task.checkCancellation()
            let passStarted = ProcessInfo.processInfo.systemUptime
            iterations = iteration + 1
            var masked = NextGenPostCutVerifier.mask(units: units, spans: spans)
            if masked.isEmpty { residual = []; break }
            if masked.contains(where: { $0.quality["partial_audio_features"] == 1 }) {
                masked = try NextGenAudioFeatureExtractor.attach(to: masked, from: audioURL)
            }
            let rawRescored = try await adapter.prediction(
                for: masked, episodeDuration: episodeDuration, progress: nil)
            try Task.checkCancellation()
            try validate(prediction: rawRescored, units: masked, adapter: adapter)
            let rescored = NextGenOutputContract.apply(rawRescored, config: adapter.config)
            let memoryRescored = adapter.runtimeMemory?.applyingSoftRepeatEvidence(
                to: rescored, context: memoryContext) ?? rescored
            let candidate = decode(memoryRescored, config: adapter.config, iteration: iteration + 1,
                started: passStarted, memory: adapter.runtimeMemory, memoryContext: memoryContext,
                episodeDuration: episodeDuration, trace: trace)
            try Task.checkCancellation()
            residual = NextGenPostCutVerifier.residualCandidates(candidate.blocks,
                removing: spans, threshold: adapter.config.residualThreshold)
            if residual.isEmpty || iteration == adapter.config.postCutIterations { break }
            var changed = false
            for block in residual {
                let span = AdInterval(start: block.start, end: block.end)
                guard supports(span, units: masked), block.skipConfidence >= adapter.config.residualThreshold else {
                    unresolved.append("invalid_refinement:\(block.id)")
                    continue
                }
                if !spans.contains(where: { overlaps(span, $0) }) {
                    spans.append(span)
                    blocks.append(NextGenBlock(id: "repair-\(repaired.count)-\(Int(span.start * 1000))",
                        start: span.start, end: span.end, confidence: block.confidence,
                        skipConfidence: block.skipConfidence, abstained: block.abstained))
                    repaired.append(span)
                    changed = true
                }
            }
            spans = union(spans)
            if !changed {
                unresolved.append(contentsOf: residual.map { "residual_not_repairable:\($0.id)" })
                break
            }
        }
        progress?(1)
        return NextGenDetectionResult(
            units: initial.units,
            local: initial.local,
            temporal: initial.temporal,
            creatives: initial.creatives,
            blocks: blocks,
            skipSpans: union(spans),
            rejected: initial.rejected + unresolved,
            residualBlocks: residual,
            iterations: iterations,
            diagnostics: initial.diagnostics.merging([
                "post_cut": "verified",
                "post_cut_residual_blocks": "\(residual.count)",
                "post_cut_repaired_spans": "\(repaired.count)",
            ]) { _, new in new })
    }

    static func validate(prediction: AdNextGenModelPrediction,
                         units: [NextGenEvidenceUnit], adapter: any AdNextGenModelAdapter) throws {
        guard prediction.units.count == units.count,
              prediction.local.count == units.count,
              prediction.temporal.count == units.count,
              prediction.version == adapter.version, prediction.calibrated, adapter.isCalibrated,
              units.allSatisfy({
                  $0.audio["missing"] == 0 && $0.audio["feature_version"] == 1
              }),
              prediction.units == units,
              prediction.local.allSatisfy({ row in
                  ([row.adness, row.paidness, row.skipability, row.adStart, row.adEnd, row.repeatMatch]
                   + Array(row.typeScores.values) + Array(row.entityScores.values)).allSatisfy(validProbability)
              }),
              prediction.temporal.allSatisfy({ row in
                  ([row.adness, row.paidness, row.adStart, row.adEnd, row.breakMembership, row.bridge]
                   + [row.skipability].compactMap { $0 }
                   + Array(row.typeScores.values) + Array(row.entityScores.values)).allSatisfy(validProbability)
              }) else {
            throw AdNextGenModelAdapterError.invalidEvidenceLengths
        }
    }

    private static func validProbability(_ value: Double) -> Bool {
        value.isFinite && (0...1).contains(value)
    }

    private static func decode(_ prediction: AdNextGenModelPrediction, config: AdNextGenModelConfig,
                               iteration: Int, started: Double,
                               memory: AdNextGenRuntimeMemory?,
                               memoryContext: AdNextGenRuntimeMemory.Context?,
                               episodeDuration: Double,
                               trace: (@Sendable (AdNextGenPipelinePass) -> Void)?) -> NextGenDetectionResult {
        let structuralPrior: ((Double, Double, Int) -> Double)?
        if let memory, let memoryContext {
            structuralPrior = { start, end, ordinal in
                memory.structuralPriorHint(start: start, end: end, ordinal: ordinal,
                    episodeDuration: episodeDuration, context: memoryContext)
            }
        } else {
            structuralPrior = nil
        }
        let decoded = NextGenHSMMDecoder.decode(units: prediction.units, local: prediction.local,
            temporal: prediction.temporal, policy: config.decoderPolicy, structuralPrior: structuralPrior)
        let refined = NextGenBoundaryRefiner.refine(units: prediction.units, local: prediction.local,
            temporal: prediction.temporal, result: decoded, policy: config.boundaryPolicy,
            minimumSkipConfidence: config.decoderPolicy.minimumSkipConfidence)
        trace?(.init(iteration: iteration, decoded: decoded, refined: refined,
                     elapsedSeconds: ProcessInfo.processInfo.systemUptime - started))
        return refined
    }

    /// No repair may bridge a gap in surviving original audio at a virtual join.
    static func supports(_ span: AdInterval, units: [NextGenEvidenceUnit]) -> Bool {
        guard span.start.isFinite, span.end.isFinite, span.end > span.start else { return false }
        var cursor = span.start
        for unit in units where unit.end > cursor && unit.start < span.end {
            guard unit.start <= cursor + 0.000001 else { return false }
            cursor = max(cursor, unit.end)
            if cursor >= span.end - 0.000001 { return true }
        }
        return false
    }

    private static func overlaps(_ left: NextGenBlock, _ right: AdInterval) -> Bool {
        max(left.start, right.start) < min(left.end, right.end)
    }

    private static func overlaps(_ left: AdInterval, _ right: AdInterval) -> Bool {
        max(left.start, right.start) < min(left.end, right.end)
    }

    private static func union(_ spans: [AdInterval]) -> [AdInterval] {
        let sorted = spans.filter { $0.end > $0.start }.sorted { $0.start < $1.start }
        var result = [AdInterval]()
        for span in sorted {
            if let last = result.last, span.start <= last.end {
                result[result.count - 1] = AdInterval(start: last.start, end: max(last.end, span.end))
            } else {
                result.append(span)
            }
        }
        return result
    }
}
