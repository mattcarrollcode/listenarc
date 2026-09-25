import Foundation

/// Experimental complete-span decoder. Opt-in through the versioned engine policy;
/// the bundled V6 release stays unchanged until audio-grounded evaluation passes.
public enum AdSpanDecoder {
    public struct Policy: Codable, Equatable, Sendable {
        public var maxExpansionSeconds: Double = 60
        public var maxGapSeconds: Double = 2
        public var maxBridgeSeconds: Double = 2
        public var contentStopProbability: Double = 0.15
        public var shortSpanSeconds: Double = 12
        public var shortSpanProbability: Double = 0.995
        public var boundaryThreshold: Double = 0.7
        public var verifierThreshold: Double = 0.8
        public init() {}

        public func validate() throws {
            guard [maxExpansionSeconds, maxGapSeconds, maxBridgeSeconds, shortSpanSeconds]
                .allSatisfy({ $0.isFinite && $0 >= 0 }),
                  [contentStopProbability, shortSpanProbability, boundaryThreshold, verifierThreshold]
                .allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid span policy"))
            }
        }
    }

    /// Optional trained outputs. Absence means no trained boundary/verifier claim.
    public struct Scores: Sendable {
        public var starts: [Double]
        public var ends: [Double]
        public var verification: [Double]
        public var deferVerification: Bool
        public init(starts: [Double] = [], ends: [Double] = [], verification: [Double] = [], deferVerification: Bool = false) {
            self.starts = starts; self.ends = ends; self.verification = verification
            self.deferVerification = deferVerification
        }
    }

    public static func detect(
        transcript: [TranscriptSegment], probabilities: [Double],
        lexical: [AdDetector.Block], enter: Double, stay: Double,
        policy: Policy = Policy(), trained: Scores = Scores(),
        emitModelOnly: Bool = true, collectTrace: Bool = false,
        useLexicalHeuristics: Bool = true
    ) -> AdEngineResult {
        let n = transcript.count
        func validScores(_ values: [Double]) -> Bool {
            values.isEmpty || (values.count == n && values.allSatisfy { $0.isFinite && (0...1).contains($0) })
        }
        guard n > 0, (try? policy.validate()) != nil,
              enter.isFinite, stay.isFinite, 0 <= stay, stay <= enter, enter <= 1,
              validScores(probabilities), validScores(trained.starts), validScores(trained.ends),
              validScores(trained.verification),
              transcript.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start }),
              zip(transcript, transcript.dropFirst()).allSatisfy({ $0.start <= $1.start })
        else { return AdEngineResult(blocks: [], rejected: []) }
        let p = probabilities.isEmpty ? [Double](repeating: 0, count: n) : probabilities
        // A ModernBERT-only release must not inherit the legacy keyword/CTA
        // detector as an untracked second model. The default remains true for
        // the existing decoder callers; the new runtime opts out explicitly.
        let signals = useLexicalHeuristics
            ? AdDetector.signals(for: transcript)
            : transcript.map { _ in AdDetector.evidence("") }
        var seeds: [(Int, Int, Bool)] = []
        if emitModelOnly {
            for i in 0..<n where p[i] >= enter { seeds.append((i, i, false)) }
        }
        for candidate in lexical where candidate.startSec.isFinite && candidate.endSec.isFinite {
            let rows = transcript.indices.filter {
                max(transcript[$0].start, candidate.startSec) < min(transcript[$0].end, candidate.endSec)
            }
            if let first = rows.first, let last = rows.last { seeds.append((first, last, true)) }
        }
        // Expansion is symmetric, bounded in seconds, and cannot cross a strong
        // content row, a trained boundary, invalid timing, or an unobserved gap.
        func expand(_ seed: Int, direction: Int) -> Int {
            var current = seed
            var accepted = seed
            var bridge = 0.0
            while (0..<n).contains(current + direction) {
                let next = current + direction
                let left = min(current, next), right = max(current, next)
                let gap = max(0, transcript[right].start - transcript[left].end)
                let distance = direction < 0 ? transcript[seed].start - transcript[next].start
                    : transcript[next].end - transcript[seed].end
                if gap > policy.maxGapSeconds || distance > policy.maxExpansionSeconds { break }
                if direction < 0, !trained.starts.isEmpty, trained.starts[current] >= policy.boundaryThreshold { break }
                if direction > 0, !trained.ends.isEmpty, trained.ends[current] >= policy.boundaryThreshold { break }
                if p[next] < policy.contentStopProbability { break }
                if p[next] >= stay {
                    accepted = next; bridge = 0
                } else {
                    bridge += transcript[next].end - transcript[next].start + gap
                    if bridge > policy.maxBridgeSeconds { break }
                }
                current = next
            }
            return accepted
        }
        var expanded = seeds.map { (expand($0.0, direction: -1), expand($0.1, direction: 1), $0.2) }
        expanded.sort { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
        var spans: [(Int, Int, Bool)] = []
        for item in expanded {
            // Only overlapping/adjacent supported rows are merged; no blanket
            // gap fill that could erase editorial speech between two ads.
            if let last = spans.last, item.0 <= last.1 + 1,
               transcript[item.0].start - transcript[last.1].end <= policy.maxGapSeconds {
                spans[spans.count - 1] = (last.0, max(last.1, item.1), last.2 || item.2)
            } else { spans.append(item) }
        }
        var blocks: [AdEngineResult.Block] = []
        var rejected: [AdEngineRejection] = []
        for (first, last, includesLexical) in spans {
            let indices = first...last
            let start = transcript[first].start, end = transcript[last].end
            let speech = indices.reduce(0.0) { $0 + transcript[$1].end - transcript[$1].start }
            let mean = indices.reduce(0.0) { $0 + p[$1] * (transcript[$1].end - transcript[$1].start) } / speech
            let opener = indices.contains { !signals[$0].openers.isEmpty }
            let cta = indices.contains { !signals[$0].ctas.isEmpty }
            let short = end-start < policy.shortSpanSeconds
            let verification = trained.verification.isEmpty ? nil : indices.reduce(0.0) { $0 + trained.verification[$1] * (transcript[$1].end - transcript[$1].start) } / speech
            var reason: AdRejectionReason?
            if let verification, verification < policy.verifierThreshold { reason = .spanVerification }
            // An explicit sponsorship can be genuinely one sentence. Otherwise
            // require both commercial structure or unusually strong model evidence.
            if short && !trained.deferVerification && verification == nil && !opener && !(cta && mean >= stay)
                && mean < policy.shortSpanProbability { reason = .shortSpan }
            if let reason {
                if collectTrace { rejected.append(.init(start: start, end: end, reason: reason)) }
                continue
            }
            blocks.append(.init(start: start, end: end, confidence: Int((mean * 100).rounded()),
                source: includesLexical ? .detector : .model,
                evidence: ["decode:span", trained.verification.isEmpty ? "verification:heuristic" : "verification:trained"],
                lineRange: indices))
        }
        return AdEngineResult(blocks: blocks, rejected: rejected)
    }
}
