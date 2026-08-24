import Foundation

/// Oracle self-test for the chunking + stitching pipeline.
///
/// The model is not the only thing that can lose an ad boundary — the chunker and
/// stitcher can too. This replaces the model with a perfect oracle that reports
/// exactly the ground-truth ad lines *that are visible inside each chunk*, then
/// runs those reports through the real Stitcher. If the reconstructed spans do not
/// equal ground truth, the harness itself is broken and no model result from it
/// could be trusted.
///
/// This isolates "is our chunking correct" from "is the model any good", which
/// matters here because the model is unavailable on this host.
enum SelfTest {
    struct GTAd: Codable {
        let startSec: Double, endSec: Double
        let startLine: Int, endLine: Int
        let category: String
    }
    struct GTEpisode: Codable {
        let slug: String, audioDurationSec: Double
        let ads: [GTAd]
    }
    struct GTFile: Codable { let episodes: [GTEpisode] }

    struct Report: Codable {
        let slug: String
        let chunkCount: Int
        let groundTruthAds: Int
        let reconstructedAds: Int
        let exactLineMatches: Int
        let maxStartErrorSec: Double
        let maxEndErrorSec: Double
        let spansSplitAcrossChunks: Int
        let violations: [Violation]
        let passed: Bool
        let detail: [String]
    }

    static func run(slug: String, segments: [TranscriptSegment], chunks: [Chunk],
                    gtPath: String) throws -> Report {
        let gt = try JSONDecoder().decode(GTFile.self, from: Data(contentsOf: URL(fileURLWithPath: gtPath)))
        guard let ep = gt.episodes.first(where: { $0.slug == slug }) else {
            throw NSError(domain: "SelfTest", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no ground truth for \(slug)"])
        }

        var violations: [Violation] = []
        var reported: [AdSpan] = []
        var splitCount = 0

        for chunk in chunks {
            let visibleLo = chunk.contextStartIdx
            let visibleHi = chunk.bodyEndIdx
            for ad in ep.ads {
                // What an ideal model would see and report for THIS chunk: the
                // intersection of the real ad with the lines it was shown.
                let lo = max(ad.startLine, visibleLo)
                let hi = min(ad.endLine, visibleHi)
                guard lo <= hi else { continue }
                if lo > ad.startLine || hi < ad.endLine { splitCount += 1 }
                guard let (s, e) = Stitcher.resolve(startLine: lo, endLine: hi, chunk: chunk,
                                                    segments: segments, violations: &violations)
                else { continue }
                reported.append(AdSpan(startLine: s, endLine: e,
                                       startSec: segments[s].start, endSec: segments[e].end,
                                       category: ad.category, advertiser: "oracle",
                                       confidence: 100, sourceChunks: [chunk.id],
                                       text: ""))
            }
        }

        let merged = Stitcher.mergeAds(reported, segments: segments)
        var exact = 0
        var maxStartErr = 0.0, maxEndErr = 0.0
        var detail: [String] = []
        for ad in ep.ads {
            // Best matching reconstructed span by line overlap.
            let best = merged.max { a, b in
                overlap(a, ad) < overlap(b, ad)
            }
            guard let m = best, overlap(m, ad) > 0 else {
                detail.append("MISSING ad L\(ad.startLine)-L\(ad.endLine)")
                continue
            }
            if m.startLine == ad.startLine && m.endLine == ad.endLine { exact += 1 }
            let se = abs(m.startSec - ad.startSec), ee = abs(m.endSec - ad.endSec)
            maxStartErr = max(maxStartErr, se); maxEndErr = max(maxEndErr, ee)
            detail.append(String(format: "ad L%d-L%d -> L%d-L%d  startErr=%.2fs endErr=%.2fs",
                                 ad.startLine, ad.endLine, m.startLine, m.endLine, se, ee))
        }
        // "entirelyInContext" is expected, not an error: it is the stitcher
        // correctly discarding a span the previous chunk already reported.
        let realViolations = violations.filter { $0.kind != "entirelyInContext" }
        // Tolerance is one segment boundary (timestamps come from segment edges).
        let passed = exact == ep.ads.count && merged.count == ep.ads.count
            && maxStartErr < 0.05 && maxEndErr < 0.05 && realViolations.isEmpty
        return Report(slug: slug, chunkCount: chunks.count, groundTruthAds: ep.ads.count,
                      reconstructedAds: merged.count, exactLineMatches: exact,
                      maxStartErrorSec: maxStartErr, maxEndErrorSec: maxEndErr,
                      spansSplitAcrossChunks: splitCount, violations: violations,
                      passed: passed, detail: detail)
    }

    private static func overlap(_ a: AdSpan, _ b: GTAd) -> Int {
        max(0, min(a.endLine, b.endLine) - max(a.startLine, b.startLine) + 1)
    }
}
