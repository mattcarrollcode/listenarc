import Foundation
import UIKit
import AVFoundation
import CoreMedia
import Speech
import FoundationModels

// ============================================================================
// devicebench — runs the same pipeline as the Mac harness on a physical iPhone.
// No UI: it works on launch and writes results to the app's Documents dir, also
// printing them so `devicectl ... --console` captures them.
// ============================================================================

func log(_ s: String) {
    print("[BENCH] \(s)")
    fflush(stdout)
    NSLog("[BENCH] %@", s)
}

let machTimebaseNanosPerTick: Double = {
    var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb)
    return Double(tb.numer) / Double(tb.denom)
}()

enum Proc {
    static func physFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }
    static func thermal() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"; case .fair: return "fair"
        case .serious: return "serious"; case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
    static func cpuSeconds() -> Double {
        var u = rusage(); guard getrusage(RUSAGE_SELF, &u) == 0 else { return 0 }
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6
             + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }
}

struct Sample: Codable {
    let t: Double, audioPos: Double, physMB: Double
    let thermal: String, lowPower: Bool, batteryLevel: Float
}

final class Sampler: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var samples: [Sample] = []
    private var task: Task<Void, Never>?
    private let start = Date()
    var audioPos: Double = 0

    func startSampling() {
        task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled { self?.snap(); try? await Task.sleep(for: .seconds(1)) }
        }
    }
    func snap() {
        let s = Sample(t: Date().timeIntervalSince(start), audioPos: audioPos,
                       physMB: Double(Proc.physFootprint()) / 1e6,
                       thermal: Proc.thermal(),
                       lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                       batteryLevel: UIDevice.current.batteryLevel)
        lock.lock(); samples.append(s); lock.unlock()
    }
    func stop() { task?.cancel(); task = nil; snap() }
}

// TranscriptSegment / TranscriptFile come from Chunking.swift, shared with the
// Mac harness so the chunking behaviour is identical on both platforms.
typealias TranscriptSeg = TranscriptSegment

// ---------------------------------------------------------------- results
struct LLMChunkTiming: Codable {
    let chunkId: Int, promptChars: Int, outputChars: Int, snapshots: Int
    let totalSec: Double, ttftSec: Double, decodeSec: Double
    let ok: Bool, errorKind: String?
}
struct Results: Codable {
    var device: String
    var osVersion: String
    var modelIdentifier: String
    var physicalCores: Int
    var thermalAtStart: String
    var batteryAtStart: Float
    var lowPowerMode: Bool
    // transcription
    var audioDurationSec: Double
    var transcribeWallSec: Double
    var realTimeFactor: Double
    var appCPUSeconds: Double
    var peakPhysMB: Double
    var segmentCount: Int
    var wordCount: Int
    var thermalStatesObserved: [String]
    var thermalTimeline: [Sample]
    var assetStatusBefore: String
    var assetReserveSec: Double
    var assetInstallSec: Double
    var assetInstallNeeded: Bool
    // LLM
    var fmAvailability: String
    var fmContextSize: Int
    var llmProbeOK: Bool
    var llmProbeError: String?
    var llmTimings: [LLMChunkTiming]
    /// Sustained-load results: the same episode transcribed back to back until
    /// `sustainedTargetSec` of continuous work has elapsed. This is what actually
    /// exposes thermal throttling; a single 90 s pass never gets warm.
    var sustainedPasses: [SustainedPass]
}

struct SustainedPass: Codable {
    let iteration: Int
    let wallSec: Double
    let realTimeFactor: Double
    let thermalAtEnd: String
    let peakPhysMB: Double
    let cumulativeSec: Double
    let batteryLevel: Float
}

func sysctlString(_ n: String) -> String {
    var size = 0; sysctlbyname(n, nil, &size, nil, 0)
    guard size > 0 else { return "unknown" }
    var b = [CChar](repeating: 0, count: size); sysctlbyname(n, &b, &size, nil, 0)
    return String(cString: b)
}

// ---------------------------------------------------------------- benchmark
@MainActor
func runBenchmark() async {
    UIDevice.current.isBatteryMonitoringEnabled = true
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    var r = Results(device: UIDevice.current.model, osVersion: UIDevice.current.systemVersion,
                    modelIdentifier: sysctlString("hw.machine"),
                    physicalCores: ProcessInfo.processInfo.processorCount,
                    thermalAtStart: Proc.thermal(),
                    batteryAtStart: UIDevice.current.batteryLevel,
                    lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
                    audioDurationSec: 0, transcribeWallSec: 0, realTimeFactor: 0,
                    appCPUSeconds: 0, peakPhysMB: 0, segmentCount: 0, wordCount: 0,
                    thermalStatesObserved: [], thermalTimeline: [],
                    assetStatusBefore: "", assetReserveSec: 0, assetInstallSec: 0,
                    assetInstallNeeded: false,
                    fmAvailability: "", fmContextSize: 0, llmProbeOK: false,
                    llmProbeError: nil, llmTimings: [], sustainedPasses: [])

    log("device=\(r.modelIdentifier) iOS=\(r.osVersion) cores=\(r.physicalCores) thermal=\(r.thermalAtStart) battery=\(r.batteryAtStart)")

    guard let mp3 = Bundle.main.url(forResource: "episode", withExtension: "mp3") else {
        log("FATAL: episode.mp3 missing from bundle"); return
    }

    // ---------------- transcription ----------------
    let locale = Locale(identifier: "en-US")
    guard SpeechTranscriber.isAvailable,
          let resolved = await SpeechTranscriber.supportedLocale(equivalentTo: locale) else {
        log("BLOCKED: SpeechTranscriber has no supported locale for \(locale.identifier) on this device")
        return
    }
    let transcriber = SpeechTranscriber(locale: resolved,
                                        transcriptionOptions: [],
                                        reportingOptions: [],
                                        attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    r.assetStatusBefore = String(describing: await AssetInventory.status(forModules: [transcriber]))
    log("asset status before: \(r.assetStatusBefore)")
    var t0 = Date()
    _ = try? await AssetInventory.reserve(locale: resolved)
    r.assetReserveSec = Date().timeIntervalSince(t0)
    t0 = Date()
    if let req = try? await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
        r.assetInstallNeeded = true
        log("downloading speech assets…")
        try? await req.downloadAndInstall()
    }
    r.assetInstallSec = Date().timeIntervalSince(t0)
    log("asset reserve=\(r.assetReserveSec)s install=\(r.assetInstallSec)s needed=\(r.assetInstallNeeded)")

    guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
        log("FATAL: no audio format"); return
    }
    let sampler = Sampler()
    sampler.startSampling()

    let analyzer = SpeechAnalyzer(modules: [transcriber],
                                  options: SpeechAnalyzer.Options(priority: .userInitiated,
                                                                  modelRetention: .whileInUse))
    try? await analyzer.prepareToAnalyze(in: fmt)

    var segs: [TranscriptSeg] = []
    var words = 0
    var peak: Double = 0
    let collector = Task {
        var i = 0
        for try await res in transcriber.results {
            let a = res.text
            for run in a.runs where run.audioTimeRange != nil { words += 1 }
            segs.append(TranscriptSeg(index: i, start: res.range.start.seconds,
                                      end: res.range.end.seconds,
                                      text: String(a.characters).trimmingCharacters(in: .whitespaces)))
            i += 1
            sampler.audioPos = res.range.end.seconds
            peak = max(peak, Double(Proc.physFootprint()) / 1e6)
            if i % 100 == 0 {
                log(String(format: "  seg %d t=%.0fs thermal=%@ mem=%.0fMB", i,
                           res.range.end.seconds, Proc.thermal(), peak))
            }
        }
    }

    let cpu0 = Proc.cpuSeconds()
    let wall0 = Date()
    let input = DeviceAudioInput(url: mp3, targetFormat: fmt, secondsPerChunk: 10, shouldStop: { false })
    do {
        _ = try await analyzer.analyzeSequence(input)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        _ = try await collector.value
    } catch {
        log("transcription error: \(error)")
    }
    r.transcribeWallSec = Date().timeIntervalSince(wall0)
    r.appCPUSeconds = Proc.cpuSeconds() - cpu0
    sampler.stop()

    let dur = segs.last?.end ?? 0
    r.audioDurationSec = dur
    r.realTimeFactor = r.transcribeWallSec > 0 ? dur / r.transcribeWallSec : 0
    r.segmentCount = segs.count
    r.wordCount = words
    r.peakPhysMB = max(peak, sampler.samples.map(\.physMB).max() ?? 0)
    r.thermalTimeline = sampler.samples
    r.thermalStatesObserved = Array(Set(sampler.samples.map(\.thermal))).sorted()
    log(String(format: "TRANSCRIBE: %.0fs audio in %.1fs -> RTF %.1fx, peak %.0fMB, appCPU %.1fs, thermal=%@",
               dur, r.transcribeWallSec, r.realTimeFactor, r.peakPhysMB, r.appCPUSeconds,
               r.thermalStatesObserved.joined(separator: ",")))
    _ = await AssetInventory.release(reservedLocale: resolved)

    // ---------------- sustained thermal load ----------------
    // Repeat transcription back to back for at least this many seconds of
    // continuous work, watching whether RTF decays as the phone heats up.
    let sustainedTargetSec: Double = 600
    if ProcessInfo.processInfo.arguments.contains("--sustained") {
        log("=== sustained load: transcribing repeatedly for \(Int(sustainedTargetSec))s")
        let sustStart = Date()
        var iter = 0
        while Date().timeIntervalSince(sustStart) < sustainedTargetSec {
            iter += 1
            let s2 = Sampler(); s2.startSampling()
            let tr2 = SpeechTranscriber(locale: resolved, transcriptionOptions: [],
                                        reportingOptions: [],
                                        attributeOptions: [.audioTimeRange])
            _ = try? await AssetInventory.reserve(locale: resolved)
            let an2 = SpeechAnalyzer(modules: [tr2],
                                     options: SpeechAnalyzer.Options(priority: .userInitiated,
                                                                     modelRetention: .whileInUse))
            try? await an2.prepareToAnalyze(in: fmt)
            var lastEnd = 0.0
            let c2 = Task { for try await res in tr2.results { lastEnd = res.range.end.seconds } }
            let w2 = Date()
            let in2 = DeviceAudioInput(url: mp3, targetFormat: fmt, secondsPerChunk: 10,
                                       shouldStop: { false })
            do {
                _ = try await an2.analyzeSequence(in2)
                try await an2.finalizeAndFinishThroughEndOfInput()
                _ = try await c2.value
            } catch { log("sustained iter \(iter) error: \(error)") }
            let wall = Date().timeIntervalSince(w2)
            s2.stop()
            _ = await AssetInventory.release(reservedLocale: resolved)
            let pass = SustainedPass(iteration: iter, wallSec: wall,
                                     realTimeFactor: wall > 0 ? lastEnd / wall : 0,
                                     thermalAtEnd: Proc.thermal(),
                                     peakPhysMB: s2.samples.map(\.physMB).max() ?? 0,
                                     cumulativeSec: Date().timeIntervalSince(sustStart),
                                     batteryLevel: UIDevice.current.batteryLevel)
            r.sustainedPasses.append(pass)
            r.thermalTimeline += s2.samples
            log(String(format: "  sustained pass %d: %.1fs RTF=%.1fx thermal=%@ cum=%.0fs batt=%.2f",
                       iter, wall, pass.realTimeFactor, pass.thermalAtEnd,
                       pass.cumulativeSec, pass.batteryLevel))
        }
        r.thermalStatesObserved = Array(Set(r.thermalTimeline.map(\.thermal))).sorted()
        log("sustained load done after \(iter) passes; thermal states seen: \(r.thermalStatesObserved)")
    }

    // ---------------- LLM ----------------
    let m = SystemLanguageModel.default
    switch m.availability {
    case .available: r.fmAvailability = "available"
    case .unavailable(let why): r.fmAvailability = "unavailable(\(why))"
    }
    r.fmContextSize = m.contextSize
    log("FoundationModels availability=\(r.fmAvailability) contextSize=\(r.fmContextSize)")

    if case .available = m.availability,
       let tURL = Bundle.main.url(forResource: "transcript", withExtension: "json"),
       let tf = try? JSONDecoder().decode(TranscriptFile.self, from: Data(contentsOf: tURL)) {

        // Probe with a real generation first — availability alone is not proof.
        do {
            let s = LanguageModelSession(model: m, instructions: PromptRender.adsInstructions)
            _ = try await s.respond(to: "L0: This message comes from Mint Mobile. Shop at mintmobile.com slash switch.",
                                    generating: AdsResult.self, options: GenerationOptions(samplingMode: .greedy))
            r.llmProbeOK = true
            log("LLM probe OK")
        } catch {
            r.llmProbeError = String(describing: error)
            log("LLM probe FAILED: \(error)")
        }

        if r.llmProbeOK {
            let segments = tf.segments.map { TranscriptSegment(index: $0.index, start: $0.start,
                                                               end: $0.end, text: $0.text) }
            let chunks = Chunker(bodyCharBudget: 3500, overlapChars: 1200).plan(segments)
            let n = min(8, chunks.count)   // 8 chunks is plenty for a throughput number
            log("running \(n) of \(chunks.count) ads chunks for latency")
            for c in chunks.prefix(n) {
                let body = PromptRender.body(c, segments)
                let sess = LanguageModelSession(model: m, instructions: PromptRender.adsInstructions)
                let t = Date(); var ttft: Double? = nil; var snaps = 0
                var lastRaw: GeneratedContent? = nil
                do {
                    for try await snap in sess.streamResponse(to: body, generating: AdsResult.self,
                                                              options: GenerationOptions(samplingMode: .greedy)) {
                        if ttft == nil { ttft = Date().timeIntervalSince(t) }
                        snaps += 1; lastRaw = snap.rawContent
                    }
                    let total = Date().timeIntervalSince(t)
                    r.llmTimings.append(LLMChunkTiming(
                        chunkId: c.id, promptChars: body.count,
                        outputChars: lastRaw?.jsonString.count ?? 0, snapshots: snaps,
                        totalSec: total, ttftSec: ttft ?? total, decodeSec: total - (ttft ?? total),
                        ok: true, errorKind: nil))
                    log(String(format: "  llm chunk %d: %.2fs (ttft %.2f, decode %.2f) thermal=%@",
                               c.id, total, ttft ?? 0, total - (ttft ?? total), Proc.thermal()))
                } catch {
                    r.llmTimings.append(LLMChunkTiming(
                        chunkId: c.id, promptChars: body.count, outputChars: 0, snapshots: snaps,
                        totalSec: Date().timeIntervalSince(t), ttftSec: 0, decodeSec: 0,
                        ok: false, errorKind: String(describing: error).prefix(60).description))
                    log("  llm chunk \(c.id) FAILED: \(error)")
                }
            }
        }
    }

    let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let d = try? enc.encode(r) {
        try? d.write(to: docs.appendingPathComponent("results.json"))
        log("WROTE results.json (\(d.count) bytes)")
        // Also emit to the console so devicectl --console captures everything even
        // if pulling the container fails.
        if let s = String(data: d, encoding: .utf8) {
            log("RESULTS_BEGIN"); for line in s.split(separator: "\n") { print("[BENCH] \(line)") }
            log("RESULTS_END")
        }
    }
    log("BENCHMARK_COMPLETE")
}

final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        application.isIdleTimerDisabled = true
        return true
    }

    func application(_ application: UIApplication,
                     configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Benchmark", sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: windowScene)
        let vc = UIViewController(); vc.view.backgroundColor = .black
        let label = UILabel(frame: w.bounds.insetBy(dx: 20, dy: 20))
        label.numberOfLines = 0; label.textColor = .green; label.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        label.text = "benchmark running…"
        vc.view.addSubview(label)
        w.rootViewController = vc; w.makeKeyAndVisible(); self.window = w
        Task {
            await runBenchmark()
            label.text = "benchmark complete — see results.json"
        }
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
