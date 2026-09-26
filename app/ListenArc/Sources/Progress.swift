import Foundation

/// Rate estimation for progress ETAs.
///
/// Exponentially weighted moving average of throughput — the standard approach
/// in download managers, and the right one here: it converges quickly but stops
/// the estimate jittering every time a chunk arrives late. `alpha` weights the
/// most recent sample; 0.3 is a common choice that settles within a few
/// samples without being twitchy.
struct RateEstimator {
    private(set) var rate: Double?      // units per second
    private var lastValue: Double?
    private var lastTime: Date?
    private let alpha: Double

    init(alpha: Double = 0.3, seed: Double? = nil) {
        self.alpha = alpha
        self.rate = seed
    }

    /// Feed cumulative progress (bytes downloaded, seconds of audio handled…).
    mutating func update(_ value: Double, at now: Date = .now) {
        defer { lastValue = value; lastTime = now }
        guard let lastValue, let lastTime else { return }
        let dv = value - lastValue
        let dt = now.timeIntervalSince(lastTime)
        // Ignore backwards or near-zero intervals; they produce absurd rates.
        guard dv > 0, dt > 0.05 else { return }
        let instant = dv / dt
        rate = rate.map { $0 * (1 - alpha) + instant * alpha } ?? instant
    }

    /// Seconds remaining for `outstanding` units, or nil if we can't tell yet.
    func eta(remaining outstanding: Double) -> Double? {
        guard let rate, rate > 0, outstanding > 0 else { return nil }
        return outstanding / rate
    }
}

/// One stage of the four-step preparation flow.
struct StageState: Sendable, Equatable {
    enum Phase: Sendable, Equatable { case waiting, active, done, skipped, failed }
    var phase: Phase = .waiting
    var fraction: Double = 0
    /// Seconds remaining. Before a stage starts this is the *estimate*.
    var eta: Double?
    /// True while `eta` is a prediction rather than a measurement.
    var isEstimate: Bool = true

    var message: String?

    var isActive: Bool { phase == .active }
    var isDone: Bool { phase == .done }
}

struct PipelineProgress: Sendable, Equatable {
    var download = StageState()
    var transcribe = StageState()
    var analyze = StageState()
    var chapters = StageState()
    var failure: String?
    var queuePosition: Int?
    var isPaused = false

    var isWorking: Bool {
        failure == nil && (download.isActive || transcribe.isActive || analyze.isActive || chapters.isActive)
    }

    var isComplete: Bool { analyze.isDone && (chapters.isDone || chapters.phase == .skipped) }

    /// Remaining time across every stage that hasn't finished.
    var totalETA: Double? {
        var total = 0.0
        var hasEstimate = false
        for state in [download, transcribe, analyze, chapters]
        where !state.isDone && state.phase != .failed && state.phase != .skipped {
            if let eta = state.eta {
                total += eta
                hasEstimate = true
            }
        }
        return hasEstimate ? total : nil
    }

    var currentLabel: String {
        if let failure { return failure }
        if chapters.isActive { return "Finding chapters" }
        if chapters.phase == .failed { return "Couldn’t finish chapters" }
        if analyze.isActive { return "Finding ads" }
        if transcribe.isActive { return "Transcribing" }
        if download.isActive { return "Downloading" }
        if isComplete { return "Ready" }
        if isPaused { return "Paused — continues while charging or when you open ListenArc" }
        if let queuePosition { return "Queued · \(Self.ordinal(queuePosition)) in line" }
        return "Queued"
    }

    private static func ordinal(_ number: Int) -> String {
        let absolute = abs(number)
        let suffix: String
        if (11...13).contains(absolute % 100) {
            suffix = "th"
        } else {
            switch absolute % 10 {
            case 1: suffix = "st"
            case 2: suffix = "nd"
            case 3: suffix = "rd"
            default: suffix = "th"
            }
        }
        return "\(number)\(suffix)"
    }
}

enum Estimates {
    /// Measured on iPhone 15 Pro Max: 39.5x realtime, sustained, no thermal
    /// decay (benchmarks/ASSESSMENT.md, tag archive/benchmarks). Used to predict
    /// transcription time before it starts, and as the seed for the live estimator.
    static let transcriptionRealtimeFactor: Double = 39.5

    /// The ad stage loads the Core ML release, runs one encoder prediction per
    /// 512-token window and a whole-episode head, then fuses that with the
    /// lexical pass, so its cost tracks episode length.
    ///
    /// The v6 BERT-base release has no iPhone measurement yet. The seed scales
    /// its Mac CPU figure (~1.7 s per audio hour: 7.34 s for a 5,240-row
    /// fixture at roughly 1,200 rows an hour) by an assumed 3× for an iPhone
    /// CPU. Every completed pass on this device then replaces the seed through
    /// `recordAnalysis`, so the estimate converges on what this phone does.
    static let defaultAnalysisSecondsPerAudioHour: Double = 5
    /// Loading the ~209 MiB encoder on the first episode after launch.
    static let analysisFixedSeconds: Double = 3
    static let analysisRateKey = "analysisSecondsPerAudioHour"

    static func analysisSecondsPerAudioHour(
        defaults: UserDefaults = .standard
    ) -> Double {
        let learned = defaults.double(forKey: analysisRateKey)
        return learned > 0 ? learned : defaultAnalysisSecondsPerAudioHour
    }

    static func analysisSeconds(audioDuration: Double) -> Double {
        guard audioDuration > 0 else { return analysisFixedSeconds }
        return analysisFixedSeconds
            + audioDuration / 3_600 * analysisSecondsPerAudioHour()
    }

    /// Folds one measured ad pass into the learned rate. Short episodes are
    /// dominated by fixed costs and would skew a per-hour figure, so only
    /// passes over five minutes of audio count.
    static func recordAnalysis(seconds: Double, audioDuration: Double,
                               defaults: UserDefaults = .standard) {
        guard seconds.isFinite, seconds > 0, audioDuration.isFinite,
              audioDuration >= 300 else { return }
        let rate = seconds / (audioDuration / 3_600)
        guard rate.isFinite, rate > 0, rate < 3_600 else { return }
        let prior = defaults.double(forKey: analysisRateKey)
        defaults.set(prior > 0 ? prior * 0.7 + rate * 0.3 : rate, forKey: analysisRateKey)
    }

    /// Podcast enclosures are typically 64–128 kbps; 96 kbps is a fair middle
    /// for predicting a download size when the feed omits `length`.
    static let assumedBitsPerSecond: Double = 96_000

    static func downloadBytes(duration: Double, declared: Int64) -> Double {
        if declared > 0 { return Double(declared) }
        guard duration > 0 else { return 0 }
        return duration * assumedBitsPerSecond / 8
    }

    static func transcriptionSeconds(audioDuration: Double) -> Double {
        guard audioDuration > 0 else { return 0 }
        return audioDuration / transcriptionRealtimeFactor
    }

    /// Human-readable, deliberately coarse — a precise-looking ETA that's
    /// wrong reads worse than a rounded one that's right.
    static func format(_ seconds: Double?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0 else { return nil }
        if seconds < 5 { return "<5s" }
        if seconds < 60 { return "\(Int((seconds / 5).rounded()) * 5)s" }
        let minutes = Int((seconds / 60).rounded())
        if minutes < 60 { return "\(minutes) min" }
        return "\(minutes / 60)h \(minutes % 60)m"
    }
}
