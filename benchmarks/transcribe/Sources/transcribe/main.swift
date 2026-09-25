import Foundation
import AVFoundation
import CoreMedia
import Speech

// ============================================================================
// transcribe — SpeechAnalyzer/SpeechTranscriber benchmark harness
//
// Configured to be iPhone-realistic: every API used here is `@available(iOS 26.0)`
// and nothing is gated on a Mac-only capability. See ASSESSMENT.md.
// ============================================================================

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

func log(_ s: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    print("[\(ts)] \(s)")
    fflush(stdout)
}

func sysctlString(_ name: String) -> String {
    var size = 0
    sysctlbyname(name, nil, &size, nil, 0)
    guard size > 0 else { return "unknown" }
    var buf = [CChar](repeating: 0, count: size)
    sysctlbyname(name, &buf, &size, nil, 0)
    return String(cString: buf)
}

// ---------------------------------------------------------------- args
var audioPath: String?
var slug: String?
var outDir = "data/transcripts"
var forceRestart = false
var keepPCM = false
var localeID = "en-US"

var it = CommandLine.arguments.dropFirst().makeIterator()
while let a = it.next() {
    switch a {
    case "--audio": audioPath = it.next()
    case "--slug": slug = it.next()
    case "--out": outDir = it.next() ?? outDir
    case "--locale": localeID = it.next() ?? localeID
    case "--force": forceRestart = true
    case "--keep-pcm": keepPCM = true
    default: log("unknown arg \(a)")
    }
}
guard let audioPath, let slug else {
    log("usage: transcribe --audio <file> --slug <name> [--out <dir>] [--locale en-US] [--force] [--keep-pcm]")
    exit(2)
}

let outURL = URL(fileURLWithPath: outDir, isDirectory: true)
try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)
let stateURL = outURL.appendingPathComponent("\(slug).state.json")
let jsonlURL = outURL.appendingPathComponent("\(slug).segments.jsonl")
let jsonURL  = outURL.appendingPathComponent("\(slug).json")
let txtURL   = outURL.appendingPathComponent("\(slug).txt")
let metURL   = outURL.appendingPathComponent("\(slug).metrics.json")
let samplesURL = outURL.appendingPathComponent("\(slug).samples.json")

let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
let dec = JSONDecoder()

// ---------------------------------------------------------------- resume state
var state: RunState
if forceRestart {
    try? FileManager.default.removeItem(at: stateURL)
    try? FileManager.default.removeItem(at: jsonlURL)
}
if let d = try? Data(contentsOf: stateURL), let s = try? dec.decode(RunState.self, from: d) {
    state = s
} else {
    state = RunState(slug: slug, doneThroughSec: 0, complete: false,
                     segmentsWritten: 0, accumulatedProcessingSec: 0, resumeCount: 0)
}

if state.complete {
    // Older versions marked completion before writing the final transcript.
    // Never silently skip an episode with a missing or inconsistent final file.
    do {
        try validateTranscript(at: jsonURL, slug: slug, segmentCount: state.segmentsWritten)
    } catch {
        log("ERROR: completed checkpoint has no valid final transcript: \(error). Restore the transcript or rerun with --force.")
        exit(1)
    }
    log("SKIP \(slug): already complete (checkpoint says done through \(state.doneThroughSec)s)")
    exit(0)
}
if state.doneThroughSec > 0 {
    state.resumeCount += 1
    log("RESUME \(slug) from \(String(format: "%.1f", state.doneThroughSec))s (resume #\(state.resumeCount))")
}

// ---------------------------------------------------------------- SIGINT
let stopFlag = Flag()
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
let sigQueue = DispatchQueue(label: "sig")
let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: sigQueue)
let sigterm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: sigQueue)
for src in [sigint, sigterm] {
    src.setEventHandler { log("signal received — finishing current buffers and checkpointing"); stopFlag.set() }
    src.resume()
}

// ---------------------------------------------------------------- checkpoint writer
final class Checkpointer: @unchecked Sendable {
    private let lock = NSLock()
    private let handle: FileHandle
    private(set) var segments: [Segment] = []
    private(set) var maxEnd: Double = 0
    private var sinceFlush = 0
    let stateURL: URL
    var state: RunState

    init(jsonlURL: URL, stateURL: URL, state: RunState) throws {
        self.stateURL = stateURL
        self.state = state
        if !FileManager.default.fileExists(atPath: jsonlURL.path) {
            FileManager.default.createFile(atPath: jsonlURL.path, contents: nil)
        }
        handle = try FileHandle(forUpdating: jsonlURL)
        // Load prior segments and truncate anything at/after the resume point so a
        // partially-transcribed tail is redone rather than duplicated.
        let existing = (try? String(contentsOf: jsonlURL, encoding: .utf8)) ?? ""
        let d = JSONDecoder()
        var kept: [Segment] = []
        var offset: UInt64 = 0
        for lineRaw in existing.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(lineRaw)
            guard let seg = try? d.decode(Segment.self, from: Data(line.utf8)) else { continue }
            if seg.end <= state.doneThroughSec {
                kept.append(seg)
                offset += UInt64((line + "\n").utf8.count)
            } else { break }
        }
        segments = kept
        maxEnd = kept.last?.end ?? 0
        try handle.truncate(atOffset: offset)
        try handle.seek(toOffset: offset)
    }

    func append(_ seg: Segment) {
        lock.lock(); defer { lock.unlock() }
        segments.append(seg)
        maxEnd = max(maxEnd, seg.end)
        if let d = try? JSONEncoder().encode(seg) {
            handle.write(d); handle.write(Data("\n".utf8))
        }
        sinceFlush += 1
        if sinceFlush >= 5 { flushLocked() }
    }

    func flush() { lock.lock(); flushLocked(); lock.unlock() }

    private func flushLocked() {
        sinceFlush = 0
        try? handle.synchronize()
        state.doneThroughSec = maxEnd
        state.segmentsWritten = segments.count
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? e.encode(state) { try? d.write(to: stateURL) }
    }

    func markComplete(processingSec: Double) throws {
        lock.lock(); defer { lock.unlock() }
        var completed = state
        completed.complete = true
        completed.accumulatedProcessingSec = processingSec
        completed.doneThroughSec = maxEnd
        completed.segmentsWritten = segments.count
        try handle.synchronize()
        try JSONEncoder().encode(completed).write(to: stateURL, options: .atomic)
        state = completed
    }
}

// ---------------------------------------------------------------- main
let wallStart = Date()
let sampler = ResourceSampler()
sampler.startSampling(every: 0.2)
// SpeechAnalyzer runs out-of-process; track the system daemons too.
let daemons = DaemonTracker()
daemons.sample()
let daemonTask = Task.detached(priority: .utility) {
    while !Task.isCancelled {
        daemons.sample()
        try? await Task.sleep(for: .milliseconds(250))
    }
}

let audioURL = URL(fileURLWithPath: audioPath)
let locale = Locale(identifier: localeID)

log("SpeechTranscriber.isAvailable = \(SpeechTranscriber.isAvailable)")
guard SpeechTranscriber.isAvailable else {
    log("FATAL: SpeechTranscriber unavailable on this system")
    exit(3)
}

let supportedLocales = await SpeechTranscriber.supportedLocales
log("SpeechTranscriber.supportedLocales = \(supportedLocales.map(\.identifier).sorted())")
guard let resolvedLocale = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
    log("BLOCKED: requested locale \(locale.identifier) is not supported by SpeechTranscriber on this device")
    struct UnsupportedLocale: Codable {
        let slug: String
        let audioPath: String
        let requestedLocale: String
        let supportedLocales: [String]
        let reason: String
        let hostModel: String
        let osVersion: String
    }
    let blocked = UnsupportedLocale(
        slug: slug,
        audioPath: audioURL.path,
        requestedLocale: locale.identifier,
        supportedLocales: supportedLocales.map(\.identifier).sorted(),
        reason: "SpeechTranscriber.supportedLocale(equivalentTo:) returned nil",
        hostModel: sysctlString("hw.model"),
        osVersion: ProcessInfo.processInfo.operatingSystemVersionString
    )
    if let data = try? enc.encode(blocked) {
        try? data.write(to: outURL.appendingPathComponent("\(slug).blocked.json"), options: .atomic)
    }
    exit(64)
}
log("resolved locale: \(resolvedLocale.identifier)")

// Explicit option set rather than a preset: we want FINAL results only (no
// volatileResults, no fastResults) plus per-word audio time ranges and
// confidences. This is the offline/file-transcription configuration.
let transcriptionOptions: Set<SpeechTranscriber.TranscriptionOption> = []
let reportingOptions: Set<SpeechTranscriber.ReportingOption> = []
let attributeOptions: Set<SpeechTranscriber.ResultAttributeOption> = [.audioTimeRange, .transcriptionConfidence]
let presetDescription = "custom(transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange, .transcriptionConfidence])"

let transcriber = SpeechTranscriber(locale: resolvedLocale,
                                    transcriptionOptions: transcriptionOptions,
                                    reportingOptions: reportingOptions,
                                    attributeOptions: attributeOptions)

// ------------------------------------------------ asset catalog (measured once)
var assetReport: AssetReport? = nil
do {
    let installedBefore = await SpeechTranscriber.installedLocales.map(\.identifier).sorted()
    let statusBefore = String(describing: await AssetInventory.status(forModules: [transcriber]))
    log("asset status before reserve: \(statusBefore); installedLocales=\(installedBefore.count)")

    let t0 = Date()
    let reserved = try await AssetInventory.reserve(locale: resolvedLocale)
    let reserveSec = Date().timeIntervalSince(t0)
    log("AssetInventory.reserve(\(resolvedLocale.identifier)) -> \(reserved) in \(String(format: "%.3f", reserveSec))s")

    let statusAfterReserve = String(describing: await AssetInventory.status(forModules: [transcriber]))
    log("asset status after reserve: \(statusAfterReserve)")

    var dlSec = 0.0
    var needed = false
    let t1 = Date()
    if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
        needed = true
        log("asset installation REQUIRED — downloading…")
        let progressTask = Task.detached {
            while !Task.isCancelled {
                log(String(format: "  asset download %.1f%%", request.progress.fractionCompleted * 100))
                try? await Task.sleep(for: .seconds(3))
            }
        }
        try await request.downloadAndInstall()
        progressTask.cancel()
        dlSec = Date().timeIntervalSince(t1)
        log("asset download+install took \(String(format: "%.2f", dlSec))s")
    } else {
        dlSec = Date().timeIntervalSince(t1)
        log("no asset installation request needed (already installed) — check took \(String(format: "%.3f", dlSec))s")
    }

    let statusAfterInstall = String(describing: await AssetInventory.status(forModules: [transcriber]))
    let installedAfter = await SpeechTranscriber.installedLocales.map(\.identifier).sorted()
    assetReport = AssetReport(locale: resolvedLocale.identifier,
                              statusBeforeReserve: statusBefore,
                              statusAfterReserve: statusAfterReserve,
                              reserveSeconds: reserveSec,
                              installationRequestWasNeeded: needed,
                              downloadInstallSeconds: dlSec,
                              statusAfterInstall: statusAfterInstall,
                              installedLocalesBefore: installedBefore,
                              installedLocalesAfter: installedAfter,
                              maximumReservedLocales: AssetInventory.maximumReservedLocales)
    log("asset status after install: \(statusAfterInstall)")
} catch {
    // Asset installation is an external system service.  A host with no
    // supported/downloadable locale must be reported as blocked rather than
    // crashing at the top level and making a corpus runner retry the same
    // machine-wide failure once per episode.
    log("BLOCKED: speech asset unavailable: \(error)")
    struct Blocked: Codable {
        let slug: String
        let audioPath: String
        let locale: String
        let reason: String
        let hostModel: String
        let osVersion: String
    }
    let blocked = Blocked(slug: slug, audioPath: audioURL.path,
                         locale: resolvedLocale.identifier,
                         reason: String(describing: error),
                         hostModel: sysctlString("hw.model"),
                         osVersion: ProcessInfo.processInfo.operatingSystemVersionString)
    if let data = try? enc.encode(blocked) {
        try? data.write(to: outURL.appendingPathComponent("\(slug).blocked.json"))
    }
    exit(64)
}

// ------------------------------------------------ audio prep
guard let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
    log("FATAL: no compatible audio format")
    exit(4)
}
log("analyzer format: \(bestFormat.sampleRate)Hz ch=\(bestFormat.channelCount) common=\(bestFormat.commonFormat.rawValue) interleaved=\(bestFormat.isInterleaved)")

let prepStart = Date()
let cacheDir = outURL.appendingPathComponent("_pcm_cache", isDirectory: true)
let pcmURL = try AudioPrep.prepare(source: audioURL, cacheDir: cacheDir, slug: slug, format: bestFormat)
let audioPrepSec = Date().timeIntervalSince(prepStart)
let probeFile = try AVAudioFile(forReading: pcmURL)
let audioDuration = Double(probeFile.length) / probeFile.processingFormat.sampleRate
log("pcm ready: \(pcmURL.lastPathComponent) duration=\(String(format: "%.1f", audioDuration))s (prep \(String(format: "%.2f", audioPrepSec))s)")

// ------------------------------------------------ analyzer
let checkpointer = try Checkpointer(jsonlURL: jsonlURL, stateURL: stateURL, state: state)
let startFrame = AVAudioFramePosition(checkpointer.state.doneThroughSec * bestFormat.sampleRate)
log("feeding from frame \(startFrame) (\(String(format: "%.1f", checkpointer.state.doneThroughSec))s)")

let analyzer = SpeechAnalyzer(modules: [transcriber],
                              options: SpeechAnalyzer.Options(priority: .userInitiated,
                                                              modelRetention: .whileInUse))
let prepareStart = Date()
try await analyzer.prepareToAnalyze(in: bestFormat)
let analyzerPrepareSec = Date().timeIntervalSince(prepareStart)
log("analyzer prepareToAnalyze: \(String(format: "%.2f", analyzerPrepareSec))s")

// Consume results concurrently with feeding.
let segIndexBase = checkpointer.segments.count
let collector = Task {
    var i = segIndexBase
    var wordsSeen = 0
    var wordsTimed = 0
    var wordsConf = 0
    for try await result in transcriber.results {
        let attributed = result.text
        var words: [Word] = []
        for run in attributed.runs {
            let tr = run.audioTimeRange
            let conf = run.transcriptionConfidence
            let text = String(attributed[run.range].characters)
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            wordsSeen += 1
            if let tr {
                wordsTimed += 1
                if conf != nil { wordsConf += 1 }
                words.append(Word(s: tr.start.seconds, e: tr.end.seconds, t: text,
                                  c: conf.map { Double($0) }))
            }
        }
        let seg = Segment(index: i,
                          start: result.range.start.seconds,
                          end: result.range.end.seconds,
                          text: String(attributed.characters).trimmingCharacters(in: .whitespaces),
                          words: words)
        i += 1
        checkpointer.append(seg)
        if i % 25 == 0 {
            let pct = audioDuration > 0 ? seg.end / audioDuration * 100 : 0
            log(String(format: "  seg %d  t=%.1fs (%.1f%%)  rss=%.0fMB", i, seg.end, pct,
                       Double(Proc.residentSize().current) / 1e6))
        }
    }
    return (wordsSeen, wordsTimed, wordsConf)
}

let input = AudioFileInput(url: pcmURL,
                           format: bestFormat,
                           startFrame: startFrame,
                           chunkFrames: AVAudioFrameCount(bestFormat.sampleRate * 10), // 10s buffers
                           shouldStop: { stopFlag.isSet },
                           onProgress: { _ in })

let processStart = Date()
_ = try await analyzer.analyzeSequence(input)
if stopFlag.isSet {
    log("interrupted — finalizing through last processed time")
    try await analyzer.finalizeAndFinishThroughEndOfInput()
} else {
    try await analyzer.finalizeAndFinishThroughEndOfInput()
}
let counts = try await collector.value
let processSec = Date().timeIntervalSince(processStart)
checkpointer.flush()

daemonTask.cancel()
daemons.sample()
sampler.stop()
let wallSec = Date().timeIntervalSince(wallStart)
let totalProcessing = checkpointer.state.accumulatedProcessingSec + processSec

// ------------------------------------------------ outputs
let segs = checkpointer.segments.sorted { $0.start < $1.start }
let interrupted = stopFlag.isSet

if !interrupted {
    let full = ["slug": slug,
                "audio": audioURL.lastPathComponent,
                "locale": resolvedLocale.identifier] as [String: String]
    let out = TranscriptOutput(slug: full["slug"]!, audio: full["audio"]!, locale: full["locale"]!,
                  audioDurationSec: audioDuration, segmentCount: segs.count, segments: segs)
    try enc.encode(out).write(to: jsonURL, options: .atomic)
    try validateTranscript(at: jsonURL, slug: slug, segmentCount: segs.count)

    var txt = ""
    for s in segs {
        let m = Int(s.start) / 60, sec = Int(s.start) % 60
        txt += String(format: "[%02d:%02d] %@\n", m, sec, s.text)
    }
    try Data(txt.utf8).write(to: txtURL, options: .atomic)
}

let sum = sampler.summary
let cpu = Proc.cpuSeconds()
let audioProcessed = segs.last?.end ?? 0
let metrics = Metrics(
    slug: slug,
    audioPath: audioURL.path,
    audioDurationSec: audioDuration,
    wallClockSec: wallSec,
    accumulatedProcessingSec: totalProcessing,
    realTimeFactor: totalProcessing > 0 ? audioDuration / totalProcessing : 0,
    cpuUserSec: cpu.user,
    cpuSystemSec: cpu.system,
    peakPhysFootprintBytes: sum.peakPhys,
    peakResidentBytes: sum.peakRSS,
    thermalStatesObserved: sum.thermalStates,
    sampleCount: sum.count,
    segmentCount: segs.count,
    wordCount: counts.0,
    wordsWithTimestamps: counts.1,
    wordsWithConfidence: counts.2,
    lastSegmentEndSec: audioProcessed,
    timestampCoverageRatio: audioDuration > 0 ? audioProcessed / audioDuration : 0,
    resumeCount: checkpointer.state.resumeCount,
    locale: resolvedLocale.identifier,
    presetDescription: presetDescription,
    assetReport: assetReport,
    audioPrepSec: audioPrepSec,
    analyzerPrepareSec: analyzerPrepareSec,
    hostModel: sysctlString("hw.model"),
    osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
    daemonStats: daemons.active,
    daemonPeakResidentBytes: daemons.active.map(\.peakResidentBytes).max() ?? 0,
    daemonCPUSeconds: daemons.active.reduce(0) { $0 + $1.cpuDeltaSeconds }
)
try enc.encode(metrics).write(to: metURL, options: .atomic)
try enc.encode(sampler.allSamples).write(to: samplesURL, options: .atomic)

if !interrupted {
    // Commit completion only after every output has been persisted successfully.
    try checkpointer.markComplete(processingSec: totalProcessing)
    if !keepPCM {
        do {
            try FileManager.default.removeItem(at: pcmURL)
            log("removed regenerated PCM cache: \(pcmURL.lastPathComponent)")
        } catch {
            log("WARNING: could not remove PCM cache: \(error)")
        }
    }
}

// Release the reservation so repeated runs don't exhaust the 5-locale budget.
_ = await AssetInventory.release(reservedLocale: resolvedLocale)

for d in daemons.active {
    log(String(format: "  daemon %@: peakRSS=%.0fMB cpuDelta=%.1fs", d.name,
               Double(d.peakResidentBytes) / 1e6, d.cpuDeltaSeconds))
}
log(String(format: "DONE \(slug): %.1fs audio in %.1fs processing (RTF %.2fx), ourPeak=%.0fMB daemonPeak=%.0fMB daemonCPU=%.1fs segs=%d words=%d timed=%d",
           audioDuration, totalProcessing, metrics.realTimeFactor,
           Double(sum.peakPhys) / 1e6, Double(metrics.daemonPeakResidentBytes) / 1e6,
           metrics.daemonCPUSeconds, segs.count, counts.0, counts.1))
exit(interrupted ? 130 : 0)
