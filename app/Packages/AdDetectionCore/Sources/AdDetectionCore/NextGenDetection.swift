import Foundation

/// Ad-type evidence is intentionally separate from adness.  Product policy can
/// choose which types are automatically skippable without retraining the
/// detector.
public enum NextGenAdType: String, Codable, Sendable, CaseIterable {
    case paidHostRead = "paid_host_read"
    case paidProduced = "paid_produced"
    case dynamicInserted = "dynamic_inserted"
    case sponsorshipAcknowledgment = "sponsorship_acknowledgment"
    case affiliate
    case networkPromo = "network_promo"
    case selfPromo = "self_promo"
    case editorialRecommendation = "editorial_recommendation"
    case quotedAd = "quoted_ad"
    case unknown
}

/// One dense, sentence-like evidence unit.  It is normally 2–5 seconds, while
/// the text model may use a much wider surrounding context to score it.
public struct NextGenWordTiming: Codable, Equatable, Sendable {
    public let text: String
    public let start: Double
    public let end: Double
    public let confidence: Double

    public init(text: String, start: Double, end: Double, confidence: Double = 1.0) {
        self.text = text
        self.start = start
        self.end = end
        self.confidence = confidence
    }
}

public struct NextGenEvidenceUnit: Codable, Equatable, Sendable {
    public let index: Int
    public let start: Double
    public let end: Double
    public let text: String
    public let sourceIndices: [Int]
    public let words: [NextGenWordTiming]
    public let audio: [String: Double]
    public let audioFingerprint: [Double]
    public let quality: [String: Double]

    public init(index: Int, start: Double, end: Double, text: String, sourceIndices: [Int] = [],
                words: [NextGenWordTiming] = [], audio: [String: Double] = [:],
                audioFingerprint: [Double] = [], quality: [String: Double] = [:]) {
        self.index = index
        self.start = start
        self.end = end
        self.text = text
        self.sourceIndices = sourceIndices
        self.words = words
        self.audio = audio
        self.audioFingerprint = audioFingerprint
        self.quality = quality
    }

    private enum CodingKeys: String, CodingKey {
        case index, start, end, text, sourceIndices, words, audio, audioFingerprint, quality
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.index = try container.decode(Int.self, forKey: .index)
        self.start = try container.decode(Double.self, forKey: .start)
        self.end = try container.decode(Double.self, forKey: .end)
        self.text = try container.decode(String.self, forKey: .text)
        self.sourceIndices = try container.decodeIfPresent([Int].self, forKey: .sourceIndices) ?? []
        self.words = try container.decodeIfPresent([NextGenWordTiming].self, forKey: .words) ?? []
        self.audio = try container.decodeIfPresent([String: Double].self, forKey: .audio) ?? [:]
        self.audioFingerprint = try container.decodeIfPresent([Double].self, forKey: .audioFingerprint) ?? []
        self.quality = try container.decodeIfPresent([String: Double].self, forKey: .quality) ?? [:]
    }

    public var duration: Double { end - start }
}

/// Separate per-unit model outputs.  These values are calibrated probabilities
/// at the model boundary; they are not final skip decisions.
public struct NextGenLocalEvidence: Codable, Equatable, Sendable {
    public let adness: Double
    public let paidness: Double
    public let skipability: Double
    public let adStart: Double
    public let adEnd: Double
    public let adType: NextGenAdType
    public let sponsor: String?
    public let repeatMatch: Double
    public let typeScores: [String: Double]
    public let entityScores: [String: Double]

    public init(adness: Double, paidness: Double = 0, skipability: Double = 0,
                adStart: Double = 0, adEnd: Double = 0,
                adType: NextGenAdType = .unknown, sponsor: String? = nil,
                repeatMatch: Double = 0, typeScores: [String: Double] = [:],
                entityScores: [String: Double] = [:]) {
        self.adness = adness
        self.paidness = paidness
        self.skipability = skipability
        self.adStart = adStart
        self.adEnd = adEnd
        self.adType = adType
        self.sponsor = sponsor
        self.repeatMatch = repeatMatch
        self.typeScores = typeScores
        self.entityScores = entityScores
    }
}

/// Episode-context outputs aligned one-for-one with dense evidence units.
public struct NextGenTemporalEvidence: Codable, Equatable, Sendable {
    public let adness: Double
    public let paidness: Double
    public let adStart: Double
    public let adEnd: Double
    public let breakMembership: Double
    public let bridge: Double
    public let typeScores: [String: Double]
    public let entityScores: [String: Double]
    public let skipability: Double?

    public init(adness: Double, paidness: Double = 0, adStart: Double = 0,
                adEnd: Double = 0, breakMembership: Double = 0, bridge: Double = 0,
                skipability: Double? = nil) {
        self.adness = adness
        self.paidness = paidness
        self.adStart = adStart
        self.adEnd = adEnd
        self.breakMembership = breakMembership
        self.bridge = bridge
        self.typeScores = [:]
        self.entityScores = [:]
        self.skipability = skipability
    }

    public init(adness: Double, paidness: Double = 0, adStart: Double = 0,
                adEnd: Double = 0, breakMembership: Double = 0, bridge: Double = 0,
                typeScores: [String: Double], entityScores: [String: Double], skipability: Double? = nil) {
        self.adness = adness
        self.paidness = paidness
        self.adStart = adStart
        self.adEnd = adEnd
        self.breakMembership = breakMembership
        self.bridge = bridge
        self.typeScores = typeScores
        self.entityScores = entityScores
        self.skipability = skipability
    }
}

public struct NextGenCreative: Codable, Equatable, Sendable {
    public let id: String
    public let start: Double
    public let end: Double
    public let type: NextGenAdType
    public let sponsor: String?
    public let confidence: Double
    public let startConfidence: Double
    public let endConfidence: Double
    public let unitIndices: [Int]

    public init(id: String, start: Double, end: Double, type: NextGenAdType,
                sponsor: String? = nil, confidence: Double,
                startConfidence: Double, endConfidence: Double,
                unitIndices: [Int] = []) {
        self.id = id
        self.start = start
        self.end = end
        self.type = type
        self.sponsor = sponsor
        self.confidence = confidence
        self.startConfidence = startConfidence
        self.endConfidence = endConfidence
        self.unitIndices = unitIndices
    }
}

public struct NextGenBlock: Codable, Equatable, Sendable {
    public let id: String
    public let start: Double
    public let end: Double
    public let confidence: Double
    public let skipConfidence: Double
    public let creativeIDs: [String]
    public let bridgeUnits: [Int]
    public let abstained: Bool

    public init(id: String, start: Double, end: Double, confidence: Double,
                skipConfidence: Double, creativeIDs: [String] = [],
                bridgeUnits: [Int] = [], abstained: Bool = false) {
        self.id = id
        self.start = start
        self.end = end
        self.confidence = confidence
        self.skipConfidence = skipConfidence
        self.creativeIDs = creativeIDs
        self.bridgeUnits = bridgeUnits
        self.abstained = abstained
    }
}

public struct NextGenDetectionResult: Codable, Equatable, Sendable {
    public let units: [NextGenEvidenceUnit]
    public let local: [NextGenLocalEvidence]
    public let temporal: [NextGenTemporalEvidence]
    public let creatives: [NextGenCreative]
    public let blocks: [NextGenBlock]
    public let skipSpans: [AdInterval]
    public let rejected: [String]
    public let residualBlocks: [NextGenBlock]
    public let iterations: Int
    public let diagnostics: [String: String]

    public init(
        units: [NextGenEvidenceUnit],
        local: [NextGenLocalEvidence],
        temporal: [NextGenTemporalEvidence],
        creatives: [NextGenCreative],
        blocks: [NextGenBlock],
        skipSpans: [AdInterval],
        rejected: [String],
        residualBlocks: [NextGenBlock] = [],
        iterations: Int = 0,
        diagnostics: [String: String] = [:]
    ) {
        self.units = units
        self.local = local
        self.temporal = temporal
        self.creatives = creatives
        self.blocks = blocks
        self.skipSpans = skipSpans
        self.rejected = rejected
        self.residualBlocks = residualBlocks
        self.iterations = iterations
        self.diagnostics = diagnostics
    }
}

public struct AdInterval: Codable, Equatable, Sendable {
    public let start: Double
    public let end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }
}

/// Builds the same kind of dense evidence grid used by the Python package.
/// Exact word timing is supplied by later ASR/audio stages when available; this
/// fallback splits at text-word boundaries and preserves source-row identity.
public enum NextGenEvidenceBuilder {
    public static func build(_ transcript: [TranscriptSegment], duration: Double,
                             targetSeconds: Double = 3, minSeconds: Double = 1,
                             maxSeconds: Double = 5,
                             includeGaps: Bool = true) -> [NextGenEvidenceUnit] {
        guard duration.isFinite, duration > 0,
              targetSeconds >= minSeconds, targetSeconds <= maxSeconds,
              minSeconds > 0 else { return [] }
        var result = [NextGenEvidenceUnit]()
        var cursor = 0.0
        for (source, row) in transcript.enumerated() {
            guard row.start.isFinite, row.end.isFinite, row.start < row.end else { continue }
            if row.end <= 0 || row.start >= duration { continue }
            if includeGaps && row.start > cursor + 0.000001 {
                appendGap(from: max(0, cursor), to: min(duration, row.start),
                          maxSeconds: maxSeconds, result: &result)
            }
            let start = max(cursor, max(0, row.start))
            let end = min(duration, row.end)
            guard start < end else { continue }
            let textWords = row.text.split(whereSeparator: { $0.isWhitespace })
            let timings: [TranscriptWordTiming]
            let supplied = (row.words ?? []).filter {
                $0.start.isFinite && $0.end.isFinite && $0.start >= start - 0.000001 &&
                $0.end <= end + 0.000001 && $0.end > $0.start && !$0.text.isEmpty &&
                $0.confidence.isFinite && (0...1).contains($0.confidence)
            }
            if !supplied.isEmpty {
                timings = supplied
            } else {
                let span = max(0.001, end - start)
                timings = textWords.indices.map { index in
                    TranscriptWordTiming(
                        start: start + span * Double(index) / Double(textWords.count),
                        end: start + span * Double(index + 1) / Double(textWords.count),
                        text: String(textWords[index]), confidence: 0)
                }
            }
            let words = timings.map { Substring($0.text) }
            if end - start <= maxSeconds {
                result.append(NextGenEvidenceUnit(index: result.count, start: start, end: end,
                                                  text: row.text, sourceIndices: [source],
                                                  words: timings.map {
                                                      NextGenWordTiming(text: $0.text, start: $0.start,
                                                                        end: $0.end, confidence: $0.confidence)
                                                  }, quality: ["synthetic_word_timing": timings.contains { $0.confidence > 0 } ? 0 : 1]))
                cursor = max(cursor, end)
                continue
            } else if words.count <= 1 {
                var segmentStart = start
                var first = true
                while segmentStart < end - 0.000001 {
                    let segmentEnd = min(end, segmentStart + maxSeconds)
                    result.append(NextGenEvidenceUnit(
                        index: result.count, start: segmentStart, end: segmentEnd,
                        text: first ? row.text : "", sourceIndices: [source],
                        quality: ["synthetic_word_timing": 1, "untimed_long_row": 1]))
                    segmentStart = segmentEnd
                    first = false
                }
                cursor = max(cursor, end)
                continue
            }
            var groups = [(Int, Int)]()
            var groupStart = 0
            for wordIndex in words.indices {
                let elapsed = timings[wordIndex].end - timings[groupStart].start
                let punctuation = String(words[wordIndex]).range(of: #"[.!?。！？]+(?:['"’”)]*)$"#, options: .regularExpression) != nil
                let enough = elapsed >= targetSeconds && wordIndex > groupStart
                if punctuation || (enough && elapsed >= targetSeconds * 0.65) {
                    groups.append((groupStart, wordIndex))
                    groupStart = wordIndex + 1
                }
            }
            if groupStart < words.count {
                if !groups.isEmpty && timings.last!.end - timings[groupStart].start < targetSeconds * 0.45 {
                    groups[groups.count - 1].1 = words.count - 1
                } else { groups.append((groupStart, words.count - 1)) }
            }
            for group in groups {
                appendGroup(words, from: group.0, through: group.1,
                            timings: timings, start: start, end: end, source: source, result: &result)
            }
            cursor = max(cursor, end)
        }
        if includeGaps && cursor < duration - 0.000001 {
            appendGap(from: cursor, to: duration, maxSeconds: maxSeconds, result: &result)
        }
        return result.enumerated().map { index, unit in
            NextGenEvidenceUnit(index: index, start: unit.start, end: unit.end,
                                text: unit.text, sourceIndices: unit.sourceIndices,
                                words: unit.words, audio: unit.audio,
                                audioFingerprint: unit.audioFingerprint, quality: unit.quality)
        }
    }

    private static func appendGroup(_ words: [Substring], from: Int, through: Int,
                                    timings: [TranscriptWordTiming], start: Double, end: Double, source: Int,
                                    result: inout [NextGenEvidenceUnit]) {
        guard from <= through, from >= 0, through < words.count else { return }
        let a = timings[from].start
        let b = timings[through].end
        let text = words[from...through].map(String.init).joined(separator: " ")
        let wordTimings = timings[from...through].map {
            NextGenWordTiming(text: $0.text, start: $0.start, end: $0.end, confidence: $0.confidence)
        }
        if b - a < 1, let previous = result.last, previous.sourceIndices == [source] {
            result[result.count - 1] = NextGenEvidenceUnit(index: previous.index, start: previous.start, end: b,
                text: previous.text + " " + text, sourceIndices: [source], words: previous.words + wordTimings,
                quality: previous.quality)
        } else {
            result.append(NextGenEvidenceUnit(index: result.count, start: a, end: b,
                text: text, sourceIndices: [source], words: wordTimings,
                quality: ["synthetic_word_timing": wordTimings.contains { $0.confidence > 0 } ? 0 : 1]))
        }
    }

    private static func appendGap(from start: Double, to end: Double, maxSeconds: Double,
                                  result: inout [NextGenEvidenceUnit]) {
        guard end > start, maxSeconds > 0 else { return }
        var cursor = start
        while cursor < end - 0.000001 {
            let boundary = min(end, cursor + maxSeconds)
            result.append(NextGenEvidenceUnit(index: result.count, start: cursor, end: boundary,
                                               text: "", sourceIndices: [], quality: ["audio_only": 1, "synthetic_word_timing": 0]))
            cursor = boundary
        }
    }
}

public enum NextGenHSMMDecoder {
    public struct Policy: Codable, Equatable, Sendable {
        public var minAdSeconds: Double = 4
        public var maxAdSeconds: Double = 1800
        public var maxContentSegmentSeconds: Double = 900
        public var maxBridgeSeconds: Double = 20
        public var bridgePenaltyPerSecond: Double = 0.055
        public var transitionCost: Double = 0.75
        public var adnessWeight: Double = 1.35
        public var paidnessWeight: Double = 0.24
        public var skipabilityWeight: Double = 0.20
        public var repeatWeight: Double = 1.5
        public var boundaryWeight: Double = 1.25
        public var boundaryEventPrior: Double = 0.02
        public var durationWeight: Double = 0.20
        public var priorWeight: Double = 0.18
        public var contentRiskWeight: Double = 1.4
        public var minimumSkipConfidence: Double = 0.72
        public var minimumBlockConfidence: Double = 0.45
        public var maximumDecodedUnits: Int = 8_192
        public var maximumBreaks: Int = 12

        public init() {}
    }

    private struct Span {
        let start: Int
        let end: Int
        let state: Int // 0 content, 1 ad
    }

    public static func decode(units: [NextGenEvidenceUnit], local: [NextGenLocalEvidence],
                             temporal: [NextGenTemporalEvidence], policy: Policy = .init(),
                             structuralPrior: ((Double, Double, Int) -> Double)? = nil) -> NextGenDetectionResult {
        guard !units.isEmpty, units.count == local.count,
              temporal.isEmpty || temporal.count == units.count else {
            return NextGenDetectionResult(units: units, local: local, temporal: temporal,
                                          creatives: [], blocks: [], skipSpans: [], rejected: ["invalid_evidence_lengths"])
        }
        let count = units.count
        if count > max(1, policy.maximumDecodedUnits) {
            return decodeLong(units: units, local: local, temporal: temporal, policy: policy,
                              structuralPrior: structuralPrior)
        }
        let ad = units.indices.map { index -> Double in
            guard temporal.count == count else { return clamp(local[index].adness) }
            return clamp(temporal[index].adness)
        }
        let starts = units.indices.map { index -> Double in
            guard temporal.count == count else { return clamp(local[index].adStart) }
            return clamp(temporal[index].adStart)
        }
        let ends = units.indices.map { index -> Double in
            guard temporal.count == count else { return clamp(local[index].adEnd) }
            return clamp(temporal[index].adEnd)
        }
        let durations = units.map { max(0.01, $0.duration) }
        var prefixAdLogits = [Double](repeating: 0, count: count + 1)
        var prefixPaidLogits = [Double](repeating: 0, count: count + 1)
        var prefixSkipLogits = [Double](repeating: 0, count: count + 1)
        var prefixRepeatLogits = [Double](repeating: 0, count: count + 1)
        var prefixDuration = [Double](repeating: 0, count: count + 1)
        var prefixWeak = [Double](repeating: 0, count: count + 1)
        var prefixStrong = [Int](repeating: 0, count: count + 1)
        var prefixBridge = [Double](repeating: 0, count: count + 1)
        let bridges = units.indices.map { index in
            temporal.count == count ? clamp(temporal[index].bridge) : 0
        }
        for index in units.indices {
            let paid = clamp(
                temporal.count == count
                    ? temporal[index].paidness
                    : local[index].paidness)
            let skip = clamp(temporal.count == count ? temporal[index].skipability ?? local[index].skipability : local[index].skipability)
            let repeated = clamp(max(local[index].repeatMatch, 0.5))
            let weight = durations[index] / 3
            prefixAdLogits[index + 1] = prefixAdLogits[index] + weight * logit(ad[index])
            prefixPaidLogits[index + 1] = prefixPaidLogits[index] + weight * logit(paid)
            prefixSkipLogits[index + 1] = prefixSkipLogits[index] + weight * logit(skip)
            prefixRepeatLogits[index + 1] = prefixRepeatLogits[index] + weight * logit(repeated)
            prefixDuration[index + 1] = prefixDuration[index] + durations[index]
            prefixWeak[index + 1] = prefixWeak[index]
                + (ad[index] < 0.35 && bridges[index] < 0.55 ? durations[index] : 0)
            prefixStrong[index + 1] = prefixStrong[index]
                + (ad[index] >= 0.58 || bridges[index] >= 0.60 ? 1 : 0)
            prefixBridge[index + 1] = prefixBridge[index] + weight * bridges[index]
        }
        let breakLimit = max(1, policy.maximumBreaks)
        func key(_ position: Int, _ state: Int, _ breaks: Int) -> Int {
            (position * 2 + state) * (breakLimit + 1) + breaks
        }
        var dp = [Double](repeating: -Double.greatestFiniteMagnitude, count: (count + 1) * 2 * (breakLimit + 1))
        var back = [(Int, Int, Int)](repeating: (-1, -1, -1), count: dp.count)
        dp[key(0, 0, 0)] = 0
        var adFloor = 0
        for end in 1...count {
            if Task.isCancelled {
                return NextGenDetectionResult(units: units, local: local, temporal: temporal,
                    creatives: [], blocks: [], skipSpans: [], rejected: ["cancelled"])
            }
            do {
                let start = end - 1
                let content = -(prefixAdLogits[end] - prefixAdLogits[start])
                for breaks in 0...breakLimit {
                    for previous in 0..<2 where dp[key(start, previous, breaks)] > -Double.greatestFiniteMagnitude / 2 {
                        let transition = previous == 0 ? 0 : -policy.transitionCost
                        let value = dp[key(start, previous, breaks)] + content + transition
                        if value > dp[key(end, 0, breaks)] {
                            dp[key(end, 0, breaks)] = value
                            back[key(end, 0, breaks)] = (start, previous, breaks)
                        }
                    }
                }
            }
            while adFloor < end - 1 && units[adFloor].start < units[end - 1].end - policy.maxAdSeconds { adFloor += 1 }
            for start in adFloor..<end {
                let seconds = units[end - 1].end - units[start].start
                guard seconds > 0 else { continue }
                let base = policy.adnessWeight * (prefixAdLogits[end] - prefixAdLogits[start])
                    + policy.paidnessWeight * (prefixPaidLogits[end] - prefixPaidLogits[start])
                    + policy.skipabilityWeight * (prefixSkipLogits[end] - prefixSkipLogits[start])
                    + policy.repeatWeight * (prefixRepeatLogits[end] - prefixRepeatLogits[start])
                let edge = policy.boundaryWeight * 0.5 * (logit(starts[start]) + logit(ends[end - 1]) - 2 * logit(policy.boundaryEventPrior))
                var durationScore = -0.12 * abs(log(max(0.25, seconds) / 35))
                if seconds < policy.minAdSeconds { durationScore -= (policy.minAdSeconds - seconds) * 1.5 }
                if seconds > policy.maxAdSeconds { durationScore -= (seconds - policy.maxAdSeconds) / 10 }
                durationScore *= policy.durationWeight
                let strong = prefixStrong[end] - prefixStrong[start]
                let weakSeconds = prefixWeak[end] - prefixWeak[start]
                let bridgeBonus: Double = strong >= 2 && weakSeconds <= policy.maxBridgeSeconds
                    ? prefixBridge[end] - prefixBridge[start] - policy.bridgePenaltyPerSecond * weakSeconds
                    : -policy.contentRiskWeight * weakSeconds / max(5, seconds)
                let segment = base + edge + durationScore + bridgeBonus
                for breaks in 0..<breakLimit where dp[key(start, 0, breaks)] > -Double.greatestFiniteMagnitude / 2 {
                    let priorHint = structuralPrior?(units[start].start, units[end - 1].end, breaks + 1) ?? 0
                    let boundedPrior = priorHint.isFinite ? max(-0.25, min(0.25, priorHint)) : 0
                    let value = dp[key(start, 0, breaks)] + segment
                        + min(0.20, max(0, policy.priorWeight)) * boundedPrior
                        - policy.transitionCost
                    if value > dp[key(end, 1, breaks + 1)] {
                        dp[key(end, 1, breaks + 1)] = value
                        back[key(end, 1, breaks + 1)] = (start, 0, breaks)
                    }
                }
            }
        }
        var state = 0
        var breakCount = 0
        for candidateState in 0..<2 {
            for breaks in 0...breakLimit where dp[key(count, candidateState, breaks)] > dp[key(count, state, breakCount)] {
                state = candidateState
                breakCount = breaks
            }
        }
        var spans = [Span]()
        var position = count
        while position > 0 {
            let item = back[key(position, state, breakCount)]
            let start = item.0 >= 0 ? item.0 : position - 1
            let previous = item.1 >= 0 ? item.1 : 0
            spans.append(Span(start: start, end: position, state: state))
            state = previous
            breakCount = max(0, item.2)
            position = start
        }
        let adSpans = spans.reversed().filter { $0.state == 1 }
        var creatives = [NextGenCreative]()
        for (index, span) in adSpans.enumerated() {
            let ids = Array(span.start..<span.end)
            let mean = ids.map { ad[$0] }.reduce(0, +) / Double(max(1, ids.count))
            let startConfidence = starts[span.start]
            let endConfidence = ends[span.end - 1]
            let startEvidence = 1 / (1 + exp(-max(-30, min(30, logit(startConfidence) - logit(policy.boundaryEventPrior)))))
            let endEvidence = 1 / (1 + exp(-max(-30, min(30, logit(endConfidence) - logit(policy.boundaryEventPrior)))))
            let paidMean = ids.map { i in temporal.count == count ? temporal[i].paidness : local[i].paidness }.reduce(0, +) / Double(ids.count)
            let skipMean = ids.map { i in temporal.count == count ? temporal[i].skipability ?? local[i].skipability : local[i].skipability }.reduce(0, +) / Double(ids.count)
            var typeScores: [String: Double] = [:]
            for i in ids {
                let scores = temporal.count == count ? temporal[i].typeScores : local[i].typeScores
                for (type, score) in scores { typeScores[type, default: 0] += score }
            }
            // Stable AD_TYPES order breaks equal-probability ties like Python.
            var type = NextGenAdType.unknown
            var bestTypeScore = -Double.infinity
            for candidate in NextGenAdType.allCases {
                if let score = typeScores[candidate.rawValue], score > bestTypeScore {
                    type = candidate; bestTypeScore = score
                }
            }
            let sponsor: String? = nil
            creatives.append(NextGenCreative(id: "creative-\(index)", start: units[span.start].start,
                                              end: units[span.end - 1].end, type: type, sponsor: sponsor,
                                              confidence: clamp(0.50 * mean + 0.15 * paidMean + 0.15 * skipMean + 0.20 * sqrt(startEvidence * endEvidence)),
                                              startConfidence: startConfidence, endConfidence: endConfidence,
                                              unitIndices: ids))
        }
        var blockGroups = [[NextGenCreative]]()
        var blockBridges = [[Int]]()
        for creative in creatives {
            guard let previous = blockGroups.last?.last else {
                blockGroups.append([creative]); blockBridges.append([]); continue
            }
            let gap = creative.start - previous.end
            let gapIndices = units.indices.filter { units[$0].start >= previous.end && units[$0].end <= creative.start }
            let bridgeScore = gapIndices.isEmpty ? 1.0 : gapIndices.map { bridges[$0] }.reduce(0, +) / Double(gapIndices.count)
            if gap <= policy.maxBridgeSeconds && bridgeScore >= 0.45 {
                blockGroups[blockGroups.count - 1].append(creative)
                blockBridges[blockBridges.count - 1].append(contentsOf: gapIndices)
            } else {
                blockGroups.append([creative]); blockBridges.append([])
            }
        }
        let blocks = blockGroups.enumerated().map { index, group in
            let confidence = group.map(\.confidence).min() ?? 0
            let inside = units.indices.filter {
                units[$0].start >= group[0].start && units[$0].end <= group[group.count - 1].end && bridges[$0] >= 0.60
            }
            let bridgeScore = inside.isEmpty ? 1 : inside.map { bridges[$0] }.reduce(0, +) / Double(inside.count)
            let skipConfidence = clamp(confidence * (1 - 0.55 * (1 - bridgeScore)))
            return NextGenBlock(id: "block-\(group.count)-\(Int((group[0].start * 1000).rounded(.toNearestOrEven)))", start: group[0].start,
                                end: group[group.count - 1].end, confidence: confidence,
                                skipConfidence: skipConfidence, creativeIDs: group.map(\.id),
                                bridgeUnits: inside,
                                abstained: skipConfidence < policy.minimumSkipConfidence)
        }
        let spansToSkip = blocks.filter { !$0.abstained && $0.skipConfidence >= policy.minimumSkipConfidence }
            .map { AdInterval(start: $0.start, end: $0.end) }
        return NextGenDetectionResult(units: units, local: local, temporal: temporal,
                                      creatives: creatives, blocks: blocks, skipSpans: spansToSkip,
                                      rejected: creatives.filter { $0.confidence < policy.minimumBlockConfidence }.map { "low_interval_confidence:\($0.id)" }
                                        + blocks.filter(\.abstained).map { "skip_purity_or_confidence:\($0.id)" })
    }

    private static func decodeLong(
        units: [NextGenEvidenceUnit],
        local: [NextGenLocalEvidence],
        temporal: [NextGenTemporalEvidence],
        policy: Policy,
        structuralPrior: ((Double, Double, Int) -> Double)?
    ) -> NextGenDetectionResult {
        let count = units.count
        let windowSize = max(1, policy.maximumDecodedUnits)
        let overlap = min(max(1, windowSize / 10), max(0, windowSize - 1))
        let stride = max(1, windowSize - overlap)
        var blocks = [NextGenBlock]()
        var creatives = [NextGenCreative]()
        var statePath = [String](repeating: "CONTENT", count: count)
        var rejected = ["long_episode_windowing"]
        var window = 0
        var start = 0
        while start < count {
            let end = min(count, start + windowSize)
            let source = Array(start..<end)
            let windowUnits = source.enumerated().map { offset, index in
                let unit = units[index]
                return NextGenEvidenceUnit(index: offset, start: unit.start, end: unit.end,
                                           text: unit.text, sourceIndices: unit.sourceIndices,
                                           words: unit.words, audio: unit.audio,
                                           audioFingerprint: unit.audioFingerprint, quality: unit.quality)
            }
            var windowPolicy = policy
            windowPolicy.maximumDecodedUnits = windowSize
            let decoded = decode(
                units: windowUnits,
                local: Array(local[start..<end]),
                temporal: temporal.isEmpty ? [] : Array(temporal[start..<end]),
                policy: windowPolicy,
                structuralPrior: structuralPrior)
            for (index, state) in decoded.blocks.flatMap({ block in
                units.indices.filter { units[$0].start >= block.start && units[$0].end <= block.end }
                    .map { ($0, "AD") }
            }) {
                statePath[index] = state
            }
            var ids = [String: String]()
            for creative in decoded.creatives {
                let id = "w\(window)-\(creative.id)"
                ids[creative.id] = id
                creatives.append(NextGenCreative(
                    id: id, start: creative.start, end: creative.end, type: creative.type,
                    sponsor: creative.sponsor, confidence: creative.confidence,
                    startConfidence: creative.startConfidence, endConfidence: creative.endConfidence,
                    unitIndices: creative.unitIndices.map { $0 + start }))
            }
            for block in decoded.blocks {
                let candidate = NextGenBlock(
                    id: "w\(window)-\(block.id)", start: block.start, end: block.end,
                    confidence: block.confidence, skipConfidence: block.skipConfidence,
                    creativeIDs: block.creativeIDs.map { ids[$0] ?? $0 },
                    bridgeUnits: block.bridgeUnits.map { $0 + start },
                    abstained: block.abstained)
                if let existingIndex = blocks.firstIndex(where: {
                    max($0.start, candidate.start) < min($0.end, candidate.end)
                }) {
                    let existing = blocks[existingIndex]
                    var creativeIDs = existing.creativeIDs
                    for id in candidate.creativeIDs where !creativeIDs.contains(id) { creativeIDs.append(id) }
                    blocks[existingIndex] = NextGenBlock(
                        id: existing.id,
                        start: min(existing.start, candidate.start),
                        end: max(existing.end, candidate.end),
                        confidence: min(existing.confidence, candidate.confidence),
                        skipConfidence: min(existing.skipConfidence, candidate.skipConfidence),
                        creativeIDs: creativeIDs,
                        bridgeUnits: Array(Set(existing.bridgeUnits + candidate.bridgeUnits)).sorted(),
                        abstained: existing.abstained || candidate.abstained)
                } else {
                    blocks.append(candidate)
                }
            }
            if end == count { break }
            start += stride
            window += 1
        }
        blocks.sort { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
        let spans = blocks.filter { !$0.abstained && $0.skipConfidence >= policy.minimumSkipConfidence }
            .map { AdInterval(start: $0.start, end: $0.end) }
        rejected.append("long_episode_units:\(count)")
        return NextGenDetectionResult(
            units: units, local: local, temporal: temporal, creatives: creatives,
            blocks: blocks, skipSpans: spans, rejected: rejected)
    }

    private static func clamp(_ value: Double) -> Double { max(0, min(1, value.isFinite ? value : 0)) }
    private static func logit(_ value: Double) -> Double {
        let p = max(0.00001, min(0.99999, clamp(value)))
        return log(p) - log1p(-p)
    }
}
