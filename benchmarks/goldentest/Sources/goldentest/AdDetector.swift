import Foundation

/// Swift port of `benchmarks/scripts/lexical_detector.py` v2.
///
/// Ported literally: same patterns, same constants, same control flow, same
/// ordering. Do not "clean this up" — divergence from the Python is invisible
/// in the UI and silently destroys the measured precision. Improve it against
/// the score harness, then port the improvement back deliberately.
///
/// Measured (leave-one-show-out, benchmarks/ASSESSMENT2.MD):
///   precision 1.000 · content preservation 1.0000 · ad removal 0.9521
enum AdDetector {
    static let version = "lexical-v2"

    // MARK: - Patterns (verbatim from the Python, verbose mode flattened)

    private static let openerPattern = [
        #"(this\s+message\s+comes\s+from)"#,
        #"(support\s+for\s+(?:this|the|our)\b[^.?!]{0,90}?\bcome?s?\s+from)"#,
        #"((?:this|the)\s+(?:episode|show|podcast)\s+is\s+(?:sponsored\s+by|brought\s+to\s+you\s+by))"#,
        #"(\b(?:is\s+)?sponsored\s+by\b)"#,
        #"(brought\s+to\s+you\s+by\b)"#,
        #"(paid\s+(?:for\s+)?by\b)"#,
        #"(presented?\s+by\b)"#,
        #"(\b[\w.-]+\s+presents\b)"#
    ].joined(separator: "|")

    private static let ctaPattern = [
        #"(\b[a-z0-9\-]+\s*\.\s*(?:com|org|net|ai|io)\b)"#,
        #"(\bdot\s*(?:com|org|net|ai|io)\b)"#,
        #"(\b\w+\.(?:com|org|net|ai|io)\b)"#,
        #"(\b(?:d\s*com|dotcom)\b)"#,
        #"(\b(?:forward\s+)?slash\s+\w+)"#,
        #"(terms\s+(?:and\s+conditions\s+)?apply)"#,
        #"(restrictions\s+(?:and\s+exclusions\s+)?apply)"#,
        #"(promo\s+code|use\s+code\b)"#,
        #"(\d+\s*%\s*off|\bpercent\s+off\b|up\s+to\s+\d+\s*%\s+off)"#,
        #"(free\s+(?:trial|audiobook|quote))"#,
        #"(download\s+(?:the\s+)?app\b)"#,
        #"(listen\s+(?:to|at)\s+(?:the\s+)?(?:free\s+)?(?:audiobook|podcast|show)\b)"#,
        #"(find\s+more\s+on\b)"#,
        #"(taxes\s+and\s+fees\s+extra)"#,
        #"(see\s+\w+\s*\.?\s*(?:com|org)\s+for\s+details)"#,
        #"(\b(?:visit|go\s+to)\s+\w+\s*\.?\s*(?:com|org|net|ai|io))"#,
        #"(learn\s+more\s+at\b|find\s+out\s+more\s+at\b)"#,
        #"(get\s+started\s+at\b|start\s+your\s+free\s+trial\b)"#,
        #"(sign\s+up\s+(?:today|now|at)\b)"#,
        #"(\bfor\s+full\s+details\b)"#,
        #"(available\s+on\s+plus\s+and\s+pro\s+plans)"#
    ].joined(separator: "|")

    private static let commercialPattern = [
        #"(\b(?:new\s+fall\s+arrivals|save\s+big|limited\s+availability)\b)"#,
        #"(\bget\s+(?:home\s+)?internet\b)"#,
        #"(\b(?:your\s+home|wireless|home)\s+internet\b)"#,
        #"(\b(?:wifi|wi-?fi)\s+(?:coverage|service|reaches)\b)"#,
        #"(\bnew\s+wireless\s+plan\b)"#,
        #"(\b(?:extended\s+)?wi-?fi\s+covered\s+service\b)"#,
        #"(\bcover\s+your\s+whole\s+house\b)"#,
        #"(\b(?:live\s+without\s+limits|free\s+yourself\s+from|sponsored\s+jobs)\b)"#,
        #"(\b(?:built\s+for\s+your\s+business|run\s+your\s+business\s+smarter)\b)"#,
        #"(\b(?:licensed\s+provider|delivered\s+right\s+to\s+your\s+door|no\s+insurance\s+necessary)\b)"#,
        #"(\b(?:same\s+day\s+coverage|application\s+times\s+and\s+rates\s+may\s+vary)\b)"#,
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

    private static let opener = try! NSRegularExpression(
        pattern: openerPattern, options: [.caseInsensitive])
    private static let cta = try! NSRegularExpression(
        pattern: ctaPattern, options: [.caseInsensitive])
    private static let commercial = try! NSRegularExpression(
        pattern: commercialPattern, options: [.caseInsensitive])

    private static let whitespace = try! NSRegularExpression(pattern: #"\s+"#)
    private static let forwardSlash = try! NSRegularExpression(
        pattern: #"\bforward\s+slash\b"#, options: [.caseInsensitive])
    private static let dotcom = try! NSRegularExpression(
        pattern: #"\bdotcom\b"#, options: [.caseInsensitive])
    private static let dcom = try! NSRegularExpression(
        pattern: #"\bdcom\b"#, options: [.caseInsensitive])

    // Python defaults.
    static let lookahead = 16
    static let mergeGap = 3
    static let minSec = 8.0

    // MARK: - Normalisation

    static func normalize(_ text: String) -> String {
        var value = text.lowercased()
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "`", with: "'")
            .replacingOccurrences(of: "&", with: " and ")
        value = replaceAll(forwardSlash, in: value, with: " slash ")
        value = replaceAll(dotcom, in: value, with: "dot com")
        value = replaceAll(dcom, in: value, with: "d com")
        value = replaceAll(whitespace, in: value, with: " ")
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaceAll(_ re: NSRegularExpression, in s: String,
                                   with t: String) -> String {
        re.stringByReplacingMatches(
            in: s, range: NSRange(s.startIndex..., in: s), withTemplate: t)
    }

    private static func hits(_ re: NSRegularExpression, _ text: String) -> [String] {
        let ns = text as NSString
        return re.matches(in: text, range: NSRange(location: 0, length: ns.length))
            .map { ns.substring(with: $0.range) }
    }

    // MARK: - Evidence

    struct Signal {
        var score: Int
        var opener: Bool
        var openers: [String]
        var ctas: [String]
        var commercial: [String]
        var hard: Bool
    }

    static func evidence(_ text: String) -> Signal {
        let value = normalize(text)
        let openers = hits(opener, value)
        let ctas = hits(cta, value)
        let commercials = hits(commercial, value)
        let score = openers.count * 5 + ctas.count * 3 + commercials.count * 2
        return Signal(score: score,
                      opener: !openers.isEmpty,
                      openers: openers,
                      ctas: ctas,
                      commercial: commercials,
                      hard: !(openers.isEmpty && ctas.isEmpty && commercials.isEmpty))
    }

    // MARK: - Detection

    struct Block {
        var startLine: Int
        var endLine: Int
        var startSec: Double
        var endSec: Double
        var openerHits: Int
        var ctaHits: Int
        var commercialHits: Int
        var evidence: [String]
    }

    private static func hasNearbyEvidence(_ signals: [Signal], _ times: [Double],
                                          _ index: Int, radius: Double = 60.0) -> Bool {
        let lo = lowerBound(times, times[index] - radius)
        let hi = upperBound(times, times[index] + radius)
        for i in lo..<hi where i != index && signals[i].hard { return true }
        return false
    }

    private static func lowerBound(_ a: [Double], _ v: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi { let m = (lo + hi) / 2; if a[m] < v { lo = m + 1 } else { hi = m } }
        return lo
    }
    private static func upperBound(_ a: [Double], _ v: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi { let m = (lo + hi) / 2; if a[m] <= v { lo = m + 1 } else { hi = m } }
        return lo
    }

    private static func grow(seed: Int, count: Int, signals: [Signal],
                             lookahead: Int) -> (Int, Int) {
        var start = seed, end = seed
        var j = seed
        while j > 0 {
            let prior = (max(0, j - lookahead)..<j).filter { signals[$0].hard }
            guard let m = prior.max() else { break }
            start = m; j = start
        }
        j = seed
        while j < count - 1 {
            let following = ((j + 1)..<min(count, j + lookahead + 1))
                .filter { signals[$0].hard }
            guard let m = following.max() else { break }
            end = m; j = end
        }
        return (start, end)
    }

    private static func edgeSeeds(_ segments: [TranscriptSegment],
                                  _ signals: [Signal], _ times: [Double]) -> [Int] {
        guard !segments.isEmpty else { return [] }
        var seeds: [Int] = []
        let early = segments.indices.filter { segments[$0].start <= 60.0 && signals[$0].hard }
        if let first = early.first,
           signals[first].opener || hasNearbyEvidence(signals, times, first) {
            seeds.append(0)
        }
        let finish = segments[segments.count - 1].end
        let late = segments.indices.filter { segments[$0].end >= finish - 120.0 && signals[$0].hard }
        if let last = late.last, let firstLate = late.first,
           signals[last].opener || hasNearbyEvidence(signals, times, last, radius: 90.0) {
            seeds.append(firstLate)
        }
        return seeds
    }

    static func detect(_ segments: [TranscriptSegment],
                       lookahead: Int = lookahead,
                       mergeGap: Int = mergeGap,
                       minSec: Double = minSec) -> [Block] {
        guard !segments.isEmpty else { return [] }
        let signals = segments.map { evidence($0.text) }
        let times = segments.map(\.start)

        var seeds = signals.indices.filter { signals[$0].opener }
        for i in signals.indices {
            let s = signals[i]
            if s.opener || !s.hard { continue }
            if hasNearbyEvidence(signals, times, i),
               !s.ctas.isEmpty || !s.commercial.isEmpty {
                seeds.append(i)
            }
        }
        seeds.append(contentsOf: edgeSeeds(segments, signals, times))

        let blocks = Set(seeds).sorted()
            .map { grow(seed: $0, count: segments.count, signals: signals,
                        lookahead: lookahead) }

        var merged: [[Int]] = []
        for block in blocks.sorted(by: { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }) {
            if var last = merged.last, block.0 - last[1] <= mergeGap {
                last[1] = max(last[1], block.1)
                merged[merged.count - 1] = last
            } else {
                merged.append([block.0, block.1])
            }
        }

        var output: [Block] = []
        for pair in merged {
            let (start, end) = (pair[0], pair[1])
            let startSec = segments[start].start
            let endSec = segments[end].end
            let blockSignals = Array(signals[start...end])
            let openerHits = blockSignals.filter(\.opener).count
            let ctaHits = blockSignals.reduce(0) { $0 + $1.ctas.count }
            let commercialHits = blockSignals.reduce(0) { $0 + $1.commercial.count }
            let edge = startSec <= 1.0 || endSec >= segments[segments.count - 1].end - 1.0
            let strong = openerHits > 0 || ctaHits >= 2 || commercialHits >= 2
            if !strong && !(edge && (ctaHits > 0 || commercialHits > 0)) { continue }
            if endSec - startSec < minSec && !(edge && strong) { continue }
            var phrases: [String] = []
            for s in blockSignals { phrases += s.openers + s.ctas + s.commercial }
            output.append(Block(startLine: start, endLine: end,
                                startSec: (startSec * 100).rounded() / 100,
                                endSec: (endSec * 100).rounded() / 100,
                                openerHits: openerHits, ctaHits: ctaHits,
                                commercialHits: commercialHits,
                                evidence: Array(phrases.prefix(24))))
        }
        return output
    }
}
