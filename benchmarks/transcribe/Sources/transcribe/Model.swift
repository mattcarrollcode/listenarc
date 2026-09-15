import Foundation

struct TranscriptOutput: Codable {
    let slug: String
    let audio: String
    let locale: String
    let audioDurationSec: Double
    let segmentCount: Int
    let segments: [Segment]
}

func validateTranscript(at url: URL, slug: String, segmentCount: Int) throws {
    let output = try JSONDecoder().decode(TranscriptOutput.self, from: Data(contentsOf: url))
    guard output.slug == slug, output.segmentCount == segmentCount,
          output.segments.count == segmentCount,
          output.audioDurationSec.isFinite, output.audioDurationSec >= 0 else {
        throw NSError(domain: "TranscriptOutput", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Transcript does not match its completion checkpoint"])
    }
}

struct Word: Codable {
    let s: Double          // start seconds (absolute, from start of episode)
    let e: Double          // end seconds
    let t: String          // token text
    let c: Double?         // transcription confidence, when the model reports one
}

struct Segment: Codable {
    let index: Int
    let start: Double
    let end: Double
    let text: String
    let words: [Word]
}

struct RunState: Codable {
    var slug: String
    var doneThroughSec: Double
    var complete: Bool
    var segmentsWritten: Int
    var accumulatedProcessingSec: Double   // survives across resumes
    var resumeCount: Int
}

struct AssetReport: Codable {
    var locale: String
    var statusBeforeReserve: String
    var statusAfterReserve: String
    var reserveSeconds: Double
    var installationRequestWasNeeded: Bool
    var downloadInstallSeconds: Double
    var statusAfterInstall: String
    var installedLocalesBefore: [String]
    var installedLocalesAfter: [String]
    var maximumReservedLocales: Int
}

struct Metrics: Codable {
    var slug: String
    var audioPath: String
    var audioDurationSec: Double
    var wallClockSec: Double
    var accumulatedProcessingSec: Double
    var realTimeFactor: Double        // audio seconds processed per wall-clock second
    var cpuUserSec: Double
    var cpuSystemSec: Double
    var peakPhysFootprintBytes: UInt64
    var peakResidentBytes: UInt64
    var thermalStatesObserved: [String]
    var sampleCount: Int
    var segmentCount: Int
    var wordCount: Int
    var wordsWithTimestamps: Int
    var wordsWithConfidence: Int
    var lastSegmentEndSec: Double
    var timestampCoverageRatio: Double  // lastSegmentEnd / audioDuration
    var resumeCount: Int
    var locale: String
    var presetDescription: String
    var assetReport: AssetReport?
    var audioPrepSec: Double
    var analyzerPrepareSec: Double
    var hostModel: String
    var osVersion: String
    /// Peak RSS / CPU of the system daemons that actually run the model.
    /// SpeechAnalyzer is out-of-process, so this is the number that matters.
    var daemonStats: [DaemonTracker.Stat]
    var daemonPeakResidentBytes: UInt64
    var daemonCPUSeconds: Double
}
