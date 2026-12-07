import Foundation

/// The structure model's chapter types, in its output order. The raw values
/// are stored on chapters and must not change.
public enum ChapterKind: Int, CaseIterable, Codable, Sendable {
    case teaser = 0, intro, content, promo, housekeeping, outro, ad

    public var name: String {
        switch self {
        case .teaser: "teaser"
        case .intro: "intro"
        case .content: "content"
        case .promo: "promo"
        case .housekeeping: "housekeeping"
        case .outro: "outro"
        case .ad: "ad"
        }
    }

    public init?(name: String) {
        guard let kind = Self.allCases.first(where: { $0.name == name }) else { return nil }
        self = kind
    }
}

/// `structure-config.json`, written by `structure_model.package`.
public struct StructureConfig: Decodable, Sendable {
    public struct Window: Decodable, Sendable { public let length: Int; public let overlap: Int }
    public struct Vocabulary: Decodable, Sendable {
        public let originalSize: Int
        public let size: Int
        public let kept: [Int32]
        public let unk: Int32
        public let pad: Int32
        public let eos: Int32
        enum CodingKeys: String, CodingKey {
            case originalSize = "original_size", size, kept, unk, pad, eos
        }
    }
    public struct Chapters: Decodable, Sendable {
        public let startThreshold: Double
        public let toleranceSeconds: Double
        enum CodingKeys: String, CodingKey { case startThreshold = "start_threshold", toleranceSeconds = "tolerance_seconds" }
    }
    public struct Titles: Decodable, Sendable { public let length: Int; public let prefixes: [String: [Int32]] }
    public struct Ads: Decodable, Sendable {
        public let logitClip: Double
        public let decoder: SemiMarkovConfig
        public let durationPrior: AdDurationPrior
        enum CodingKeys: String, CodingKey { case logitClip = "logit_clip", decoder, durationPrior = "duration_prior" }
    }
    public struct TimeFeatures: Decodable, Sendable { public let schema: String; public let count: Int; public let digest: String }

    public let schemaVersion: Int
    public let window: Window
    public let vocabulary: Vocabulary
    public let types: [String]
    public let chapters: Chapters
    public let titles: Titles
    public let ads: Ads
    public let timeFeatures: TimeFeatures
    enum CodingKeys: String, CodingKey {
        case schemaVersion, window, vocabulary, types, chapters, titles, ads, timeFeatures = "time_features"
    }

    public func validate() throws {
        guard schemaVersion == 1, types == ChapterKind.allCases.map(\.name),
              window.length > 0, window.overlap >= 0, window.overlap < window.length,
              vocabulary.kept.count <= vocabulary.size, vocabulary.kept.allSatisfy({ $0 >= 0 && Int($0) < vocabulary.originalSize }),
              [vocabulary.unk, vocabulary.pad, vocabulary.eos].allSatisfy({ $0 >= 0 && Int($0) < vocabulary.kept.count }),
              chapters.startThreshold > 0, chapters.startThreshold < 1, chapters.toleranceSeconds >= 0,
              titles.length > 1, ChapterKind.allCases.allSatisfy({ (titles.prefixes[$0.name]?.count ?? titles.length) < titles.length }),
              ads.logitClip > 0,
              timeFeatures.schema == AdDetectionCore.TimeFeatures.schema, timeFeatures.digest == AdDetectionCore.TimeFeatures.digest,
              timeFeatures.count == AdDetectionCore.TimeFeatures.count else {
            throw StructureInputError.invalidConfiguration
        }
        try ads.decoder.validate()
        try ads.durationPrior.validate()
    }

    /// Original id -> pruned id; ids outside the kept set become `unk`.
    public func prunedTable() -> [Int32] {
        var table = [Int32](repeating: vocabulary.unk, count: vocabulary.originalSize)
        for (pruned, original) in vocabulary.kept.enumerated() { table[Int(original)] = Int32(pruned) }
        return table
    }
}

/// One model window: pruned ids, mask and timing, and each token's word.
public struct StructureWindowInput: Sendable {
    public let ids: [Int32]
    public let mask: [Int32]
    public let time: [Float]
    public let wordIndex: [Int]
}

public struct StructureChapter: Codable, Equatable, Sendable {
    public let first: Int
    public let last: Int
    public let start: Double
    public let kind: ChapterKind
    public init(first: Int, last: Int, start: Double, kind: ChapterKind) {
        self.first = first; self.last = last; self.start = start; self.kind = kind
    }
}

/// An episode laid out for the model the way `text_ads.windows.make_windows`
/// does it: no special tokens, fixed windows with overlap, and every word
/// read from the window where its first subword sits most centrally.
public struct StructurePlan: Sendable {
    public let words: [ModelWord]
    public let tokens: [ModelToken]
    public let alignment: [Int?]
    public let windows: [ModelWindow]
    /// Per word: the window it is read from and its first subword's position there.
    public let owner: [(window: Int, local: Int)]
    public let length: Int

    public init(text: String, words: [ModelWord], tokenizer: GemmaTokenizer, length: Int, overlap: Int) throws {
        guard !words.isEmpty else { throw StructureInputError.invalidInput }
        let tokens = tokenizer.tokenize(text)
        let alignment = try ModelInput.align(tokens: tokens, words: words, textLength: text.unicodeScalars.count)
        var first = [Int?](repeating: nil, count: words.count)
        for (position, word) in alignment.enumerated() {
            if let word, first[word] == nil { first[word] = position }
        }
        guard first.allSatisfy({ $0 != nil }) else { throw StructureInputError.invalidInput }
        let windows = try ModelInput.windows(tokenCount: tokens.count, size: length, overlap: overlap)
        var owner: [(window: Int, local: Int)] = []
        owner.reserveCapacity(words.count)
        for position in first.map({ $0! }) {
            var best: (score: Int, window: Int)?
            for (index, window) in windows.enumerated() where window.start <= position && position < window.end {
                let score = min(position - window.start, window.end - 1 - position)
                // Ties go to the earlier window.
                if best == nil || score > best!.score { best = (score, index) }
            }
            guard let best else { throw StructureInputError.invalidInput }
            owner.append((best.window, position - windows[best.window].start))
        }
        self.words = words
        self.tokens = tokens
        self.alignment = alignment
        self.windows = windows
        self.owner = owner
        self.length = length
    }

    public func input(window index: Int, table: [Int32], pad: Int32, vectors: [[Float]]) throws -> StructureWindowInput {
        let window = windows[index]
        let count = TimeFeatures.count
        guard vectors.count == words.count, vectors.allSatisfy({ $0.count == count }) else {
            throw StructureInputError.invalidInput
        }
        var ids = [Int32](repeating: pad, count: length)
        var mask = [Int32](repeating: 0, count: length)
        var time = [Float](repeating: 0, count: length * count)
        var wordIndex = [Int](repeating: -1, count: length)
        for local in 0..<window.count {
            let token = tokens[window.start + local]
            guard table.indices.contains(Int(token.id)) else { throw StructureInputError.invalidInput }
            ids[local] = table[Int(token.id)]
            mask[local] = 1
            guard let word = alignment[window.start + local] else { continue }
            wordIndex[local] = word
            for feature in 0..<count { time[local * count + feature] = vectors[word][feature] }
        }
        return StructureWindowInput(ids: ids, mask: mask, time: time, wordIndex: wordIndex)
    }
}

public enum StructureInference {
    /// `structure_model.grade.logit`: probabilities clipped, then the logit clipped.
    public static func logit(_ p: Double, clip: Double) -> Double {
        let q = min(max(p, 1e-9), 1 - 1e-9)
        return min(max(log(q) - log1p(-q), -clip), clip)
    }

    public static func softmax(_ logits: ArraySlice<Float>) -> [Double] {
        let peak = Double(logits.max() ?? 0)
        let values = logits.map { exp(Double($0) - peak) }
        let total = values.reduce(0, +)
        return values.map { $0 / total }
    }

    /// The semi-Markov decoder's evidence: ad = logit P(ad); ad start = logit
    /// of a chapter starting at the word; ad end = that of the next word.
    public static func adEvidence(types: [[Double]], starts: [Double], clip: Double) -> AdEvidence {
        let ad = ChapterKind.ad.rawValue
        let following = Array(starts.dropFirst()) + [0.5]
        return AdEvidence(adness: types.map { logit($0[ad], clip: clip) },
                                starts: starts.map { logit($0, clip: clip) },
                                ends: following.map { logit($0, clip: clip) })
    }

    /// `structure_model.chapters`: starts at least `threshold` and the highest
    /// within `tolerance` seconds (the first word always starts one); each
    /// chapter's type is the argmax of its mean type probability.
    public static func chapters(times: [Double], types: [[Double]], starts: [Double],
                                threshold: Double, tolerance: Double) -> [StructureChapter] {
        guard !times.isEmpty, types.count == times.count, starts.count == times.count else { return [] }
        var chosen = [0]
        let order = starts.indices.sorted { starts[$0] != starts[$1] ? starts[$0] > starts[$1] : $0 < $1 }
        for index in order {
            if starts[index] < threshold { break }
            if chosen.allSatisfy({ abs(times[index] - times[$0]) > tolerance }) { chosen.append(index) }
        }
        let bounds = chosen.sorted() + [times.count]
        return zip(bounds, bounds.dropFirst()).map { first, end in
            var mean = [Double](repeating: 0, count: ChapterKind.allCases.count)
            for word in first..<end { for k in mean.indices { mean[k] += types[word][k] } }
            var best = 0
            for k in mean.indices where mean[k] > mean[best] { best = k }
            return StructureChapter(first: first, last: end - 1, start: times[first], kind: ChapterKind(rawValue: best)!)
        }
    }

    /// The chapters the app keeps from `chapters(...)`, which follow the
    /// labels' granularity (a median content chapter of 3 minutes) and read
    /// like a transcript in the app. App policy, after the measured decode:
    /// - back-to-back chapters of one non-content, non-ad type are one
    ///   chapter (two outros in a row are one outro);
    /// - inside a run of content chapters, boundaries are kept strongest
    ///   first while every content chapter stays at least `minimumContent`
    ///   seconds long (by default 4 minutes or a twelfth of the episode);
    /// - ads stay one chapter per sponsor, for the sponsor names.
    public static func consolidate(_ chapters: [StructureChapter], times: [Double], starts: [Double],
                                   duration: Double, minimumContent: Double? = nil) -> [StructureChapter] {
        guard !chapters.isEmpty, starts.count == times.count,
              chapters.allSatisfy({ times.indices.contains($0.first) }) else { return chapters }
        let minimum = minimumContent ?? max(240, duration / 12)
        // Same-type runs outside content and ads collapse into their first chapter.
        var merged: [StructureChapter] = []
        for chapter in chapters {
            if let last = merged.last, last.kind == chapter.kind, chapter.kind != .content, chapter.kind != .ad {
                merged[merged.count - 1] = StructureChapter(first: last.first, last: chapter.last,
                                                            start: last.start, kind: last.kind)
            } else {
                merged.append(chapter)
            }
        }
        var result: [StructureChapter] = []
        var index = 0
        while index < merged.count {
            guard merged[index].kind == .content else { result.append(merged[index]); index += 1; continue }
            var end = index
            while end + 1 < merged.count, merged[end + 1].kind == .content { end += 1 }
            let run = Array(merged[index...end])
            let runEnd = end + 1 < merged.count ? merged[end + 1].start : max(duration, run.last!.start)
            var kept: [Double] = [run[0].start, runEnd]
            var keptIndices: Set<Int> = [0]
            let candidates = run.indices.dropFirst().sorted {
                starts[run[$0].first] != starts[run[$1].first]
                    ? starts[run[$0].first] > starts[run[$1].first] : $0 < $1
            }
            for candidate in candidates {
                let start = run[candidate].start
                let before = kept.filter { $0 <= start }.max() ?? run[0].start
                let after = kept.filter { $0 > start }.min() ?? runEnd
                if start - before >= minimum, after - start >= minimum {
                    kept.append(start)
                    keptIndices.insert(candidate)
                }
            }
            let firsts = keptIndices.sorted()
            for (position, first) in firsts.enumerated() {
                let last = position + 1 < firsts.count ? run[firsts[position + 1] - 1].last : run[run.count - 1].last
                result.append(StructureChapter(first: run[first].first, last: last, start: run[first].start, kind: .content))
            }
            index = end + 1
        }
        return result
    }

    /// The window a chapter's title is written from: where its first word's
    /// first subword sits most centrally (padding counts toward the edge).
    /// Returns the window and the chapter's token span in it.
    public static func titleWindow(for chapter: StructureChapter, inputs: [Int: StructureWindowInput],
                                   length: Int) -> (window: Int, span: [Int32])? {
        var best: (centrality: Int, window: Int)?
        for (index, input) in inputs.sorted(by: { $0.key < $1.key }) {
            guard let position = input.wordIndex.firstIndex(of: chapter.first) else { continue }
            let centrality = min(position, length - position)
            if best == nil || centrality > best!.centrality { best = (centrality, index) }
        }
        guard let best, let input = inputs[best.window] else { return nil }
        return (best.window, input.wordIndex.map { $0 >= chapter.first && $0 <= chapter.last ? 1 : 0 })
    }
}

// MARK: - Ad decoding

/// `text_ads.decode.DecodeConfig` for `semi_markov` (hysteresis keys are read
/// by other decoders and ignored here).
public struct SemiMarkovConfig: Codable, Equatable, Sendable {
    public let mode: String
    public let threshold: Double
    public let temperature: Double
    public let boundaryWeight: Double
    public let durationWeight: Double
    public let segmentPenalty: Double
    public let minSeconds: Double
    public let maxSeconds: Double
    public let maxWords: Int
    public let maxGapSeconds: Double

    enum CodingKeys: String, CodingKey {
        case mode, threshold, temperature
        case boundaryWeight = "boundary_weight", durationWeight = "duration_weight"
        case segmentPenalty = "segment_penalty", minSeconds = "min_seconds", maxSeconds = "max_seconds"
        case maxWords = "max_words", maxGapSeconds = "max_gap_seconds"
    }

    public func validate() throws {
        guard mode == "semi_markov", maxWords > 0, temperature.isFinite, temperature > 0,
              [threshold, boundaryWeight, durationWeight, segmentPenalty, minSeconds, maxSeconds, maxGapSeconds].allSatisfy(\.isFinite),
              minSeconds >= 0, maxSeconds > minSeconds, maxGapSeconds >= 0 else {
            throw StructureInputError.invalidConfiguration
        }
    }
}

/// Log-normal ad durations, fit on training ads only.
public struct AdDurationPrior: Codable, Equatable, Sendable {
    public let logMean: Double
    public let logSD: Double
    public let count: Int
    enum CodingKeys: String, CodingKey { case logMean = "log_mean", logSD = "log_sd", count }

    public func validate() throws {
        guard logMean.isFinite, logSD.isFinite, logSD > 0, count > 0 else { throw StructureInputError.invalidConfiguration }
    }

    public func score(seconds: Double) -> Double {
        guard seconds > 0 else { return -.infinity }
        let z = (log(seconds) - logMean) / logSD
        return -0.5 * z * z - log(seconds * logSD)
    }
}

/// `text_ads.decode.semi_markov`: the best two-state path, where content
/// scores zero and every ad interval competes. Ties prefer content, then the
/// earliest interval.
public enum SemiMarkovAdDecoder {
    public static func decode(words: [ModelWord], evidence: AdEvidence, config: SemiMarkovConfig,
                              prior: AdDurationPrior?) throws -> [DetectedAdInterval] {
        try config.validate()
        try prior?.validate()
        try evidence.validate(count: words.count)
        var previousStart = -Double.infinity
        for word in words {
            guard word.start.isFinite, word.end.isFinite, word.start >= 0, word.end > word.start,
                  word.start >= previousStart else { throw StructureInputError.invalidInput }
            previousStart = word.start
        }
        let count = words.count
        guard count > 0 else { return [] }
        var prefix = [Double](repeating: 0, count: count + 1)
        var gapPrefix = [Int](repeating: 0, count: count + 1)
        for i in 0..<count {
            prefix[i + 1] = prefix[i] + evidence.adness[i] / config.temperature - config.threshold
            let gap = i > 0 && words[i].start - words[i - 1].end > config.maxGapSeconds ? 1 : 0
            gapPrefix[i + 1] = gapPrefix[i] + gap
        }
        var best = [Double](repeating: 0, count: count + 1)
        var choice = [Int?](repeating: nil, count: count + 1)
        for end in 1...count {
            best[end] = best[end - 1]
            let firstMin = max(0, end - config.maxWords)
            for first in (firstMin..<end).reversed() {
                let seconds = words[end - 1].end - words[first].start
                if seconds > config.maxSeconds { break }
                if gapPrefix[end] - gapPrefix[first + 1] > 0 { break }
                if seconds < config.minSeconds { continue }
                let score = best[first] + prefix[end] - prefix[first]
                    + config.boundaryWeight * (evidence.starts[first] + evidence.ends[end - 1]) / config.temperature
                    + config.durationWeight * (prior?.score(seconds: seconds) ?? 0) - config.segmentPenalty
                if score > best[end] + 1e-10 {
                    best[end] = score
                    choice[end] = first
                }
            }
        }
        var spans: [(Int, Int)] = []
        var cursor = count
        while cursor > 0 {
            if let first = choice[cursor] {
                spans.append((first, cursor - 1))
                cursor = first
            } else {
                cursor -= 1
            }
        }
        return spans.reversed().map { (span: (Int, Int)) -> DetectedAdInterval in
            let (first, last) = span
            return DetectedAdInterval(start: words[first].start, end: words[last].end,
                                       startScore: ModelInput.sigmoid(evidence.starts[first]),
                                       endScore: ModelInput.sigmoid(evidence.ends[last]),
                                       startUncertainty: words[first].end - words[first].start,
                                       endUncertainty: words[last].end - words[last].start)
        }
    }
}
