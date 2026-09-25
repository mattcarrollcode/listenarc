import AdDetectionCore
import AVFoundation
import Darwin
import XCTest
@testable import ListenArc

/// The parent exporter supplies a hash-bound Python full-episode fixture next
/// to the component export. Absence is an explicit skip, never parity evidence.
final class AdNextGenEpisodeParityTests: XCTestCase {
    func testShortPCMMatchesPythonDSPV1WithoutVersionRename() {
        // Python nextgen.audio._unit_features(float32([1]), 8000), NumPy 2.2.6:
        // flatness=0.9999997019767761, music=0.6499990658895514,
        // fingerprint=16 zeroes. This pins the actual short-frame DSP behavior;
        // the model feature_contract remains independent of the audio DSP tag.
        let current = NextGenAudioFeatureExtractor.features([1])
        XCTAssertEqual(current["spectral_flatness"] ?? -1, 0.9999997019767761, accuracy: 0.001)
        XCTAssertEqual(current["music_likelihood"] ?? -1, 0.6499990658895514, accuracy: 0.001)
    }

    func testPythonProjectionSchemaDecodesWithoutCoreML() throws {
        // Synthetic serialization coverage only; not an episode/parity claim.
        let data = Data(#"""
        {"units":[{"index":0,"start":1,"end":4,"text":"test","source_indices":[7],
          "words":[{"text":"test","start":1,"end":4,"confidence":0.9}],
          "audio":{"missing":0,"feature_version":1},"audio_fingerprint":[0.1],"quality":{}}],
         "local":[{"adness":0.9,"paidness":0.8,"skipability":0.7,"ad_start":0.6,"ad_end":0.5,
          "ad_type":"unknown","sponsor":null,"repeat_match":0,"type_scores":{"unknown":1},"entity_scores":{}}],
         "temporal":[{"adness":0.9,"paidness":0.8,"skipability":0.7,"ad_start":0.6,"ad_end":0.5,
          "break_membership":0.9,"bridge":0,"type_scores":{"unknown":1},"entity_scores":{}}],
         "creatives":[{"id":"creative-0","start":1,"end":4,"type":"unknown","sponsor":null,
          "confidence":0.9,"start_confidence":0.6,"end_confidence":0.5,"unit_indices":[0]}],
         "blocks":[{"id":"block-1-1000","start":1,"end":4,"confidence":0.9,"skip_confidence":0.8,
          "creativeIDs":["creative-0"],"bridge_units":[],"abstained":false}],
         "skip_spans":[{"start":1,"end":4}],"rejected":["low_interval_confidence:creative-0"],
         "residual_blocks":[],"iterations":0,"diagnostics":{}}
        """#.utf8)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let result = try decoder.decode(NextGenDetectionResult.self, from: data)
        XCTAssertEqual(result.units[0].sourceIndices, [7])
        XCTAssertEqual(result.creatives[0].unitIndices, [0])
        XCTAssertEqual(result.blocks[0].creativeIDs, ["creative-0"])
        XCTAssertEqual(result.skipSpans, [.init(start: 1, end: 4)])
        XCTAssertEqual(result.local[0].adType, .unknown)
        XCTAssertEqual(result.temporal[0].bridge, 0)
        let transcript = try decoder.decode([ListenArc.TranscriptSegment].self, from: Data(#"""
        [{"start":1,"end":4,"text":"test","words":[{"s":1,"e":4,"t":"test","c":0.9}]}]
        """#.utf8))
        XCTAssertEqual(transcript[0].words?[0].text, "test")
        XCTAssertEqual(transcript[0].words?[0].confidence, 0.9)
    }

    func testFullEpisodePythonAppParityAtEveryPass() async throws {
        let input = try Self.loadFixture()
        let adapter = try CoreMLAdNextGenModelAdapter(directory: input.directory)
        try await run(input, adapter: adapter)
    }

    private func run(_ input: Input, adapter: any AdNextGenModelAdapter) async throws {
        let fixture = input.fixture
        let passes = Passes()
        let started = ContinuousClock.now
        let result = try await AdNextGenPipeline.detect(
            transcript: fixture.transcript, episodeDuration: fixture.duration,
            audioURL: input.audioURL, adapter: adapter, allowExperimental: true,
            trace: { passes.append($0) })
        let measured = passes.values
        XCTAssertFalse(measured.isEmpty)
        XCTAssertEqual(measured.count, fixture.passes.count, "Post-cut iteration count must match Python")
        for (actual, expected) in zip(measured, fixture.passes) {
            XCTAssertEqual(actual.iteration, expected.iteration)
            compare(actual.decoded, expected.decoded, fixture: fixture)
            compare(actual.refined, expected.refined, fixture: fixture)
        }
        compare(result, fixture.result, fixture: fixture)
        let attachment = XCTAttachment(data: try JSONEncoder().encode(measured), uniformTypeIdentifier: "public.json")
        attachment.name = "nextgen-full-episode-passes"
        attachment.lifetime = .keepAlways
        add(attachment)
        var usage = rusage()
        let peak = getrusage(RUSAGE_SELF, &usage) == 0 ? Double(usage.ru_maxrss) / 1_048_576 : -1
        #if targetEnvironment(simulator)
        let scope = "simulator-only"
        #else
        let scope = "physical-device"
        #endif
        print("NEXTGEN_EPISODE scope=\(scope) version=\(adapter.version) duration=\(fixture.duration) elapsed=\(started.duration(to: .now)) peak_process_rss_mb=\(peak) passes=\(measured.count)")
    }

    static func fixtureDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundled: URL? = Bundle(for: AdNextGenEpisodeParityTests.self)
            .url(forResource: "NextGenRuntimeFixture", withExtension: "bundle")
    ) throws -> URL {
        if let path = environment["AD_NEXTGEN_COREML_EXPORT_PATH"], !path.isEmpty, !path.hasPrefix("$(") {
            // Explicit overrides must never silently select a different bundle.
            guard path.hasPrefix("/") else { throw AdNextGenModelAdapterError.invalidConfiguration }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        guard let bundled else {
            throw XCTSkip("Stage NextGenRuntimeFixture.bundle in test resources or supply AD_NEXTGEN_COREML_EXPORT_PATH.")
        }
        return bundled
    }

    func testFixtureDirectoryUsesTestBundleButNeverHidesAnExplicitOverride() throws {
        let bundled = URL(fileURLWithPath: "/test/NextGenRuntimeFixture.bundle")
        XCTAssertEqual(try Self.fixtureDirectory(environment: [:], bundled: bundled), bundled)
        XCTAssertEqual(try Self.fixtureDirectory(environment: ["AD_NEXTGEN_COREML_EXPORT_PATH": "$(AD_NEXTGEN_COREML_EXPORT_PATH)"], bundled: bundled), bundled)
        XCTAssertEqual(try Self.fixtureDirectory(environment: ["AD_NEXTGEN_COREML_EXPORT_PATH": "/explicit/missing"], bundled: bundled).path, "/explicit/missing")
        XCTAssertThrowsError(try Self.fixtureDirectory(environment: ["AD_NEXTGEN_COREML_EXPORT_PATH": "relative"], bundled: bundled))
        XCTAssertThrowsError(try Self.fixtureDirectory(environment: [:], bundled: nil))
    }

    static func loadFixture() throws -> Input {
        let directory = try fixtureDirectory()
        let artifact = try AdNextGenArtifact(directory: directory)
        guard artifact.report.assetSha256?["full-episode-fixture.json"] != nil else {
            throw XCTSkip("Candidate has no bound full-episode-fixture.json; component smoke tests are insufficient.")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let fixture = try decoder.decode(Fixture.self,
            from: Data(contentsOf: directory.appending(path: "full-episode-fixture.json")))
        guard fixture.schema == 1, fixture.source == "python", fixture.fullEpisode,
              !fixture.episodeId.isEmpty, fixture.duration.isFinite, fixture.duration > 0,
              !fixture.passes.isEmpty, fixture.packageSha256 == artifact.report.packageSha256,
              fixture.targetContract == artifact.report.targetContract,
              Set(fixture.supportedHeads) == Set(artifact.report.supportedHeads ?? []),
              fixture.deliveryStyleSupervision == artifact.report.deliveryStyleSupervision,
              fixture.provenance.checkpointSha256 == artifact.report.checkpointSha256,
              fixture.provenance.backboneFingerprint == artifact.report.backboneFingerprint,
              fixture.provenance.calibrationSha256 == artifact.report.assetSha256?["calibration.json"],
              fixture.provenance.parentExportReportSha256 == artifact.report.assetSha256?["parent-export-report.json"],
              fixture.provenance.split == "development", fixture.provenance.developmentRole == "selection",
              !fixture.provenance.humanTestAccess else { throw AdNextGenModelAdapterError.invalidConfiguration }
        // Fixed ceilings prevent fixtures from masking parity failures through
        // arbitrarily permissive tolerances. Float32 DSP is compared separately.
        guard (0...0.002).contains(fixture.probabilityTolerance),
              (0...0.0001).contains(fixture.timeTolerance), (0...0.001).contains(fixture.featureTolerance),
              !fixture.audioFile.isEmpty, !fixture.audioFile.contains("/"), fixture.audioFile != ".", fixture.audioFile != ".." else {
            throw AdNextGenModelAdapterError.invalidConfiguration
        }
        let audioURL = directory.appending(path: fixture.audioFile)
        guard try AdModelReleaseLayout.contentSHA256(audioURL) == fixture.audioSha256 else {
            throw AdModelReleaseError.hashMismatch
        }
        let file = try AVAudioFile(forReading: audioURL)
        guard abs(Double(file.length) / file.processingFormat.sampleRate - fixture.duration) <= 0.05 else {
            throw AdNextGenModelAdapterError.invalidConfiguration
        }
        return Input(directory: directory, audioURL: audioURL, fixture: fixture, report: artifact.report)
    }

    private func compare(_ actual: NextGenDetectionResult, _ expected: NextGenDetectionResult, fixture: Fixture) {
        XCTAssertEqual(actual.units.count, expected.units.count)
        for (a, b) in zip(actual.units, expected.units) {
            XCTAssertEqual(a.index, b.index); XCTAssertEqual(a.sourceIndices, b.sourceIndices)
            XCTAssertEqual(a.text, b.text); XCTAssertEqual(a.words, b.words)
            XCTAssertEqual(a.start, b.start, accuracy: fixture.timeTolerance)
            XCTAssertEqual(a.end, b.end, accuracy: fixture.timeTolerance)
            compare(a.audio, b.audio, tolerance: fixture.featureTolerance)
            XCTAssertEqual(a.audioFingerprint.count, b.audioFingerprint.count)
            for (x, y) in zip(a.audioFingerprint, b.audioFingerprint) { XCTAssertEqual(x, y, accuracy: fixture.featureTolerance) }
            compare(a.quality, b.quality, tolerance: fixture.featureTolerance)
        }
        XCTAssertEqual(actual.local.count, expected.local.count)
        for (a, b) in zip(actual.local, expected.local) {
            for (x, y) in zip([a.adness, a.paidness, a.skipability, a.adStart, a.adEnd, a.repeatMatch],
                              [b.adness, b.paidness, b.skipability, b.adStart, b.adEnd, b.repeatMatch]) {
                XCTAssertEqual(x, y, accuracy: fixture.probabilityTolerance)
            }
            XCTAssertEqual(a.adType, b.adType); XCTAssertEqual(a.sponsor, b.sponsor)
            compare(a.typeScores, b.typeScores, tolerance: fixture.probabilityTolerance)
            compare(a.entityScores, b.entityScores, tolerance: fixture.probabilityTolerance)
        }
        XCTAssertEqual(actual.temporal.count, expected.temporal.count)
        for (a, b) in zip(actual.temporal, expected.temporal) {
            XCTAssertEqual(a.skipability == nil, b.skipability == nil)
            for (x, y) in zip([a.adness, a.paidness, a.adStart, a.adEnd, a.bridge, a.breakMembership, a.skipability ?? 0],
                              [b.adness, b.paidness, b.adStart, b.adEnd, b.bridge, b.breakMembership, b.skipability ?? 0]) {
                XCTAssertEqual(x, y, accuracy: fixture.probabilityTolerance)
            }
            compare(a.typeScores, b.typeScores, tolerance: fixture.probabilityTolerance)
            compare(a.entityScores, b.entityScores, tolerance: fixture.probabilityTolerance)
        }
        XCTAssertEqual(actual.skipSpans.count, expected.skipSpans.count)
        for (a, b) in zip(actual.skipSpans, expected.skipSpans) {
            XCTAssertEqual(a.start, b.start, accuracy: fixture.timeTolerance)
            XCTAssertEqual(a.end, b.end, accuracy: fixture.timeTolerance)
        }
        compareBlocks(actual.blocks, expected.blocks, fixture: fixture)
        compareBlocks(actual.residualBlocks, expected.residualBlocks, fixture: fixture)
        XCTAssertEqual(actual.creatives.count, expected.creatives.count)
        for (a, b) in zip(actual.creatives, expected.creatives) {
            XCTAssertEqual(a.id, b.id); XCTAssertEqual(a.type, b.type)
            XCTAssertEqual(a.sponsor, b.sponsor); XCTAssertEqual(a.unitIndices, b.unitIndices)
            XCTAssertEqual(a.start, b.start, accuracy: fixture.timeTolerance)
            XCTAssertEqual(a.end, b.end, accuracy: fixture.timeTolerance)
            XCTAssertEqual(a.confidence, b.confidence, accuracy: fixture.probabilityTolerance)
            XCTAssertEqual(a.startConfidence, b.startConfidence, accuracy: fixture.probabilityTolerance)
            XCTAssertEqual(a.endConfidence, b.endConfidence, accuracy: fixture.probabilityTolerance)
        }
        XCTAssertEqual(actual.rejected, expected.rejected)
        XCTAssertEqual(actual.iterations, expected.iterations)
    }

    private func compareBlocks(_ actual: [NextGenBlock], _ expected: [NextGenBlock], fixture: Fixture) {
        XCTAssertEqual(actual.count, expected.count)
        for (a, b) in zip(actual, expected) {
            XCTAssertEqual(a.id, b.id); XCTAssertEqual(a.creativeIDs, b.creativeIDs)
            XCTAssertEqual(a.bridgeUnits, b.bridgeUnits); XCTAssertEqual(a.abstained, b.abstained)
            XCTAssertEqual(a.start, b.start, accuracy: fixture.timeTolerance)
            XCTAssertEqual(a.end, b.end, accuracy: fixture.timeTolerance)
            XCTAssertEqual(a.confidence, b.confidence, accuracy: fixture.probabilityTolerance)
            XCTAssertEqual(a.skipConfidence, b.skipConfidence, accuracy: fixture.probabilityTolerance)
        }
    }

    private func compare(_ a: [String: Double], _ b: [String: Double], tolerance: Double) {
        XCTAssertEqual(Set(a.keys), Set(b.keys))
        for key in a.keys { XCTAssertEqual(a[key]!, b[key] ?? .nan, accuracy: tolerance, key) }
    }

    struct Input { let directory: URL; let audioURL: URL; let fixture: Fixture; let report: NextGenExportReport }
    struct Fixture: Decodable {
        let schema: Int
        let source: String
        let fullEpisode: Bool
        let episodeId: String
        let duration: Double
        let audioFile: String
        let audioSha256: String
        let packageSha256: [String: String]
        let probabilityTolerance: Double
        let timeTolerance: Double
        let featureTolerance: Double
        let targetContract: String
        let supportedHeads: [String]
        let deliveryStyleSupervision: Bool
        let provenance: Provenance
        let transcript: [ListenArc.TranscriptSegment]
        let passes: [AdNextGenPipelinePass]
        let result: NextGenDetectionResult
    }
    struct Provenance: Decodable {
        let checkpointSha256: String
        let backboneFingerprint: String
        let calibrationSha256: String
        let parentExportReportSha256: String
        let split: String
        let developmentRole: String
        let humanTestAccess: Bool
    }
    private final class Passes: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [AdNextGenPipelinePass] = []
        func append(_ pass: AdNextGenPipelinePass) { lock.withLock { storage.append(pass) } }
        var values: [AdNextGenPipelinePass] { lock.withLock { storage } }
    }
}
