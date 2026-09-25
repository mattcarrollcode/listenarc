import Foundation

/// Shared orchestration for the new runtime.  Learned scoring stays behind
/// the app adapter; this function owns only deterministic decode/refine/verify
/// behavior and is therefore safe to replay on Python-produced evidence.
public enum NextGenDetectionEngine {
    public static func detect(
        units: [NextGenEvidenceUnit],
        local: [NextGenLocalEvidence],
        temporal: [NextGenTemporalEvidence] = [],
        decoderPolicy: NextGenHSMMDecoder.Policy = .init(),
        boundaryPolicy: NextGenBoundaryRefiner.Policy = .init()
    ) -> NextGenDetectionResult {
        let decoded = NextGenHSMMDecoder.decode(
            units: units, local: local, temporal: temporal, policy: decoderPolicy)
        return NextGenBoundaryRefiner.refine(
            units: units, local: local, temporal: temporal, result: decoded,
            policy: boundaryPolicy, minimumSkipConfidence: decoderPolicy.minimumSkipConfidence)
    }

    public static func detectAndVerify(
        units: [NextGenEvidenceUnit],
        local: [NextGenLocalEvidence],
        temporal: [NextGenTemporalEvidence] = [],
        decoderPolicy: NextGenHSMMDecoder.Policy = .init(),
        boundaryPolicy: NextGenBoundaryRefiner.Policy = .init(),
        maxVerificationIterations: Int = 2,
        residualThreshold: Double = 0.78,
        rescore: @Sendable ([NextGenEvidenceUnit]) throws -> NextGenDetectionResult
    ) rethrows -> NextGenDetectionResult {
        let initial = detect(
            units: units, local: local, temporal: temporal,
            decoderPolicy: decoderPolicy, boundaryPolicy: boundaryPolicy)
        guard !initial.skipSpans.isEmpty else { return initial }
        return try NextGenPostCutVerifier.verify(
            initial: initial,
            maxIterations: maxVerificationIterations,
            residualThreshold: residualThreshold,
            rescore: rescore).result
    }
}
