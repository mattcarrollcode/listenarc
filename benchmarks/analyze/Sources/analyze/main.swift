import Foundation
import FoundationModels

// ============================================================================
// analyze — SystemLanguageModel benchmark harness for chapters + ad detection.
// Everything here is @available(iOS 26.0); no Mac-only affordance is used.
// ============================================================================

func log(_ s: String) {
    print("[\(ISO8601DateFormatter().string(from: Date()))] \(s)"); fflush(stdout)
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
    func set() { lock.lock(); v = true; lock.unlock() }
}

// ---------------------------------------------------------------- args
var transcriptPath: String?
var slug: String?
var outDir = "data/analysis"
var mode = "separate"          // separate | combined | both
var bodyBudget = 3500   // calibrated: see ASSESSMENT.md "Chunk sizing"
var overlapChars = 1200
var dryRun = false
var emitPrompts = false
var forceRestart = false
var selfTestGT: String? = nil

var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    switch a {
    case "--transcript": transcriptPath = it.next()
    case "--slug": slug = it.next()
    case "--out": outDir = it.next() ?? outDir
    case "--mode": mode = it.next() ?? mode
    case "--body-budget": bodyBudget = Int(it.next() ?? "") ?? bodyBudget
    case "--overlap": overlapChars = Int(it.next() ?? "") ?? overlapChars
    case "--dry-run": dryRun = true
    case "--emit-prompts": emitPrompts = true
    case "--force": forceRestart = true
    case "--selftest": selfTestGT = it.next()
    default: log("unknown arg \(a)")
    }
}
guard let transcriptPath, let slug else {
    log("usage: analyze --transcript <json> --slug <name> [--out dir] [--mode separate|combined|both] [--dry-run] [--emit-prompts]")
    exit(2)
}

let outURL = URL(fileURLWithPath: outDir, isDirectory: true)
try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]

// ---------------------------------------------------------------- load
let tf = try JSONDecoder().decode(TranscriptFile.self, from: Data(contentsOf: URL(fileURLWithPath: transcriptPath)))
let segments = tf.segments
log("\(slug): \(segments.count) segments, \(String(format: "%.1f", tf.audioDurationSec))s audio")

let chunker = Chunker(bodyCharBudget: bodyBudget, overlapChars: overlapChars)
let chunks = chunker.plan(segments)
log("chunk plan: \(chunks.count) chunks, budget=\(bodyBudget) chars body / \(overlapChars) chars overlap")
let estTok = chunks.map(\.estimatedPromptTokens)
log("  estimated prompt tokens: min=\(estTok.min() ?? 0) max=\(estTok.max() ?? 0) mean=\(estTok.reduce(0,+)/max(1,estTok.count))")

// The chunk plan and the exact prompts are written out unconditionally so the
// chunking strategy can be inspected and token-counted even when the model
// itself is unavailable.
struct ChunkPlanOut: Codable {
    let slug: String; let audioDurationSec: Double; let segmentCount: Int
    let bodyCharBudget: Int; let overlapChars: Int
    let contextWindowTokens: Int
    let chunks: [Chunk]
}
let model = SystemLanguageModel.default
let availabilityString: String
switch model.availability {
case .available: availabilityString = "available"
case .unavailable(let r): availabilityString = "unavailable(\(r))"
}
log("SystemLanguageModel.default.availability = \(availabilityString)")
log("SystemLanguageModel.default.contextSize = \(model.contextSize)")

try enc.encode(ChunkPlanOut(slug: slug, audioDurationSec: tf.audioDurationSec,
                            segmentCount: segments.count, bodyCharBudget: bodyBudget,
                            overlapChars: overlapChars, contextWindowTokens: model.contextSize,
                            chunks: chunks))
    .write(to: outURL.appendingPathComponent("\(slug).chunkplan.json"))

if emitPrompts {
    let dir = outURL.appendingPathComponent("prompts", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for c in chunks {
        let text = PromptRender.adsInstructions + "\n\n" + PromptRender.body(c, segments)
        try Data(text.utf8).write(to: dir.appendingPathComponent("\(slug).ads.\(c.id).txt"))
        let ctext = PromptRender.chaptersInstructions + "\n\n" + PromptRender.body(c, segments)
        try Data(ctext.utf8).write(to: dir.appendingPathComponent("\(slug).chapters.\(c.id).txt"))
        let combined = PromptRender.combinedInstructions + "\n\n" + PromptRender.body(c, segments)
        try Data(combined.utf8).write(to: dir.appendingPathComponent("\(slug).combined.\(c.id).txt"))
    }
    log("wrote \(chunks.count * 3) prompt files")
}

if let gtPath = selfTestGT {
    let rep = try SelfTest.run(slug: slug, segments: segments, chunks: chunks, gtPath: gtPath)
    try enc.encode(rep).write(to: outURL.appendingPathComponent("\(slug).selftest.json"))
    for d in rep.detail { log("  " + d) }
    log(String(format: "SELFTEST %@: %@ — %d/%d ads reconstructed exactly, %d spans split across chunks, maxStartErr=%.3fs maxEndErr=%.3fs, %d violations",
               slug, rep.passed ? "PASS" : "FAIL", rep.exactLineMatches, rep.groundTruthAds,
               rep.spansSplitAcrossChunks, rep.maxStartErrorSec, rep.maxEndErrorSec, rep.violations.count))
    exit(rep.passed ? 0 : 1)
}

if dryRun {
    log("dry-run: chunk plan written, no model calls made")
    exit(0)
}

// ---------------------------------------------------------------- availability gate
guard case .available = model.availability else {
    log("BLOCKED: SystemLanguageModel is \(availabilityString).")
    log("  Chapters and ad detection cannot be measured on this machine.")
    struct Blocked: Codable {
        let slug: String; let availability: String; let contextSize: Int
        let chunkCount: Int; let note: String
    }
    try enc.encode(Blocked(slug: slug, availability: availabilityString,
                           contextSize: model.contextSize, chunkCount: chunks.count,
                           note: "Apple Intelligence is not enabled on the benchmark host; no generation was attempted."))
        .write(to: outURL.appendingPathComponent("\(slug).blocked.json"))
    exit(64)
}

// ---------------------------------------------------------------- checkpointing
struct ChunkResult: Codable {
    var chunkId: Int
    var pass: String            // "ads" | "chapters" | "combined"
    var seconds: Double
    var ok: Bool
    var error: String?
    var ads: [AdSpan]
    var chapters: [Chapter]
}
let ckptURL = outURL.appendingPathComponent("\(slug).chunks.jsonl")
if forceRestart { try? FileManager.default.removeItem(at: ckptURL) }
if !FileManager.default.fileExists(atPath: ckptURL.path) {
    FileManager.default.createFile(atPath: ckptURL.path, contents: nil)
}
var done: Set<String> = []
var results: [ChunkResult] = []
if let s = try? String(contentsOf: ckptURL, encoding: .utf8) {
    for line in s.split(separator: "\n") {
        if let r = try? JSONDecoder().decode(ChunkResult.self, from: Data(line.utf8)) {
            results.append(r); done.insert("\(r.pass)#\(r.chunkId)")
        }
    }
}
if !done.isEmpty { log("resuming: \(done.count) chunk-passes already done") }
let ckpt = try FileHandle(forWritingTo: ckptURL)
try ckpt.seekToEnd()

let stopFlag = Flag()
signal(SIGINT, SIG_IGN); signal(SIGTERM, SIG_IGN)
let sq = DispatchQueue(label: "sig")
let s1 = DispatchSource.makeSignalSource(signal: SIGINT, queue: sq)
let s2 = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sq)
for s in [s1, s2] { s.setEventHandler { log("signal — checkpointing and exiting"); stopFlag.set() }; s.resume() }

func record(_ r: ChunkResult) {
    results.append(r)
    if let d = try? JSONEncoder().encode(r) { ckpt.write(d); ckpt.write(Data("\n".utf8)) }
    try? ckpt.synchronize()
}

// ---------------------------------------------------------------- run
var violations: [Violation] = []
let sampler = ResourceSampler(); sampler.startSampling(every: 0.25)
let runStart = Date()

func adSpans(from r: AdsResult, chunk: Chunk) -> [AdSpan] {
    var out: [AdSpan] = []
    for a in r.ads {
        guard let (s, e) = Stitcher.resolve(startLine: a.startLine, endLine: a.endLine,
                                            chunk: chunk, segments: segments,
                                            violations: &violations) else { continue }
        out.append(AdSpan(startLine: s, endLine: e,
                          startSec: segments[s].start, endSec: segments[e].end,
                          category: a.category.rawValue, advertiser: a.advertiser,
                          confidence: a.confidence, sourceChunks: [chunk.id],
                          text: segments[s...e].map(\.text).joined(separator: " ")))
    }
    return out
}

func chapterList(from r: ChaptersResult, chunk: Chunk) -> [Chapter] {
    var out: [Chapter] = []
    for c in r.chapters {
        guard let (s, _) = Stitcher.resolve(startLine: c.startLine, endLine: c.startLine,
                                            chunk: chunk, segments: segments,
                                            violations: &violations) else { continue }
        out.append(Chapter(startLine: s, startSec: segments[s].start,
                           title: c.title, sourceChunk: chunk.id))
    }
    return out
}

let options = GenerationOptions(sampling: .greedy)

func runPass(_ pass: String) async {
    for chunk in chunks {
        if stopFlag.isSet { return }
        let key = "\(pass)#\(chunk.id)"
        if done.contains(key) { continue }
        // A fresh session per chunk: the context window is 4k, so carrying a
        // conversation across chunks would overflow it after a couple of calls.
        let t0 = Date()
        do {
            switch pass {
            case "ads":
                let sess = LanguageModelSession(model: model, instructions: PromptRender.adsInstructions)
                let r = try await sess.respond(to: PromptRender.body(chunk, segments),
                                               generating: AdsResult.self, options: options)
                record(ChunkResult(chunkId: chunk.id, pass: pass,
                                   seconds: Date().timeIntervalSince(t0), ok: true, error: nil,
                                   ads: adSpans(from: r.content, chunk: chunk), chapters: []))
            case "chapters":
                let sess = LanguageModelSession(model: model, instructions: PromptRender.chaptersInstructions)
                let r = try await sess.respond(to: PromptRender.body(chunk, segments),
                                               generating: ChaptersResult.self, options: options)
                record(ChunkResult(chunkId: chunk.id, pass: pass,
                                   seconds: Date().timeIntervalSince(t0), ok: true, error: nil,
                                   ads: [], chapters: chapterList(from: r.content, chunk: chunk)))
            default:
                let sess = LanguageModelSession(model: model, instructions: PromptRender.combinedInstructions)
                let r = try await sess.respond(to: PromptRender.body(chunk, segments),
                                               generating: CombinedResult.self, options: options)
                let ads = adSpans(from: AdsResult(ads: r.content.ads), chunk: chunk)
                let chs = chapterList(from: ChaptersResult(chapters: r.content.chapters), chunk: chunk)
                record(ChunkResult(chunkId: chunk.id, pass: pass,
                                   seconds: Date().timeIntervalSince(t0), ok: true, error: nil,
                                   ads: ads, chapters: chs))
            }
            let last = results.last!
            log(String(format: "  %@ chunk %d/%d  %.2fs  ads=%d chapters=%d",
                       pass, chunk.id + 1, chunks.count, last.seconds,
                       last.ads.count, last.chapters.count))
        } catch {
            log("  \(pass) chunk \(chunk.id) ERROR: \(error)")
            record(ChunkResult(chunkId: chunk.id, pass: pass,
                               seconds: Date().timeIntervalSince(t0), ok: false,
                               error: String(describing: error), ads: [], chapters: []))
        }
    }
}

var passes: [String] = []
switch mode {
case "separate": passes = ["ads", "chapters"]
case "combined": passes = ["combined"]
default: passes = ["ads", "chapters", "combined"]
}
for p in passes { await runPass(p) }

sampler.stop()
let wall = Date().timeIntervalSince(runStart)

// ---------------------------------------------------------------- stitch + emit
struct PassOutput: Codable {
    let pass: String
    let chunkCount: Int
    let okChunks: Int
    let failedChunks: Int
    let modelSeconds: Double
    let ads: [AdSpan]
    let chapters: [Chapter]
    let adSecondsTotal: Double
}
var passOutputs: [PassOutput] = []
for p in Set(results.map(\.pass)).sorted() {
    let rs = results.filter { $0.pass == p }
    let ads = Stitcher.mergeAds(rs.flatMap(\.ads), segments: segments)
    let chs = Stitcher.mergeChapters(rs.flatMap(\.chapters))
    passOutputs.append(PassOutput(pass: p, chunkCount: rs.count,
                                  okChunks: rs.filter(\.ok).count,
                                  failedChunks: rs.filter { !$0.ok }.count,
                                  modelSeconds: rs.reduce(0) { $0 + $1.seconds },
                                  ads: ads, chapters: chs,
                                  adSecondsTotal: ads.reduce(0) { $0 + ($1.endSec - $1.startSec) }))
}

struct AnalysisOut: Codable {
    let slug: String
    let audioDurationSec: Double
    let availability: String
    let contextSizeTokens: Int
    let chunkCount: Int
    let bodyCharBudget: Int
    let overlapChars: Int
    let wallClockSec: Double
    let peakPhysFootprintBytes: UInt64
    let thermalStatesObserved: [String]
    let passes: [PassOutput]
    let violations: [Violation]
}
let sum = sampler.summary
try enc.encode(AnalysisOut(slug: slug, audioDurationSec: tf.audioDurationSec,
                           availability: availabilityString, contextSizeTokens: model.contextSize,
                           chunkCount: chunks.count, bodyCharBudget: bodyBudget,
                           overlapChars: overlapChars, wallClockSec: wall,
                           peakPhysFootprintBytes: sum.peakPhys,
                           thermalStatesObserved: sum.thermalStates,
                           passes: passOutputs, violations: violations))
    .write(to: outURL.appendingPathComponent("\(slug).analysis.json"))

for p in passOutputs {
    log(String(format: "PASS %@: %d/%d chunks ok, %.1fs model time, %d ads (%.0fs), %d chapters",
               p.pass, p.okChunks, p.chunkCount, p.modelSeconds, p.ads.count,
               p.adSecondsTotal, p.chapters.count))
}
log("violations: \(violations.count)")
exit(stopFlag.isSet ? 130 : 0)
