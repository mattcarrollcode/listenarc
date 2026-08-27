import Foundation

// Golden test: the Swift port of lexical_detector.py must produce identical
// blocks to the Python. A silent divergence would destroy the measured
// precision and be invisible in the UI.

struct TranscriptSegment: Codable, Sendable, Hashable {
    var start: Double
    var end: Double
    var text: String
}

struct Expected: Codable {
    var startLine: Int
    var endLine: Int
    var startSec: Double
    var endSec: Double
}

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1
               ? CommandLine.arguments[1]
               : FileManager.default.currentDirectoryPath)

// `expected.json` is hand-labelled product ground truth and is also consumed
// by the engine benchmark. Keep detector parity in its own versioned fixture
// so conservative boundary trimming cannot rewrite the truth set.
let expectedURL = root.appending(path: "lexical-v3-expected.json")
guard let expectedData = try? Data(contentsOf: expectedURL),
      let expected = try? JSONDecoder().decode([String: [Expected]].self,
                                               from: expectedData) else {
    print("FAIL: could not read \(expectedURL.path)")
    exit(2)
}

var failures = 0
var checked = 0

for slug in expected.keys.sorted() {
    let segURL = root.appending(path: "\(slug).segments.json")
    guard let data = try? Data(contentsOf: segURL),
          let segments = try? JSONDecoder().decode([TranscriptSegment].self, from: data)
    else {
        print("FAIL \(slug): missing segments")
        failures += 1
        continue
    }

    let got = AdDetector.detect(segments)
    let want = expected[slug]!
    checked += 1

    if got.count != want.count {
        print("FAIL \(slug): block count \(got.count) != \(want.count)")
        failures += 1
        continue
    }

    var mismatch = false
    for (g, w) in zip(got, want) {
        if g.startLine != w.startLine || g.endLine != w.endLine
            || abs(g.startSec - w.startSec) > 0.001
            || abs(g.endSec - w.endSec) > 0.001 {
            print("""
                FAIL \(slug): lines \(g.startLine)-\(g.endLine) \
                (\(g.startSec)-\(g.endSec)) != \
                \(w.startLine)-\(w.endLine) (\(w.startSec)-\(w.endSec))
                """)
            mismatch = true
        }
    }
    if mismatch { failures += 1; continue }

    let total = got.reduce(0.0) { $0 + ($1.endSec - $1.startSec) }
    print(String(format: "PASS %-18@ %d blocks, %.1fs of ads",
                 slug as NSString, got.count, total))
}

print("")
if failures == 0 {
    print("GOLDEN OK — Swift port matches Python on \(checked) transcripts")
    exit(0)
} else {
    print("GOLDEN FAILED — \(failures) of \(checked) transcripts diverge")
    exit(1)
}
