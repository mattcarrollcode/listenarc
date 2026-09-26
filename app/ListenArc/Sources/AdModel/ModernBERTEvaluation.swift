#if DEBUG
import AdDetectionCore
import CoreFoundation
import CryptoKit
import Foundation

// Evaluation and parity harnesses for ModernBERT candidates (human32 runs,
// Swift/PyTorch parity receipts). Debug and test builds only: shipping builds
// never grade or qualify a model.

/// Evaluation deliberately loads a hash-validated candidate without activating
/// it. The receipt contains no labels and cannot itself qualify a release.
enum ModernBERTPredictionRunner {
    struct ParityReceipt: Codable, Sendable {
        let schema: String
        let artifactDigest: String
        let swiftPredictionSHA256: String
        let referenceSHA256: String
        let inputIDsEqual: Bool
        let wordsEqual: Bool
        let textHashEqual: Bool
        let maximumLogitError: Double
        let tolerance: Double
        let passed: Bool
    }

    /// Compare a Python predict_episode payload, augmented by the evaluator
    /// with artifact_digest. Refuse to certify outputs from another candidate.
    static func compare(_ receipt: Receipt, referenceData: Data, tolerance: Double = 1e-4) throws -> ParityReceipt {
        guard tolerance.isFinite, tolerance >= 0,
              let reference = try JSONSerialization.jsonObject(with: referenceData) as? [String: Any],
              reference["artifact_digest"] as? String == receipt.artifactDigest,
              let ids = reference["input_ids"] as? [Int],
              let words = reference["words"] as? [[String: Any]],
              let textHash = reference["text_sha256"] as? String else { throw ModernBERTInferenceError.invalidInput }
        let actual = receipt.prediction
        var error = 0.0
        for (name, values) in [("adness_logits", actual.logits.adness), ("start_logits", actual.logits.starts), ("end_logits", actual.logits.ends)] {
            guard let expected = reference[name] as? [Double], expected.count == values.count,
                  expected.allSatisfy(\.isFinite), values.allSatisfy(\.isFinite) else { throw ModernBERTInferenceError.invalidOutput }
            for (a, b) in zip(expected, values) { error = max(error, abs(a - b)) }
        }
        let wordsEqual = words.count == actual.words.count && zip(words, actual.words).allSatisfy { row, word in
            row["text"] as? String == word.text && row["start"] as? Double == word.start &&
            row["end"] as? Double == word.end && row["char_start"] as? Int == word.charStart && row["char_end"] as? Int == word.charEnd
        }
        let idsEqual = ids == actual.tokens.map { Int($0.id) }
        let hashEqual = textHash == actual.textSHA256
        return ParityReceipt(schema: "modernbert-swift-logit-parity-v1", artifactDigest: receipt.artifactDigest,
            swiftPredictionSHA256: receipt.predictionSHA256, referenceSHA256: hash(referenceData),
            inputIDsEqual: idsEqual, wordsEqual: wordsEqual, textHashEqual: hashEqual,
            maximumLogitError: error, tolerance: tolerance,
            passed: idsEqual && wordsEqual && hashEqual && error <= tolerance)
    }

    struct Receipt: Codable, Sendable {
        let schema: String
        let artifactDigest: String
        let modelSHA256: String
        let tokenizerSHA256: String
        let configurationSHA256: String
        let transcriptSHA256: String
        let predictionSHA256: String
        let runtime: String
        let elapsedSeconds: Double
        let prediction: ModernBERTDensePrediction
    }

    static func run(artifactDirectory: URL, transcriptURL: URL, duration: Double? = nil) async throws -> Receipt {
        let artifact = try ModernBERTArtifactLoader.load(at: artifactDirectory, requireQualified: false)
        let bytes = try Data(contentsOf: transcriptURL)
        let transcript = try readTranscript(bytes)
        let adapter = try CoreMLModernBERTModelAdapter(artifact: artifact)
        let start = Date()
        let prediction = try await adapter.densePrediction(for: transcript, episodeDuration: duration)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return Receipt(schema: "modernbert-swift-prediction-v1", artifactDigest: artifact.manifest.artifactDigest,
            modelSHA256: artifact.manifest.model.sha256, tokenizerSHA256: artifact.manifest.tokenizer.sha256,
            configurationSHA256: artifact.manifest.configuration.sha256, transcriptSHA256: hash(bytes),
            predictionSHA256: hash(try encoder.encode(prediction)), runtime: "CoreMLModernBERTModelAdapter/dense-v1",
            elapsedSeconds: Date().timeIntervalSince(start), prediction: prediction)
    }

    /// Accept both the native compact Apple transcript and normalized pipeline
    /// JSON. This reads transcript fields only, with no evaluation label path.
    static func readTranscript(_ data: Data) throws -> [TranscriptSegment] {
        let object = try JSONSerialization.jsonObject(with: data)
        guard let rows = (object as? [String: Any])?["segments"] as? [[String: Any]] ?? object as? [[String: Any]] else {
            throw ModernBERTInferenceError.invalidInput
        }
        func value(_ row: [String: Any], _ long: String, _ short: String) throws -> Double {
            guard let number = row[long] as? NSNumber ?? row[short] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else {
                throw ModernBERTInferenceError.invalidInput
            }
            return number.doubleValue
        }
        func text(_ row: [String: Any]) -> String { row["text"] as? String ?? row["t"] as? String ?? "" }
        return try rows.map { row in
            let words = try (row["words"] as? [[String: Any]] ?? []).map { word in
                TranscriptWord(start: try value(word, "start", "s"), end: try value(word, "end", "e"),
                               text: text(word), confidence: nil)
            }
            return TranscriptSegment(start: try value(row, "start", "s"), end: try value(row, "end", "e"),
                                     text: text(row), words: words)
        }
    }

    private static func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}

struct ModernBERTCandidatePredictionReceipt: Codable, Sendable {
    let schema: String
    let episodeID: String
    let candidateID: String
    let freezeSHA256: String
    let artifactID: String
    let artifactDigest: String
    let asrSHA256: String
    let audioSHA256: String
    let modelSHA256: String
    let tokenizerSHA256: String
    let configurationSHA256: String
    let runtimeSHA256: String
    let runtime: Runtime
    let elapsedSeconds: Double
    let predictionSHA256: String
    let prediction: ModernBERTDensePrediction

    struct Runtime: Codable, Equatable, Sendable {
        let appExecutableSHA256: String
        let bundleIdentifier: String?
        let appVersion: String?
        let osVersion: String
    }

    enum CodingKeys: String, CodingKey {
        case schema, episodeID = "episode_id", candidateID = "candidate_id"
        case freezeSHA256 = "freeze_sha256", artifactID = "artifact_id"
        case artifactDigest = "artifact_digest", asrSHA256 = "asr_sha256"
        case audioSHA256 = "audio_sha256", modelSHA256 = "model_sha256"
        case tokenizerSHA256 = "tokenizer_sha256", configurationSHA256 = "configuration_sha256"
        case runtimeSHA256 = "runtime_sha256", runtime, elapsedSeconds = "elapsed_seconds"
        case predictionSHA256 = "prediction_sha256", prediction
    }
}

struct ModernBERTMeasuredEpisodeParity: Codable, Equatable, Sendable {
    let episodeID: String
    let candidateID: String
    let freezeSHA256: String
    let artifactID: String
    let artifactDigest: String
    let asrSHA256: String
    let audioSHA256: String
    let predictionSHA256: String
    let referenceSHA256: String
    let maximumLogitError: Double
    let tolerance: Double
    let tokenIDsEqual: Bool
    let wordsEqual: Bool
    let textHashesEqual: Bool
    let intervalsEqual: Bool
    let passed: Bool

    enum CodingKeys: String, CodingKey {
        case episodeID = "episode_id", candidateID = "candidate_id"
        case freezeSHA256 = "freeze_sha256", artifactID = "artifact_id"
        case artifactDigest = "artifact_digest", asrSHA256 = "asr_sha256"
        case audioSHA256 = "audio_sha256", predictionSHA256 = "prediction_sha256"
        case referenceSHA256 = "reference_sha256", maximumLogitError = "maximum_logit_error"
        case tolerance, tokenIDsEqual = "token_ids_equal", wordsEqual = "words_equal"
        case textHashesEqual = "text_hashes_equal", intervalsEqual = "intervals_equal", passed
    }
}

struct ModernBERTMeasuredParityReceipt: Codable, Equatable, Sendable {
    let schema: String
    let kind: String
    let candidateID: String
    let freezeSHA256: String
    let artifactID: String
    let artifactDigest: String
    let episodeCount: Int
    let maximumLogitError: Double
    let tolerance: Double
    let tokenIDsEqual: Bool
    let wordsEqual: Bool
    let textHashesEqual: Bool
    let intervalsEqual: Bool
    let passed: Bool
    let episodes: [ModernBERTMeasuredEpisodeParity]

    enum CodingKeys: String, CodingKey {
        case schema, kind, candidateID = "candidate_id", freezeSHA256 = "freeze_sha256"
        case artifactID = "artifact_id", artifactDigest = "artifact_digest"
        case episodeCount = "episode_count", maximumLogitError = "maximum_logit_error"
        case tolerance, tokenIDsEqual = "token_ids_equal", wordsEqual = "words_equal"
        case textHashesEqual = "text_hashes_equal", intervalsEqual = "intervals_equal"
        case passed, episodes
    }
}

/// Runs the exact app-side adapter against an isolated, hash-checked frozen
/// candidate. It never installs the artifact or touches AdModelStore state.
enum ModernBERTCandidateRunner {
    static func run(
        artifactDirectory: URL,
        freezeURL: URL,
        episodeID: String,
        transcriptURL: URL,
        audioURL: URL,
        duration: Double? = nil
    ) async throws -> ModernBERTCandidatePredictionReceipt {
        guard !episodeID.isEmpty else { throw ModernBERTInferenceError.invalidInput }
        let root = artifactDirectory.standardizedFileURL
        let artifact = try ModernBERTArtifactLoader.load(at: root, requireQualified: false)
        let freezeBytes = try Data(contentsOf: freezeURL)
        let freeze = try ModernBERTQualificationCoordinator.verifiedFreeze(freezeBytes)
        guard freeze.candidateID == artifact.manifest.artifactID,
              freeze.episodeIDs.contains(episodeID),
              try ModernBERTQualificationCoordinator.stableRuntimeDigest(at: root) == freeze.runtimeDigest else {
            throw ModernBERTQualificationError.candidateMismatch
        }
        let transcriptBytes = try Data(contentsOf: transcriptURL)
        let audioHash = try hashFile(audioURL)
        let runtime = try runtimeIdentity()
        let adapter = try CoreMLModernBERTModelAdapter(artifact: artifact)
        let transcript = try ModernBERTPredictionRunner.readTranscript(transcriptBytes)
        let started = ContinuousClock.now
        let prediction = try await adapter.densePrediction(for: transcript, episodeDuration: duration)
        let elapsed = Double(started.duration(to: .now).components.seconds) +
            Double(started.duration(to: .now).components.attoseconds) / 1e18
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let predictionHash = sha256(try encoder.encode(prediction))
        let runtimeHash = sha256(try encoder.encode(runtime))
        return ModernBERTCandidatePredictionReceipt(
            schema: "modernbert-shipping-prediction-v1", episodeID: episodeID,
            candidateID: freeze.candidateID, freezeSHA256: freeze.freezeSHA256,
            artifactID: artifact.manifest.artifactID,
            artifactDigest: artifact.manifest.artifactDigest,
            asrSHA256: sha256(transcriptBytes), audioSHA256: audioHash,
            modelSHA256: artifact.manifest.model.sha256,
            tokenizerSHA256: artifact.manifest.tokenizer.sha256,
            configurationSHA256: artifact.manifest.configuration.sha256,
            runtimeSHA256: runtimeHash, runtime: runtime, elapsedSeconds: elapsed,
            predictionSHA256: predictionHash, prediction: prediction)
    }

    /// Predictions are written beside evaluation material, never inside the
    /// frozen candidate. Repeating an identical write is idempotent; a changed
    /// receipt cannot overwrite a prior run. Dry-run performs no filesystem writes.
    @discardableResult
    static func write(
        _ receipt: ModernBERTCandidatePredictionReceipt,
        to destination: URL,
        artifactDirectory: URL,
        dryRun: Bool
    ) throws -> String {
        let root = artifactDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let target = destination.standardizedFileURL
        let resolvedTarget = target.resolvingSymlinksInPath()
        guard !resolvedTarget.path.hasPrefix(root.path + "/"), resolvedTarget != root else {
            throw ModernBERTQualificationError.invalidInput
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(receipt)
        let outputHash = sha256(bytes)
        if dryRun { return outputHash }
        if FileManager.default.fileExists(atPath: target.path) {
            guard try Data(contentsOf: target) == bytes else { throw ModernBERTQualificationError.artifactChanged }
            return outputHash
        }
        try FileManager.default.createDirectory(
            at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: target, options: .atomic)
        return outputHash
    }

    static func compare(
        _ receipt: ModernBERTCandidatePredictionReceipt,
        referenceData: Data,
        tolerance: Double = 1e-4
    ) throws -> ModernBERTMeasuredEpisodeParity {
        guard tolerance.isFinite, tolerance >= 0,
              let reference = try JSONSerialization.jsonObject(with: referenceData) as? [String: Any],
              reference["candidate_id"] as? String == receipt.candidateID,
              reference["freeze_sha256"] as? String == receipt.freezeSHA256,
              (reference["artifact_id"] as? String ?? reference["artifactID"] as? String) == receipt.artifactID,
              (reference["artifact_digest"] as? String ?? reference["artifactDigest"] as? String) == receipt.artifactDigest,
              reference["episode_id"] as? String == receipt.episodeID,
              reference["asr_sha256"] as? String == receipt.asrSHA256,
              reference["audio_sha256"] as? String == receipt.audioSHA256,
              let ids = reference["input_ids"] as? [Int],
              let referenceWords = reference["words"] as? [[String: Any]],
              let referenceTextHash = reference["text_sha256"] as? String else {
            throw ModernBERTInferenceError.invalidInput
        }
        let prediction = receipt.prediction
        var maxError = 0.0
        let pairs: [(String, [Double])] = [
            ("adness_logits", prediction.logits.adness),
            ("start_logits", prediction.logits.starts),
            ("end_logits", prediction.logits.ends)
        ]
        for (key, actual) in pairs {
            guard let expected = reference[key] as? [Double], expected.count == actual.count,
                  expected.allSatisfy(\.isFinite), actual.allSatisfy(\.isFinite) else {
                throw ModernBERTInferenceError.invalidOutput
            }
            for (left, right) in zip(actual, expected) { maxError = max(maxError, abs(left - right)) }
        }
        let idsEqual = ids == prediction.tokens.map { Int($0.id) }
        let wordsEqual = referenceWords.count == prediction.words.count &&
            zip(referenceWords, prediction.words).allSatisfy { row, word in
                row["text"] as? String == word.text && row["start"] as? Double == word.start &&
                    row["end"] as? Double == word.end && row["char_start"] as? Int == word.charStart &&
                    row["char_end"] as? Int == word.charEnd
            }
        let textHashesEqual = referenceTextHash == prediction.textSHA256
        let intervalsEqual = compareIntervals(
            reference["intervals"] as? [[String: Any]], prediction.intervals,
            words: prediction.words, referenceWords: referenceWords)
        let passed = idsEqual && wordsEqual && textHashesEqual && intervalsEqual && maxError <= tolerance
        return ModernBERTMeasuredEpisodeParity(
            episodeID: receipt.episodeID, candidateID: receipt.candidateID,
            freezeSHA256: receipt.freezeSHA256, artifactID: receipt.artifactID,
            artifactDigest: receipt.artifactDigest, asrSHA256: receipt.asrSHA256,
            audioSHA256: receipt.audioSHA256, predictionSHA256: receipt.predictionSHA256,
            referenceSHA256: sha256(referenceData), maximumLogitError: maxError,
            tolerance: tolerance, tokenIDsEqual: idsEqual, wordsEqual: wordsEqual,
            textHashesEqual: textHashesEqual, intervalsEqual: intervalsEqual, passed: passed)
    }

    static func aggregateParity(
        _ measurements: [ModernBERTMeasuredEpisodeParity],
        expectedEpisodeIDs: Set<String>
    ) throws -> ModernBERTMeasuredParityReceipt {
        guard let first = measurements.first, expectedEpisodeIDs.count == 32,
              measurements.count == 32,
              Set(measurements.map(\.episodeID)) == expectedEpisodeIDs,
              measurements.allSatisfy({ $0.candidateID == first.candidateID &&
                  $0.freezeSHA256 == first.freezeSHA256 && $0.artifactID == first.artifactID &&
                  $0.artifactDigest == first.artifactDigest && $0.passed }) else {
            throw ModernBERTInferenceError.invalidOutput
        }
        let maxError = measurements.map(\.maximumLogitError).max() ?? .infinity
        let tolerance = measurements.map(\.tolerance).min() ?? -1
        return ModernBERTMeasuredParityReceipt(
            schema: "modernbert-measured-parity-v1", kind: "modernbert-measured-parity-v1",
            candidateID: first.candidateID, freezeSHA256: first.freezeSHA256,
            artifactID: first.artifactID, artifactDigest: first.artifactDigest,
            episodeCount: measurements.count, maximumLogitError: maxError, tolerance: tolerance,
            tokenIDsEqual: measurements.allSatisfy(\.tokenIDsEqual),
            wordsEqual: measurements.allSatisfy(\.wordsEqual),
            textHashesEqual: measurements.allSatisfy(\.textHashesEqual),
            intervalsEqual: measurements.allSatisfy(\.intervalsEqual),
            passed: measurements.allSatisfy(\.passed) && maxError <= tolerance,
            episodes: measurements.sorted { $0.episodeID < $1.episodeID })
    }

    private static func compareIntervals(
        _ expected: [[String: Any]]?, _ actual: [ModernBERTDetectedInterval],
        words: [ModernBERTWord], referenceWords: [[String: Any]]
    ) -> Bool {
        guard let expected, expected.count == actual.count else { return false }
        return zip(expected, actual).allSatisfy { row, interval in
            guard let start = row["start"] as? Double, let end = row["end"] as? Double,
                  abs(start - interval.start) <= 0.5, abs(end - interval.end) <= 0.5 else {
                return false
            }
            if let firstID = row["first_word_id"] as? String,
               let lastID = row["last_word_id"] as? String,
               let expectedFirst = referenceWords.firstIndex(where: { $0["id"] as? String == firstID }),
               let expectedLast = referenceWords.firstIndex(where: { $0["id"] as? String == lastID }),
               let actualFirst = words.firstIndex(where: { $0.start == interval.start }),
               let actualLast = words.lastIndex(where: { $0.end == interval.end }) {
                return abs(expectedFirst - actualFirst) <= 1 && abs(expectedLast - actualLast) <= 1
            }
            return row["first_word_id"] == nil && row["last_word_id"] == nil
        }
    }

    private static func runtimeIdentity() throws -> ModernBERTCandidatePredictionReceipt.Runtime {
        guard let executable = Bundle.main.executableURL else { throw ModernBERTInferenceError.invalidInput }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let executableHash = try hashFile(executable)
        return .init(appExecutableSHA256: executableHash,
                     bundleIdentifier: Bundle.main.bundleIdentifier,
                     appVersion: version,
                     osVersion: ProcessInfo.processInfo.operatingSystemVersionString)
    }

    private static func hashFile(_ url: URL) throws -> String {
        let resolved = url.standardizedFileURL
        guard resolved.resolvingSymlinksInPath() == resolved else { throw ModernBERTInferenceError.invalidInput }
        let handle = try FileHandle(forReadingFrom: resolved)
        defer { try? handle.close() }
        var digest = SHA256()
        // Drain each autoreleased chunk; see AdModelReleaseLayout.contentSHA256.
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 1_048_576), !data.isEmpty else { return false }
            digest.update(data: data)
            return true
        }) {}
        return digest.finalize().hexString
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).hexString
    }
}

private extension SHA256.Digest {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
#endif
