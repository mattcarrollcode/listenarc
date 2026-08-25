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

    struct Result: Sendable {
        let segments: [TranscriptSegment]
        let duration: Double
    }

    enum Availability: Sendable, Equatable {
        case ready
        case unavailable(String)
    }

    static func resolveLocale() async -> Locale? {
        if let l = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) {
            return l
        }
        return await SpeechTranscriber.supportedLocale(
            equivalentTo: Locale(identifier: "en_US"))
    }

    static func availability() async -> Availability {
        if await SpeechTranscriber.supportedLocales.isEmpty {
            return .unavailable(
                "On-device speech models aren't present. The iOS Simulator ships none — run on a device.")
        }
        guard let locale = await resolveLocale() else {
            return .unavailable("No supported locale")
        }
        let installed = await SpeechTranscriber.installedLocales
        if installed.contains(where: { $0.identifier(.bcp47) == locale.identifier(.bcp47) }) {
            return .ready
        }
        return .ready // assets can be requested on demand
    }

    /// Transcribe a local audio file into timestamped segments.
    static func transcribe(
        url: URL,
        progress: @Sendable @escaping (Double) -> Void
    ) async throws -> Result {
        if await SpeechTranscriber.supportedLocales.isEmpty {
            throw TranscriptionError.noSpeechModels
        }
        guard let locale = await resolveLocale() else {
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

        // Drain results concurrently while the analyzer consumes the file.
        // The Task returns the array rather than mutating captured state, so
        // nothing non-Sendable crosses the boundary.
        let collector = Task { () -> [TranscriptSegment] in
            var out: [TranscriptSegment] = []
            for try await result in transcriber.results {
                let text = String(result.text.characters)
                    .trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }
                let start = result.range.start.seconds
                let end = result.range.end.seconds
                out.append(TranscriptSegment(start: start, end: end, text: text))
                if total > 0 { progress(min(1.0, end / total)) }
            }
            return out
        }

        if let last = try await analyzer.analyzeSequence(from: file) {
            try await analyzer.finalizeAndFinish(through: last)
        } else {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        }
        let segments = try await collector.value

        progress(1.0)
        return Result(segments: segments.sorted { $0.start < $1.start }, duration: total)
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
