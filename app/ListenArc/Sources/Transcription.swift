import Foundation
import Speech
import AVFoundation

/// Wraps `SpeechAnalyzer` / `SpeechTranscriber`.
///
/// Measured on iPhone 15 Pro Max: 39.5x realtime sustained, no timestamp
/// drift, 13 MB. See benchmarks/ASSESSMENT.md.
///
/// Degrades explicitly rather than silently: if the framework or its assets
/// aren't available (notably in some Simulator configurations) this reports
/// `.unavailable` and the pipeline surfaces that in the UI instead of
/// pretending an episode has no ads.
enum TranscriptionService {

    static let checkpointInterval: TimeInterval = 60

    /// Pure checkpoint bookkeeping shared by the SpeechAnalyzer collector and
    /// the Simulator fixture test. Keeping the policy free of Speech types lets
    /// the test exercise the real minute boundary even though the Simulator
    /// ships no transcription assets.
    struct CheckpointAccumulator {
        private(set) var segments: [TranscriptSegment] = []
        private var firstUncheckpointed = 0
        private var lastCheckpoint: TimeInterval

        init(resumingFrom offset: TimeInterval) {
            lastCheckpoint = offset
        }

        mutating func append(
            _ segment: TranscriptSegment
        ) -> (batch: [TranscriptSegment], completeThrough: TimeInterval)? {
            segments.append(segment)
            guard segment.end - lastCheckpoint >= checkpointInterval else {
                return nil
            }
            let batch = Array(segments[firstUncheckpointed...])
            firstUncheckpointed = segments.count
            lastCheckpoint = segment.end
            return (batch, segment.end)
        }
    }

    struct Result: Sendable {
        let segments: [TranscriptSegment]
        let duration: Double
    }

    enum Availability: Sendable, Equatable {
        case ready
        case unavailable(String)
    }

    static func resolveLocale(
        languageCode: String? = nil,
        deviceLocale: Locale = .current
    ) async -> Locale? {
        await TranscriptLanguagePreference.resolveSupportedLocale(
            languageCode: languageCode,
            deviceLocale: deviceLocale
        ) { candidate in
            await SpeechTranscriber.supportedLocale(equivalentTo: candidate)
        }
    }

    static func availability() async -> Availability {
        if await SpeechTranscriber.supportedLocales.isEmpty {
            return .unavailable(
                "On-device speech models aren't present. The iOS Simulator ships none — run on a device.")
        }
        guard await resolveLocale() != nil else {
            return .unavailable("No supported locale")
        }
        // `transcribe` requests missing assets on demand, so a supported
        // locale is ready regardless of whether its assets are installed yet.
        return .ready
    }

    /// Transcribe a local audio file into timestamped segments.
    static func transcribe(
        url: URL,
        resumingFrom requestedOffset: TimeInterval = 0,
        languageCode: String? = nil,
        checkpoint: @MainActor @Sendable @escaping
            ([TranscriptSegment], TimeInterval) throws -> Void = { _, _ in },
        progress: @Sendable @escaping (Double) -> Void
    ) async throws -> Result {
        if await SpeechTranscriber.supportedLocales.isEmpty {
            throw TranscriptionError.noSpeechModels
        }
        guard let locale = await resolveLocale(languageCode: languageCode) else {
            throw TranscriptionError.unsupportedLocale
        }

        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange])

        // The app must hold a reservation on the locale before the analyzer
        // will touch its assets, otherwise SFSpeechErrorDomain 1
        // ("not subscribed to transcription.en").
        let reserved = await AssetInventory.reservedLocales
        if !reserved.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
            if reserved.count >= AssetInventory.maximumReservedLocales,
               let evict = reserved.last {
                await AssetInventory.release(reservedLocale: evict)
            }
            try await AssetInventory.reserve(locale: locale)
        }

        if let request = try await AssetInventory.assetInstallationRequest(
            supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let file = try AVAudioFile(forReading: url)
        let rawDuration = Double(file.length) / file.fileFormat.sampleRate
        let total = rawDuration.isFinite && rawDuration > 0 ? rawDuration : 0
        let resumeOffset = min(max(0, requestedOffset), total)
        if resumeOffset > 0 {
            file.framePosition = min(
                file.length,
                AVAudioFramePosition(
                    (resumeOffset * file.fileFormat.sampleRate).rounded(.down)))
        }

        // Drain results concurrently while the analyzer consumes the file.
        // The Task returns the array rather than mutating captured state, so
        // nothing non-Sendable crosses the boundary.
        // Deliberately *not* main-actor isolated. Draining `transcriber.results`
        // is per-result string work that runs for the whole length of the
        // episode; pinning it to the main actor would put every result on the
        // UI thread. Only the checkpoint hops, once per minute of audio,
        // because it writes SwiftData.
        let collector = Task { () -> [TranscriptSegment] in
            var accumulator = CheckpointAccumulator(resumingFrom: resumeOffset)
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                    .trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }
                // The file-backed analyzer retains the AVAudioFile time-code,
                // including its seek position, so these remain absolute episode
                // times and can meet the durable prefix without translation.
                let start = result.range.start.seconds
                let end = result.range.end.seconds
                let segment = TranscriptSegment(start: start, end: end, text: text)
                let emitted = accumulator.append(segment)
                if total > 0 { progress(min(1.0, end / total)) }
                if let emitted {
                    // Awaited rather than spawned, so checkpoints commit in
                    // the order they were produced. A later offset must never
                    // land before the transcript prefix that justifies it.
                    try await checkpoint(emitted.batch, emitted.completeThrough)
                }
            }
            return accumulator.segments
        }

        do {
            if let last = try await analyzer.analyzeSequence(from: file) {
                // `analyzeSequence` can report the last consumed sample rather
                // than throw when its caller is cancelled. Do not mistake that
                // early return for end-of-input and clear a partial checkpoint.
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                try Task.checkCancellation()
                try await analyzer.finalizeAndFinishThroughEndOfInput()
            }
            try Task.checkCancellation()
        } catch {
            // The collector may already have emitted durable minute-sized
            // batches. Stop only its wait for more results; G1 — runtime loss
            // never destroys work — means those completed batches stay saved.
            collector.cancel()
            _ = try? await collector.value
            throw error
        }
        let segments = try await collector.value
        try Task.checkCancellation()

        progress(1.0)
        return Result(segments: segments.sorted { $0.start < $1.start }, duration: total)
    }

    /// Join a durable prefix to a resumed analyzer pass. Keeping this boundary
    /// explicit makes the no-duplicate/no-drop seam independently testable in
    /// the Simulator, whose runtime contains no speech models.
    static func stitch(
        completed: [TranscriptSegment], resumed: [TranscriptSegment],
        after checkpoint: TimeInterval
    ) -> [TranscriptSegment] {
        let prefix = completed.filter { $0.end <= checkpoint }
        let suffix = resumed.filter { $0.end > checkpoint }
        return (prefix + suffix).sorted { left, right in
            if left.start != right.start { return left.start < right.start }
            return left.end < right.end
        }
    }

    enum TranscriptionError: LocalizedError {
        case unsupportedLocale
        case noSpeechModels
        var errorDescription: String? {
            switch self {
            case .unsupportedLocale:
                return "Speech transcription isn't available for this language."
            case .noSpeechModels:
                return "On-device speech models aren't available here. The iOS Simulator ships none — run on a device."
            }
        }
    }
}
