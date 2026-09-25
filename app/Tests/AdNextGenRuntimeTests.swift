import AdDetectionCore
import AVFoundation
import XCTest
@testable import ListenArc

final class AdNextGenRuntimeTests: XCTestCase {
    func testAudioOnlyEpisodeAndEmptyCleanedOutput() async throws {
        let audio = try silentAudio(seconds: 30)
        defer { try? FileManager.default.removeItem(at: audio) }
        let adapter = SyntheticEpisodeAdapter(cancelAfterPrediction: false, maxRepairs: 0)
        let result = try await AdNextGenPipeline.detect(transcript: [], episodeDuration: 30,
            audioURL: audio, adapter: adapter, allowExperimental: true)
        XCTAssertTrue(result.units.allSatisfy { $0.text.isEmpty && $0.audio["missing"] == 0 })
        XCTAssertEqual(result.skipSpans, [.init(start: 0, end: 30)])
        XCTAssertTrue(result.residualBlocks.isEmpty)
        XCTAssertEqual(result.iterations, 1)
        let calls = await adapter.calls
        XCTAssertEqual(calls, 1, "No model invocation on empty cleaned audio")
        XCTAssertTrue(result.creatives.allSatisfy { $0.type == .unknown })
    }

    func testCancellationAfterInferenceDoesNotReturnOrRepairCuts() async throws {
        let audio = try silentAudio(seconds: 10)
        defer { try? FileManager.default.removeItem(at: audio) }
        let adapter = SyntheticEpisodeAdapter(cancelAfterPrediction: true)
        let task = Task {
            try await AdNextGenPipeline.detect(transcript: [], episodeDuration: 10,
                audioURL: audio, adapter: adapter, allowExperimental: true)
        }
        do { _ = try await task.value; XCTFail("Cancelled inference cannot finish detection") }
        catch is CancellationError { }
        let calls = await adapter.calls
        XCTAssertEqual(calls, 1)
    }

    private func silentAudio(seconds: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "nextgen-silence-\(UUID().uuidString).caf")
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8_000,
                                                channels: 1, interleaved: false))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount(seconds * 8_000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try XCTUnwrap(buffer.floatChannelData?.pointee).initialize(repeating: 0, count: Int(frames))
        try file.write(from: buffer)
        return url
    }

    func testDSPMatchesPythonForKnownPCMAndDoesNotDependOnUnitLength() {
        for seconds in [1, 2] {
            let samples = (0..<(8_000 * seconds)).map { Float(0.2 * sin(2 * .pi * 440 * Double($0) / 8_000)) }
            let values = NextGenAudioFeatureExtractor.features(samples)
            XCTAssertEqual(values["rms"] ?? -1, 0.56568545, accuracy: 0.00001)
            XCTAssertEqual(values["spectral_centroid"] ?? -1, 0.11, accuracy: 0.00001)
            XCTAssertLessThan(values["spectral_flatness"] ?? 1, 0.00001)
        }
    }

    func testReleaseBooleanAloneDoesNotReplaceBoundQualification() throws {
        let config = AdNextGenModelConfig(modelVersion: "unqualified", experimental: false,
            gatePassed: true, labelBasis: "single_reviewer_audio_reviewed")
        XCTAssertThrowsError(try config.validate())
        XCTAssertFalse(config.isReleaseEligible)
    }

    func testAudioExtractorBindsFeaturesAndFingerprintToExactLocalFile() throws {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "nextgen-audio-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 44_100,
            channels: 1, interleaved: false))
        do {
            let file = try AVAudioFile(
                forWriting: url, settings: format.settings,
                commonFormat: .pcmFormatFloat32, interleaved: false)
            let frameCount: AVAudioFrameCount = 88_200
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
            buffer.frameLength = frameCount
            let channel = try XCTUnwrap(buffer.floatChannelData?.pointee)
            for frame in 0..<Int(frameCount) {
                channel[frame] = Float(0.2 * sin(2 * .pi * 440 * Double(frame) / 44_100))
            }
            try file.write(from: buffer)
        }

        let unit = NextGenEvidenceUnit(index: 0, start: 0, end: 2, text: "A short unit")
        let enriched = try NextGenAudioFeatureExtractor.attach(to: [unit], from: url)
        let evidence = try XCTUnwrap(enriched.first)
        XCTAssertEqual(evidence.audio["feature_version"], 1)
        XCTAssertEqual(evidence.audio["missing"], 0)
        XCTAssertGreaterThan(evidence.audio["rms"] ?? 0, 0)
        XCTAssertNotNil(evidence.audio["spectral_centroid"])
        XCTAssertEqual(evidence.audioFingerprint.count, 16)
    }

    func testExperimentalConfigurationCannotClaimReleaseWithoutPassedGate() async throws {
        let config = AdNextGenModelConfig(
            modelVersion: "experimental-test", experimental: true,
            gatePassed: false, labelBasis: "single_reviewer_audio_reviewed")
        try config.validate()
        XCTAssertFalse(config.isReleaseEligible)
        do {
            _ = try await AdNextGenPipeline.detect(
                transcript: [], episodeDuration: 60, audioURL: URL(fileURLWithPath: "/missing"),
                adapter: RejectingNextGenAdapter(config: config))
            XCTFail("An experimental single-reviewer artifact must stay behind the explicit gate.")
        } catch AdNextGenModelAdapterError.releaseGateFailed(let basis) {
            XCTAssertEqual(basis, "single_reviewer_audio_reviewed")
        }
    }

    func testStagedCoreMLArtifactRunsThroughAppPipelineWhenProvided() async throws {
        guard let artifactPath = ProcessInfo.processInfo.environment["AD_NEXTGEN_COREML_EXPORT_PATH"],
              !artifactPath.isEmpty, !artifactPath.hasPrefix("$(") else {
            throw XCTSkip("Set AD_NEXTGEN_COREML_EXPORT_PATH to run the staged Core ML integration test.")
        }
        let duration = 9.0
        let audioURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "nextgen-staged-runtime-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: audioURL) }
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 44_100,
            channels: 1, interleaved: false))
        do {
            let file = try AVAudioFile(
                forWriting: audioURL, settings: format.settings,
                commonFormat: .pcmFormatFloat32, interleaved: false)
            let frameCount: AVAudioFrameCount = 44_100 * 9
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount))
            buffer.frameLength = frameCount
            let channel = try XCTUnwrap(buffer.floatChannelData?.pointee)
            for frame in 0..<Int(frameCount) {
                channel[frame] = Float(0.15 * sin(2 * .pi * 330 * Double(frame) / 44_100))
            }
            try file.write(from: buffer)
        }

        let transcript = [
            ListenArc.TranscriptSegment(start: 0, end: 3, text: "Welcome back to the show."),
            ListenArc.TranscriptSegment(start: 3, end: 6, text: "This episode is sponsored by Example Company."),
            ListenArc.TranscriptSegment(start: 6, end: 9, text: "Now let's return to the conversation."),
        ]
        let adapter = try CoreMLAdNextGenModelAdapter(
            directory: URL(fileURLWithPath: artifactPath, isDirectory: true))
        XCTAssertTrue(adapter.isCalibrated, "A corrected runtime bundle must carry its calibration.")
        let fixtureURL = URL(fileURLWithPath: artifactPath).appending(path: "runtime-fixture.json")
        let fixtureDecoder = JSONDecoder()
        fixtureDecoder.keyDecodingStrategy = .convertFromSnakeCase
        let fixture = try fixtureDecoder.decode(RuntimeContractFixture.self, from: Data(contentsOf: fixtureURL))
        let tokenizer = try WordPiece(vocabularyURL: URL(fileURLWithPath: artifactPath).appending(path: "vocab.txt"), bertCompatible: true)
        let tokens = fixture.units.map { tokenizer.encode($0.text) }
        for index in fixture.units.indices {
            let context = CoreMLAdNextGenModelAdapter.contextTokens(for: index, units: fixture.units,
                tokenized: tokens, secondsEachSide: fixture.contextSeconds)
            XCTAssertEqual(context.ids, fixture.tokenIds[index], "Python/Swift token mismatch at \(index)")
            XCTAssertEqual(context.pooling, fixture.poolingMasks[index])
            let features = CoreMLAdNextGenModelAdapter.featureRow(unit: fixture.units[index], index: index,
                units: fixture.units, duration: fixture.duration)
            XCTAssertEqual(features.count, fixture.features[index].count)
            for (actual, expected) in zip(features, fixture.features[index]) {
                XCTAssertEqual(Double(actual), expected, accuracy: 0.000001)
            }
        }
        let fixturePrediction = try await adapter.prediction(for: fixture.units, episodeDuration: fixture.duration)
        for index in fixture.units.indices {
            let l = fixturePrediction.local[index], t = fixturePrediction.temporal[index]
            let probabilities = [l.adness, l.paidness, l.skipability, l.adStart, l.adEnd,
                t.adness, t.paidness, t.adStart, t.adEnd, t.bridge, t.breakMembership,
                try XCTUnwrap(t.skipability)]
            XCTAssertEqual(probabilities.count, fixture.probabilities[index].count)
            for (head, pair) in zip(probabilities, fixture.probabilities[index]).enumerated() {
                let (actual, rawExpected) = pair
                // Old component fixtures predate the supervision mask.
                let expected = head == 9 && !adapter.config.supportedHeads.contains("bridge") ? 0 : rawExpected
                XCTAssertEqual(actual, expected, accuracy: fixture.probabilityTolerance,
                    "Python/Swift calibrated head mismatch at unit \(index)")
            }
        }
        try adapter.config.validate()
        let coreTranscript = transcript.map {
            AdDetectionCore.TranscriptSegment(start: $0.start, end: $0.end, text: $0.text)
        }
        let transcriptUnits = NextGenEvidenceBuilder.build(coreTranscript, duration: duration)
        XCTAssertEqual(transcriptUnits.count, 3, "The fixture must produce three dense evidence units.")
        let audioUnits = try NextGenAudioFeatureExtractor.attach(to: transcriptUnits, from: audioURL)
        XCTAssertEqual(audioUnits.count, transcriptUnits.count)
        do {
            let prediction = try await adapter.prediction(for: audioUnits, episodeDuration: duration)
            XCTAssertEqual(prediction.units.count, audioUnits.count)
            XCTAssertEqual(prediction.local.count, audioUnits.count)
            XCTAssertEqual(prediction.temporal.count, audioUnits.count)
        } catch {
            XCTFail("Direct Core ML inference failed before pipeline decoding: \(String(reflecting: error))")
            throw error
        }
        let result = try await AdNextGenPipeline.detect(
            transcript: transcript,
            episodeDuration: duration,
            audioURL: audioURL,
            adapter: adapter,
            allowExperimental: true)

        XCTAssertEqual(result.units.count, 3)
        XCTAssertEqual(result.local.count, result.units.count)
        XCTAssertEqual(result.temporal.count, result.units.count)
        XCTAssertTrue(result.local.allSatisfy { evidence in
            evidence.adness.isFinite && evidence.paidness.isFinite && evidence.skipability.isFinite
                && evidence.adStart.isFinite && evidence.adEnd.isFinite
        })
        XCTAssertFalse(adapter.config.isReleaseEligible)
    }
}

private actor SyntheticEpisodeAdapter: AdNextGenModelAdapter {
    nonisolated let config: AdNextGenModelConfig
    nonisolated var version: String { config.modelVersion }
    nonisolated let isCalibrated = true
    let cancelAfterPrediction: Bool
    private(set) var calls = 0
    init(cancelAfterPrediction: Bool, maxRepairs: Int = 2) {
        self.cancelAfterPrediction = cancelAfterPrediction
        self.config = AdNextGenModelConfig(modelVersion: "synthetic", labelBasis: "luna_transcript_reviewed",
            postCutIterations: maxRepairs, targetContract: "known-duration-v2")
    }
    func prediction(for units: [NextGenEvidenceUnit], episodeDuration: Double,
                    progress: (@Sendable (Double) -> Void)?) async throws -> AdNextGenModelPrediction {
        calls += 1
        if cancelAfterPrediction { withUnsafeCurrentTask { $0?.cancel() } }
        return AdNextGenModelPrediction(units: units,
            local: units.map { _ in .init(adness: 0.99, paidness: 0.99, skipability: 0.99,
                adStart: 0.01, adEnd: 0.01, adType: .paidProduced) },
            temporal: units.indices.map { i in .init(adness: 0.99, paidness: 0.99,
                adStart: i == 0 ? 0.99 : 0.01, adEnd: i == units.count - 1 ? 0.99 : 0.01,
                breakMembership: 0.99, bridge: 0.99, skipability: 0.99) },
            version: version, calibrated: true)
    }
}

private struct RuntimeContractFixture: Decodable {
    let duration: Double
    let contextSeconds: Double
    let units: [NextGenEvidenceUnit]
    let tokenIds: [[Int32]]
    let poolingMasks: [[Int32]]
    let features: [[Double]]
    let probabilities: [[Double]]
    let probabilityTolerance: Double
}

private struct RejectingNextGenAdapter: AdNextGenModelAdapter {
    let config: AdNextGenModelConfig
    var version: String { config.modelVersion }
    var isCalibrated: Bool { false }

    func prediction(
        for units: [NextGenEvidenceUnit], episodeDuration: Double,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> AdNextGenModelPrediction {
        throw AdNextGenModelAdapterError.invalidEvidenceLengths
    }
}
