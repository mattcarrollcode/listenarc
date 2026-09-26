import Foundation

/// Swift port of the frozen canonical lexical-v3 detector (originally
/// benchmarks/scripts/lexical_detector.py, kept at tag archive/benchmarks).
///
/// The detector separates sponsor speech acts from bare URLs and creator
/// self-promotion. URLs can extend an already armed candidate, but cannot arm
/// or qualify one by themselves. The following-line evidence pass is
/// intentional because ASR frequently splits a sponsor opener across rows.
public enum AdDetector {
    public static let version = "lexical-v3"

    // MARK: - Patterns (verbatim from lexical_detector.py, flattened)

    private static let explicitOpenerPattern = [
        #"(this\s+message\s+comes\s+from)"#,
        #"(support\s+for\s+(?:this|the|our)\b[^.?!]{0,90}?\bcome?s?\s+from)"#,
        #"((?:this|the|today'?s)\s+(?:portion\s+of\s+(?:this|the|today'?s)\s+)?(?:episode|show|podcast|video)\s+(?:is|was)\s+(?:sponsored\s+by|brought\s+to\s+you\s+by))"#,
        #"((?:this|today'?s)\s+(?:portion|segment)\s+(?:is|was)\s+(?:sponsored\s+by|brought\s+to\s+you\s+by))"#,
        #"(today'?s\s+sponsors?\b)"#,
        #"((?:thanks|thank\s+you)(?:\s+to)?\b[^.?!]{0,80}?\bfor\s+sponsor(?:ing|ship)\b)"#,
        #"(thank\s+you\s+to\s+(?:our|the)\s+sponsors?\b)"#,
        #"(\bwe\s+(?:do\s+)?have\s+(?:some\s+|a\s+few\s+)?sponsors?\b)"#,
        #"(\ba\s+(?:quick\s+)?word\s+from\s+(?:our\s+)?sponsors?\b)"#,
        #"((?:this|today'?s)\s+episode\s+of\b[^.?!]{0,60}?\b(?:is|was)\s+presented\s+by\b)"#,
        #"(\bour\s+sponsor\b[^.?!]{0,60}?\bcomes?\s+in\b)"#,
        #"(\bwe(?:'|’)?ve\s+partnered\s+with\b[^.?!]{0,80}?\bto\s+sponsor\b)"#
    ].joined(separator: "|")

    private static let weakOpenerPattern = [
        #"(\b(?:is\s+)?sponsored\s+by\b)"#,
        #"(brought\s+to\s+you\s+by\b)"#,
        #"(paid\s+(?:for\s+)?by\b)"#,
        #"(presented?\s+by\b)"#,
        #"(\b(?!(?:it|that|this|those|these|he|she|somebody|individual|opening)\b)[\w.-]{3,}\s+presents\b)"#
    ].joined(separator: "|")

    private static let ctaPattern = [
        #"(terms\s+(?:and\s+conditions\s+)?apply)"#,
        #"(restrictions\s+(?:and\s+exclusions\s+)?apply)"#,
        #"(rules\s+and\s+restrictions\s+(?:may\s+)?apply)"#,
        #"(promo\s+code|use\s+code\b)"#,
        #"(\d+\s*%\s*off|\bpercent\s+off\b|up\s+to\s+\d+\s*%\s+off)"#,
        #"(\b\d+\s*%\s+off\b[^.?!]{0,45}\bfirst\s+(?:order|purchase|box)\b)"#,
        #"(\bfree\s+shipping\b)"#,
        #"(free\s+(?:trial|audiobook|quote))"#,
        #"(download\s+(?!(?:these|those|other|any)\b)[^.?!]{0,50}\bapp\b)"#,
        #"(listen\s+(?:to|at)\s+(?:the\s+)?(?:free\s+)?(?:audiobook|podcast|show)\b)"#,
        #"(find\s+more\s+on\b)"#,
        #"(taxes\s+and\s+fees\s+extra)"#,
        #"(learn\s+more\s+at\b|find\s+out\s+more\s+at\b)"#,
        #"(get\s+started\s+at\b|start\s+your\s+free\s+trial\b)"#,
        #"(sign\s+up\s+(?:today|now|at)\b)"#,
        #"(\bregister\s+(?:now|today|for\s+free)(?:\s+at)?\b)"#,
        #"(\bfor\s+full\s+details\b)"#,
        #"(available\s+on\s+plus\s+and\s+pro\s+plans)"#,
        #"(\b(?:scan|use|open)\s+(?:the\s+|this\s+|that\s+)?qr\s+code\b)"#,
        #"(\b(?:save|get)\s+\d+\s*%\s+on\s+your\s+first\s+(?:order|purchase|box)\b)"#,
        #"(\bget\s+started\s+building\s+for\s+free\s+today\b)"#,
        #"(\b(?:try|get)\s+it\s+for\s+free\s+today\s+at\b)"#
    ].joined(separator: "|")

    private static let actionCTAPattern = [
        #"(see\s+(?:[a-z0-9][a-z0-9-]*\.)+(?:com|org)\s+for\s+details)"#,
        #"(\b(?:visit|go\s+to|head\s+to|check\s+out)\s+(?:[a-z0-9][a-z0-9-]*\.)+(?:com|org|net|ai|io|app|co|pro|bio)\b)"#,
        #"(\b(?:visit|go\s+to|head\s+to|check\s+out)\s+[a-z0-9][a-z0-9-]+\s+(?:dot|d)\s+(?:com|org|net|ai|io|app|co|pro|bio)\b)"#,
        #"(\bclick\s+(?:on\s+)?(?:the\s+)?link\s+(?:down\s+)?below\b)"#
    ].joined(separator: "|")

    // Domains are retained as boundary/audit evidence after a candidate is
    // armed; they never seed or qualify a block by themselves.
    private static let urlPattern = [
        #"(\b(?:[a-z0-9][a-z0-9-]*\.)+(?:com|org|net|ai|io|app|co|pro|bio)\b)"#,
        #"(\bdot\s+(?:com|org|net|ai|io|app|co|pro|bio)\b)"#,
        #"(\b(?:d\s*com|dotcom)\b)"#
    ].joined(separator: "|")

    private static let vetoPattern = [
        #"(\b(?:would|could|might|may)\s+(?:be\s+)?sponsored\s+by\b)"#,
        #"(\bif\b[^.?!]{0,80}\bsponsored\s+by\b)"#,
        #"(\b(?:do\s+not|don'?t|does\s+not|doesn'?t|never)\b[^.?!]{0,70}\b(?:sponsor|sponsorships?)\b)"#,
        #"(\bsponsored\s+(?:tweet|post|content)\b)"#,
        #"(\bteams?\b[^.?!]{0,50}\bsponsored\s+by\b)"#,
        #"(\bpaid\s+by\s+(?:consumers|customers|families|patients|people|taxpayers|the\s+public)\b)"#
    ].joined(separator: "|")

    private static let selfPromoPattern = [
        #"(\bpatreon\b)"#,
        #"(\bfan\s+club\b)"#,
        #"(\bchannel\s+members?\b)"#,
        #"(\b(?:our|my|the\s+show'?s)\s+(?:merch|store|newsletter|membership)\b)"#,
        #"(\b(?:support|fund)\s+(?:us|me|our|my|this\s+(?:show|channel|work))\b)"#,
        #"(\b(?:tour|live\s+show|tickets?)\b)"#
    ].joined(separator: "|")

    // Phrase-level patterns only. Single brand names, "app", "bank", and
    // "business" are frequent editorial words and are intentionally not
    // evidence.
    private static let commercialPattern = [
        #"(\b(?:new\s+fall\s+arrivals|save\s+big|limited\s+availability)\b)"#,
        #"(\bget\s+home\s+internet\b)"#,
        #"(\b(?:your\s+home|wireless|home)\s+internet\b)"#,
        #"(\b(?:wifi|wi-?fi)\s+(?:coverage|service|reaches)\b)"#,
        #"(\bnew\s+wireless\s+plan\b)"#,
        #"(\b(?:extended\s+)?wi-?fi\s+covered\s+service\b)"#,
        #"(\bcover\s+your\s+whole\s+house\b)"#,
        #"(\b(?:live\s+without\s+limits|free\s+yourself\s+from|sponsored\s+jobs)\b)"#,
        #"(\b(?:built\s+for\s+your\s+business|run\s+your\s+business\s+smarter)\b)"#,
        #"(\b(?:licensed\s+provider|delivered\s+right\s+to\s+your\s+door|no\s+insurance\s+necessary)\b)"#,
        #"(\b(?:same\s+day\s+coverage|application\s+times\s+and\s+rates\s+may\s+vary)\b)"#,
        #"(\bsave\s+you\s+hundreds\s+on\s+car\s+insurance\b)"#,
        #"(\bget\s+your\s+llc\s+filed\b)"#,
        #"(\b(?:top\s+rated\s+pro|compare\s+prices|hire\s+top\s+rated)\b)"#,
        #"((?:a|an)\s+incredible\s+\w+\s+solution\b)"#,
        #"(\binnovative\s+minds?\s+at\b)"#,
        #"(\bthis\s+is\s+the\s+love\s+story\s+of\s+real\s+\w+\s+couple\b)"#,
        #"(\bwho\s+knew\s+\w+(?:\s+\w+)?\s+could\s+help\b)"#,
        #"(\bmore\s+than\s+\d[\d,]*\s+\w+\s+are\s+made\s+using\b)"#,
        #"(\bkids\s+really\s+love\s+that\s+playhouse\b)"#,
        #"(\byour\s+(?:wi-?fi|wifi)\s+reaches\b)"#,
        #"(\bflex\s+alert\b|pre-?cooling\s+before\b|\bthe\s+power\s+is\s+ours\b)"#,
        #"(\bso\s+good(?:,?\s+so\s+good){2,}\b)"#
    ].joined(separator: "|")

    private static let weakOfferPattern =
        #"^(?:promo\s+code|use\s+code|free\s+shipping)$"#
    private static let weakCommercialPattern =
        #"(?:\bhome\s+internet\b|\bso\s+good\b|\bincredible\b.+\bsolution\b)"#

    private static let explicitOpener = try! NSRegularExpression(
        pattern: explicitOpenerPattern, options: [.caseInsensitive])
    private static let weakOpener = try! NSRegularExpression(
        pattern: weakOpenerPattern, options: [.caseInsensitive])
    private static let cta = try! NSRegularExpression(
        pattern: ctaPattern, options: [.caseInsensitive])
    private static let actionCTA = try! NSRegularExpression(
        pattern: actionCTAPattern, options: [.caseInsensitive])
    private static let url = try! NSRegularExpression(
        pattern: urlPattern, options: [.caseInsensitive])
    private static let veto = try! NSRegularExpression(
        pattern: vetoPattern, options: [.caseInsensitive])
    private static let selfPromo = try! NSRegularExpression(
        pattern: selfPromoPattern, options: [.caseInsensitive])
    private static let commercial = try! NSRegularExpression(
        pattern: commercialPattern, options: [.caseInsensitive])
    private static let weakOffer = try! NSRegularExpression(
        pattern: weakOfferPattern, options: [.caseInsensitive])
    private static let weakCommercial = try! NSRegularExpression(
        pattern: weakCommercialPattern, options: [.caseInsensitive])

    private static let whitespace = try! NSRegularExpression(pattern: #"\s+"#)
    private static let forwardSlash = try! NSRegularExpression(
        pattern: #"\bforward\s+slash\b"#, options: [.caseInsensitive])
    private static let dotcom = try! NSRegularExpression(
        pattern: #"\bdotcom\b"#, options: [.caseInsensitive])
    private static let dcom = try! NSRegularExpression(
        pattern: #"\bdcom\b"#, options: [.caseInsensitive])

    // Numeric defaults remain compatible with the canonical detector.
    public static let lookahead = 16
    public static let mergeGap = 3
    public static let minSec = 8.0

    // MARK: - Normalisation

    public static func normalize(_ text: String) -> String {
        var value = text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{60}", with: "'")
            .replacingOccurrences(of: "&", with: " and ")
        value = replaceAll(forwardSlash, in: value, with: " slash ")
        value = replaceAll(dotcom, in: value, with: "dot com")
        value = replaceAll(dcom, in: value, with: "d com")
        value = replaceAll(whitespace, in: value, with: " ")
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaceAll(_ regex: NSRegularExpression, in string: String,
                                   with replacement: String) -> String {
        regex.stringByReplacingMatches(
            in: string, range: fullRange(string), withTemplate: replacement)
    }

    private static func fullRange(_ text: String) -> NSRange {
        NSRange(location: 0, length: (text as NSString).length)
    }

    private static func hits(_ regex: NSRegularExpression, _ text: String) -> [String] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
    }

    private static func hasMatch(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: fullRange(text)) != nil
    }

    private static func folded(_ text: String) -> String {
        text.lowercased()
    }

    /// Reports sponsorship language before the lexical detector's veto layer
    /// suppresses counterfactual or negative examples. The rule engine needs
    /// this raw view to explain why "would be sponsored by" was rejected.
    public static func containsOpenerLanguage(_ text: String) -> Bool {
        let value = normalize(text)
        return hasMatch(explicitOpener, value) || hasMatch(weakOpener, value)
    }

    // MARK: - Evidence

    public struct Signal: Equatable, Sendable {
        public var score: Int
        public var opener: Bool
        public var explicitOpener: Bool
        public var openers: [String]
        public var ctas: [String]
        public var actionCtas: [String]
        public var urls: [String]
        public var commercial: [String]
        public var metadata: [String]
        public var anchor: Bool
        public var hard: Bool
        fileprivate var baseExplicitOpeners: [String]
        fileprivate var baseOpeners: [String]

        /// `AdEngine` historically consumed per-line evidence without lexical
        /// look-ahead. Derive that view from the already-computed signal so
        /// sharing the regex pass remains behavior-preserving.
        public var withoutFollowingText: Signal {
            let followingCount = max(0, openers.count - baseOpeners.count)
            guard followingCount > 0 else { return self }
            var value = self
            value.score -= followingCount * 6
            value.opener = !baseOpeners.isEmpty
            value.explicitOpener = !baseExplicitOpeners.isEmpty
            value.openers = baseOpeners
            value.anchor = !baseOpeners.isEmpty || !ctas.isEmpty ||
                !commercial.isEmpty || !metadata.isEmpty
            value.hard = value.anchor || !actionCtas.isEmpty || !urls.isEmpty
            return value
        }
    }

    public static func evidence(_ text: String, metadataTerms: [String] = [],
                                followingText: String = "") -> Signal {
        evidence(text, metadataTerms: metadataTerms, followingText: followingText,
                 metadataRegexes: nil)
    }

    private static func evidence(_ text: String, metadataTerms: [String],
                                 followingText: String,
                                 metadataRegexes: [String: NSRegularExpression]?) -> Signal {
        let value = normalize(text)
        if hasMatch(veto, value) {
            return Signal(score: 0, opener: false, explicitOpener: false,
                          openers: [], ctas: [], actionCtas: [], urls: [],
                          commercial: [], metadata: [], anchor: false, hard: false,
                          baseExplicitOpeners: [], baseOpeners: [])
        }

        let baseExplicitOpeners = hits(explicitOpener, value)
        var explicitOpeners = baseExplicitOpeners
        if !followingText.isEmpty {
            let following = normalize(followingText)
            let joined = "\(value) \(following)".trimmingCharacters(
                in: .whitespacesAndNewlines)
            if !hasMatch(veto, joined) {
                let currentHits = Set(explicitOpeners.map(folded))
                let followingHits = Set(hits(explicitOpener, following).map(folded))
                for hit in hits(explicitOpener, joined) {
                    let foldedHit = folded(hit)
                    if !currentHits.contains(foldedHit) &&
                        !followingHits.contains(foldedHit) {
                        explicitOpeners.append(hit)
                    }
                }
            }
        }

        let weakOpeners = hits(weakOpener, value)
        let openers = explicitOpeners + weakOpeners
        let baseOpeners = baseExplicitOpeners + weakOpeners
        var ctas = hits(cta, value)
        var actionCtas = hits(actionCTA, value)
        var urls = hits(url, value)
        var commercials = hits(commercial, value)

        if hasMatch(selfPromo, value) {
            // Creator subscriptions, merch, tours, and donation links are
            // useful product features but are not paid third-party spots.
            ctas = []
            actionCtas = []
            urls = []
            commercials = []
        }

        var metadata = [String]()
        for term in metadataTerms {
            let normalized = normalize(term)
            guard normalized.count >= 3 else { continue }
            let termRegex: NSRegularExpression
            if let compiled = metadataRegexes?[normalized] {
                termRegex = compiled
            } else {
                let escaped = NSRegularExpression.escapedPattern(for: normalized)
                guard let compiled = try? NSRegularExpression(
                    pattern: "\\b\(escaped)\\b", options: [.caseInsensitive]) else {
                    continue
                }
                termRegex = compiled
            }
            if hasMatch(termRegex, value) {
                metadata.append(normalized)
            }
        }

        let score = explicitOpeners.count * 6 + weakOpeners.count * 4 +
            ctas.count * 3 + actionCtas.count * 2 +
            commercials.count * 2 + metadata.count * 2
        let anchor = !(openers.isEmpty && ctas.isEmpty &&
                        commercials.isEmpty && metadata.isEmpty)
        return Signal(score: score,
                      opener: !openers.isEmpty,
                      explicitOpener: !explicitOpeners.isEmpty,
                      openers: openers,
                      ctas: ctas,
                      actionCtas: actionCtas,
                      urls: urls,
                      commercial: commercials,
                      metadata: metadata,
                      anchor: anchor,
                      // Bare URLs may extend an armed candidate, but cannot
                      // seed or qualify one by themselves.
                      hard: anchor || !actionCtas.isEmpty || !urls.isEmpty,
                      baseExplicitOpeners: baseExplicitOpeners,
                      baseOpeners: baseOpeners)
    }

    // MARK: - Detection

    public struct Block: Equatable, Sendable {
        public var startLine: Int
        public var endLine: Int
        public var startSec: Double
        public var endSec: Double
        public var openerHits: Int
        public var ctaHits: Int
        public var commercialHits: Int
        public var evidence: [String]

        public init(startLine: Int, endLine: Int, startSec: Double, endSec: Double,
                    openerHits: Int, ctaHits: Int, commercialHits: Int,
                    evidence: [String]) {
            self.startLine = startLine
            self.endLine = endLine
            self.startSec = startSec
            self.endSec = endSec
            self.openerHits = openerHits
            self.ctaHits = ctaHits
            self.commercialHits = commercialHits
            self.evidence = evidence
        }
    }

    private static func hasNearbyEvidence(_ signals: [Signal], _ times: [Double],
                                          _ index: Int, radius: Double = 60.0) -> Bool {
        let lo = lowerBound(times, times[index] - radius)
        let hi = upperBound(times, times[index] + radius)
        for i in lo..<hi where i != index && signals[i].hard {
            return true
        }
        return false
    }

    private static func lowerBound(_ values: [Double], _ value: Double) -> Int {
        var lo = 0
        var hi = values.count
        while lo < hi {
            let middle = (lo + hi) / 2
            if values[middle] < value {
                lo = middle + 1
            } else {
                hi = middle
            }
        }
        return lo
    }

    private static func upperBound(_ values: [Double], _ value: Double) -> Int {
        var lo = 0
        var hi = values.count
        while lo < hi {
            let middle = (lo + hi) / 2
            if values[middle] <= value {
                lo = middle + 1
            } else {
                hi = middle
            }
        }
        return lo
    }

    private static func mayGrow(_ signals: [Signal], _ times: [Double],
                                from source: Int, to target: Int) -> Bool {
        let lineGap = abs(target - source)
        let timeGap = abs(times[target] - times[source])
        if signals[target].anchor {
            return true
        }
        return signals[source].anchor && signals[target].hard &&
            lineGap <= 16 && timeGap <= 45.0
    }

    private static func grow(seed: Int, count: Int, signals: [Signal],
                             times: [Double], lookahead: Int) -> (Int, Int) {
        var start = seed
        var end = seed
        var index = seed
        while index > 0 {
            let lower = max(0, index - lookahead)
            let prior = (lower..<index).filter {
                mayGrow(signals, times, from: index, to: $0)
            }
            guard let nearest = prior.max() else { break }
            start = nearest
            index = start
        }

        index = seed
        while index < count - 1 {
            let following = ((index + 1)..<min(count, index + lookahead + 1))
                .filter { mayGrow(signals, times, from: index, to: $0) }
            guard let furthest = following.max() else { break }
            end = furthest
            index = end
        }
        return (start, end)
    }

    private static func edgeSeeds(_ segments: [TranscriptSegment],
                                  _ signals: [Signal], _ times: [Double]) -> [Int] {
        guard !segments.isEmpty else { return [] }
        var seeds = [Int]()
        let early = segments.indices.filter {
            segments[$0].start <= 60.0 && signals[$0].anchor
        }
        if let first = early.first,
           signals[first].opener || hasNearbyEvidence(signals, times, first) {
            // Preserve a genuine pre-roll boundary only when corroboration
            // begins in the first ten seconds. Later insertions must not eat
            // the intro.
            seeds.append(segments[first].start <= 10.0 ? 0 : first)
        }

        let finish = segments[segments.count - 1].end
        let late = segments.indices.filter {
            segments[$0].end >= finish - 120.0 && signals[$0].anchor
        }
        if let last = late.last, let firstLate = late.first,
           signals[last].opener ||
            hasNearbyEvidence(signals, times, last, radius: 90.0) {
            seeds.append(firstLate)
        }
        return seeds
    }

    public static func detect(_ segments: [TranscriptSegment],
                              lookahead: Int = lookahead,
                              mergeGap: Int = mergeGap,
                              minSec: Double = minSec,
                              metadataTerms: [String] = []) -> [Block] {
        guard !segments.isEmpty else { return [] }
        let signals = signals(for: segments, metadataTerms: metadataTerms)
        return detect(segments, signals: signals, lookahead: lookahead,
                      mergeGap: mergeGap, minSec: minSec)
    }

    /// Computes the expensive regex evidence once so the lexical detector and
    /// policy engine can consume the exact same immutable values.
    public static func signals(for segments: [TranscriptSegment],
                               metadataTerms: [String] = []) -> [Signal] {
        var metadataRegexes: [String: NSRegularExpression] = [:]
        for term in metadataTerms {
            let normalized = normalize(term)
            guard normalized.count >= 3,
                  metadataRegexes[normalized] == nil else { continue }
            let escaped = NSRegularExpression.escapedPattern(for: normalized)
            guard let regex = try? NSRegularExpression(
                pattern: "\\b\(escaped)\\b", options: [.caseInsensitive]) else {
                continue
            }
            metadataRegexes[normalized] = regex
        }
        return segments.indices.map { index in
            evidence(segments[index].text,
                     metadataTerms: metadataTerms,
                     followingText: index + 1 < segments.count
                        ? segments[index + 1].text : "",
                     metadataRegexes: metadataRegexes)
        }
    }

    public static func detect(_ segments: [TranscriptSegment],
                              signals: [Signal],
                              lookahead: Int = lookahead,
                              mergeGap: Int = mergeGap,
                              minSec: Double = minSec) -> [Block] {
        guard !segments.isEmpty else { return [] }
        guard signals.count == segments.count else {
            NSLog(
                "ListenArc: lexical signal count mismatch (%d signals for %d transcript rows); recomputing",
                signals.count, segments.count)
            return detect(segments, lookahead: lookahead,
                          mergeGap: mergeGap, minSec: minSec)
        }
        let times = segments.map(\.start)

        var seeds = signals.indices.filter { signals[$0].explicitOpener }
        for index in signals.indices {
            let signal = signals[index]
            if signal.explicitOpener || !signal.hard { continue }
            // Weak generic sponsor language must have a pitch/action nearby.
            // Strong CTA/commercial clusters can still recover openerless
            // inserted spots.
            let nearby = hasNearbyEvidence(signals, times, index)
            if signal.opener && nearby &&
                (!signal.ctas.isEmpty || !signal.commercial.isEmpty ||
                 !signal.metadata.isEmpty) {
                seeds.append(index)
            } else if !signal.opener && nearby &&
                        (!signal.ctas.isEmpty || !signal.commercial.isEmpty ||
                         !signal.metadata.isEmpty) {
                seeds.append(index)
            }
        }
        seeds.append(contentsOf: edgeSeeds(segments, signals, times))

        let blocks = Set(seeds).sorted().map {
            grow(seed: $0, count: segments.count, signals: signals,
                 times: times, lookahead: lookahead)
        }
        var merged = [[Int]]()
        for block in blocks.sorted(by: {
            $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0
        }) {
            if var last = merged.last, block.0 - last[1] <= mergeGap {
                last[1] = max(last[1], block.1)
                merged[merged.count - 1] = last
            } else {
                merged.append([block.0, block.1])
            }
        }

        var output = [Block]()
        for pair in merged {
            let start = pair[0]
            let end = pair[1]
            let startSec = segments[start].start
            let endSec = segments[end].end
            let blockSignals = Array(signals[start...end])
            let openerHits = blockSignals.filter(\.opener).count
            let explicitOpenerHits = blockSignals.filter(\.explicitOpener).count
            let offerPhrases = Set(blockSignals.flatMap(\.ctas).map(folded))
            let actionPhrases = Set(blockSignals.flatMap(\.actionCtas).map(folded))
            let commercialPhrases = Set(
                blockSignals.flatMap(\.commercial).map(folded))
            let strongOfferHits = offerPhrases.filter {
                !hasMatch(weakOffer, $0)
            }.count
            let strongCommercialHits = commercialPhrases.filter {
                !hasMatch(weakCommercial, $0)
            }.count
            let ctaHits = blockSignals.reduce(0) {
                $0 + $1.ctas.count + $1.actionCtas.count
            }
            let commercialHits = commercialPhrases.count
            let weakOpenerHits = openerHits - explicitOpenerHits
            let strong = explicitOpenerHits > 0 ||
                (weakOpenerHits > 0 &&
                 offerPhrases.count + commercialHits > 0) ||
                (offerPhrases.count >= 2 && strongOfferHits >= 1) ||
                (commercialHits >= 2 && strongCommercialHits >= 1) ||
                (offerPhrases.count >= 1 && commercialHits >= 1) ||
                (offerPhrases.count >= 1 && actionPhrases.count >= 1) ||
                (actionPhrases.count >= 1 && commercialHits >= 2)
            if !strong { continue }
            if endSec - startSec < minSec { continue }

            var phrases = [String]()
            for signal in blockSignals {
                phrases += signal.openers + signal.ctas + signal.actionCtas +
                    signal.urls + signal.commercial
            }
            output.append(Block(
                startLine: start,
                endLine: end,
                startSec: round2(startSec),
                endSec: round2(endSec),
                openerHits: openerHits,
                ctaHits: ctaHits,
                commercialHits: commercialHits,
                evidence: Array(phrases.prefix(24))))
        }
        return output
    }

    private static func round2(_ value: Double) -> Double {
        floor(value * 100.0 + 0.5) / 100.0
    }
}
