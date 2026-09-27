import Foundation
import Speech
import AVFoundation

/// Wraps `SpeechAnalyzer` / `SpeechTranscriber`.
///
/// Measured on iPhone 15 Pro Max: 39.5x realtime sustained, no timestamp
/// drift, 13 MB. See benchmarks/ASSESSMENT.md at tag archive/benchmarks.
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
        private let minimumWallInterval: TimeInterval
        private let now: () -> Date
        private var lastWallCheckpoint: Date

        /// `minimumWallInterval` also spaces checkpoints in real time.
        /// Transcription runs ~40x realtime, so a minute of audio arrives
        /// every 1.5 s, and each checkpoint re-saves the whole transcript on
        /// the main thread.
        init(resumingFrom offset: TimeInterval, minimumWallInterval: TimeInterval = 0,
             now: @escaping () -> Date = Date.init) {
            lastCheckpoint = offset
            self.minimumWallInterval = minimumWallInterval
            self.now = now
            lastWallCheckpoint = now()
        }

        mutating func append(
            _ segment: TranscriptSegment
        ) -> (batch: [TranscriptSegment], completeThrough: TimeInterval)? {
            segments.append(segment)
            guard segment.end - lastCheckpoint >= checkpointInterval,
                  now().timeIntervalSince(lastWallCheckpoint) >= minimumWallInterval else {
                return nil
            }
            let batch = Array(segments[firstUncheckpointed...])
            firstUncheckpointed = segments.count
            lastCheckpoint = segment.end
            lastWallCheckpoint = now()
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
        return try await Diagnostics.withAsyncOperation("speech.session") {
        Diagnostics.emit("speech.preflight", outcome: "started", fields: ["locale": languageCode ?? "device", "resume_seconds": "\(requestedOffset)"])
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
            attributeOptions: [.audioTimeRange, .transcriptionConfidence])
        Diagnostics.emit("speech.locale", outcome: "succeeded", fields: ["locale": locale.identifier])

        // The app must hold a reservation on the locale before the analyzer
        // will touch its assets, otherwise SFSpeechErrorDomain 1
        // ("not subscribed to transcription.en").
        let reserved = await AssetInventory.reservedLocales
        Diagnostics.emit("speech.reservations", fields: ["count": "\(reserved.count)", "maximum": "\(AssetInventory.maximumReservedLocales)"])
        if !reserved.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
            if reserved.count >= AssetInventory.maximumReservedLocales,
               let evict = reserved.last {
                await AssetInventory.release(reservedLocale: evict)
            }
            try await AssetInventory.reserve(locale: locale)
            Diagnostics.emit("speech.reserve", outcome: "succeeded", fields: ["locale": locale.identifier])
        }

        if let request = try await AssetInventory.assetInstallationRequest(
            supporting: [transcriber]) {
            Diagnostics.emit("speech.install_assets", outcome: "started")
            do { try await request.downloadAndInstall() }
            catch {
                if Task.isCancelled { throw CancellationError() }
                Diagnostics.emit("speech.install_assets", outcome: "failed", error: error)
                throw TranscriptionError.waitingForAssets
            }
            Diagnostics.emit("speech.install_assets", outcome: "succeeded")
        }

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        Diagnostics.emit("speech.analyzer", outcome: "started")
        let file = try AVAudioFile(forReading: url)
        let rawDuration = Double(file.length) / file.fileFormat.sampleRate
        let total = rawDuration.isFinite && rawDuration > 0 ? rawDuration : 0
        let resumeOffset = min(max(0, requestedOffset), total)
        Diagnostics.emit("speech.audio_open", outcome: "succeeded", fields: ["duration": "\(total)", "sample_rate": "\(file.fileFormat.sampleRate)", "frames": "\(file.length)", "resume_seconds": "\(resumeOffset)"])
        guard let inputFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw SpeechFileInput.InputError.conversion
        }
        let input = try SpeechFileInput(url: url, offset: resumeOffset, format: inputFormat)
        let sequence = AsyncThrowingStream<AnalyzerInput, Error>(unfolding: { try await input.next() })

        // Drain results concurrently while the analyzer consumes the file.
        // The Task returns the array rather than mutating captured state, so
        // nothing non-Sendable crosses the boundary.
        // Deliberately *not* main-actor isolated. Draining `transcriber.results`
        // is per-result string work that runs for the whole length of the
        // episode; pinning it to the main actor would put every result on the
        // UI thread. Only the checkpoint hops, once per minute of audio,
        // because it writes SwiftData.
        let collector = Task { () -> [TranscriptSegment] in
            do {
            var accumulator = CheckpointAccumulator(resumingFrom: resumeOffset, minimumWallInterval: 10)
            var firstResult = true
            for try await result in transcriber.results {
                if firstResult { Diagnostics.emit("speech.first_result"); firstResult = false }
                let text = String(result.text.characters)
                    .trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }
                try Task.checkCancellation()
                let start = result.range.start.seconds
                let end = result.range.end.seconds
                guard start.isFinite, end.isFinite, start >= resumeOffset - 0.1,
                      end >= start, end <= total + 0.1 else {
                    throw SpeechFileInput.InputError.invalidTime
                }
                // Preserve only measured ASR runs. Never substitute a whole
                // utterance range for a missing word timestamp.
                let words = result.text.runs.compactMap { run -> TranscriptWord? in
                    guard let range = run.audioTimeRange else { return nil }
                    let a = range.start.seconds, b = range.end.seconds
                    let word = String(result.text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !word.isEmpty, a.isFinite, b.isFinite, a >= start - 0.1,
                          b > a, b <= end + 0.1 else { return nil }
                    return .init(start: a, end: b, text: word,
                                 confidence: run.transcriptionConfidence.map { Double($0) })
                }
                let segment = TranscriptSegment(start: start, end: end, text: text,
                                                words: words.isEmpty ? nil : words)
                let emitted = accumulator.append(segment)
                if DiagnosticRecorder.shared.isEnabled {
                    Diagnostics.sampled("speech.progress", key: Diagnostics.operation ?? "speech",
                        fields: ["audio_seconds": "\(end)", "segments": "\(accumulator.segments.count)"])
                }
                if total > 0 { progress(min(1.0, end / total)) }
                if let emitted {
                    // Awaited rather than spawned, so checkpoints commit in
                    // the order they were produced. A later offset must never
                    // land before the transcript prefix that justifies it.
                    try await checkpoint(emitted.batch, emitted.completeThrough)
                    Diagnostics.emit("speech.checkpoint", outcome: "succeeded", fields: ["complete_through": "\(emitted.completeThrough)", "segments": "\(emitted.batch.count)"])
                }
            }
            return accumulator.segments
            } catch {
                Diagnostics.emit("speech.collector", outcome: error is CancellationError ? "canceled" : "failed", error: error)
                await analyzer.cancelAndFinishNow()
                throw error
            }
        }

        return try await withTaskCancellationHandler {
        do {
            Diagnostics.emit("speech.analyze_sequence", outcome: "started")
            if let last = try await analyzer.analyzeSequence(sequence) {
                Diagnostics.emit("speech.finalize", outcome: "started", fields: ["last_sample": "\(last.seconds)"])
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
            Diagnostics.emit("speech.analyzer", outcome: error is CancellationError ? "canceled" : "failed", error: error)
            // The collector may already have emitted durable minute-sized
            // batches. Stop only its wait for more results; G1 — runtime loss
            // never destroys work — means those completed batches stay saved.
            collector.cancel()
            await analyzer.cancelAndFinishNow()
            do { _ = try await collector.value }
            catch let collectorError {
                if !(collectorError is CancellationError), !Task.isCancelled { throw collectorError }
            }
            throw error
        }
        let segments = try await collector.value
        Diagnostics.emit("speech.collector", outcome: "succeeded", fields: ["segments": "\(segments.count)"])
        try Task.checkCancellation()

        progress(1.0)
        return Result(segments: segments.sorted { $0.start < $1.start }, duration: total)
        } onCancel: {
            collector.cancel()
            Task { await analyzer.cancelAndFinishNow() }
        }
        }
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
        case waitingForAssets
        case unsupportedLocale
        case noSpeechModels
        var errorDescription: String? {
            switch self {
            case .waitingForAssets: return "Waiting for speech assets. Preparation will retry when network and runtime are available."
            case .unsupportedLocale:
                return "Speech transcription isn't available for this language."
            case .noSpeechModels:
                return "On-device speech models aren't available here. The iOS Simulator ships none — run on a device."
            }
        }
    }
}
