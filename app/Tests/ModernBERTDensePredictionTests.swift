import AdDetectionCore
import CryptoKit
import Foundation
import XCTest
@testable import ListenArc

final class ModernBERTDensePredictionTests: XCTestCase {
    func testCoreMLWindowInputsMatchPythonSpecialsOverlapAndPadding() throws {
        let tokens = (10..<22).map { ModernBERTToken(id: Int32($0), start: $0 - 10, end: $0 - 9) }
        let windows = try ModernBERTDenseInference.windows(tokenCount: tokens.count, size: 6, overlap: 2)
        let middle = try ModernBERTTextWindowing.modelInput(tokens: tokens, window: windows[1],
            sequenceLength: 8, clsID: 50281, sepID: 50282, padID: 50283)
        XCTAssertEqual(middle.ids, [50281, 14, 15, 16, 17, 18, 19, 50282])
        XCTAssertEqual(middle.mask, Array(repeating: 1, count: 8))
        XCTAssertEqual(middle.positions, Array(0..<8).map(Int32.init))

        let short = try XCTUnwrap(ModernBERTDenseInference.windows(tokenCount: 3, size: 6, overlap: 2).first)
        let padded = try ModernBERTTextWindowing.modelInput(tokens: Array(tokens.prefix(3)), window: short,
            sequenceLength: 8, clsID: 50281, sepID: 50282, padID: 50283)
        XCTAssertEqual(padded.ids, [50281, 10, 11, 12, 50282, 50283, 50283, 50283])
        XCTAssertEqual(padded.mask, [1, 1, 1, 1, 1, 0, 0, 0])
        XCTAssertEqual(padded.positions, [0, 1, 2, 3, 4, 0, 0, 0])
    }

    func testSemiMarkovMatchesPythonBoundaryPriorGapAndLengthFixtures() throws {
        // These expected spans were generated with text_ads.decode.semi_markov.
        func config(boundary: Double = 0, duration: Double = 0, maxWords: Int = 700) -> ModernBERTSemiMarkovConfig {
            ModernBERTSemiMarkovConfig(mode: "semi_markov", threshold: 0, temperature: 1,
                boundaryWeight: boundary, durationWeight: duration, segmentPenalty: 1,
                minSeconds: 0.1, maxSeconds: 300, maxWords: maxWords, maxGapSeconds: 2)
        }
        func words(_ times: [(Double, Double)]) -> [ModernBERTWord] {
            times.enumerated().map { i, item in
                ModernBERTWord(text: "w\(i)", start: item.0, end: item.1,
                    charStart: i * 3, charEnd: i * 3 + 2, wordID: "w\(i)", segmentIndex: i)
            }
        }
        func spans(_ words: [ModernBERTWord], ad: [Double], starts: [Double], ends: [Double],
                   config: ModernBERTSemiMarkovConfig, prior: ModernBERTDurationPrior? = nil) throws -> [(Double, Double)] {
            try ModernBERTSemiMarkovDecoder.decode(words: words,
                logits: .init(adness: ad, starts: starts, ends: ends), config: config, prior: prior)
                .map { ($0.start, $0.end) }
        }
        let regular = words([(0, 1), (1, 2), (2, 3), (3, 4)])
        let boundary = try spans(regular, ad: [-1, 0.2, -2, 0.2],
            starts: [8, 0, 0, 5], ends: [0, 8, 0, 5], config: config(boundary: 0.5))
        XCTAssertEqual(boundary.map(\.0), [0, 3])
        XCTAssertEqual(boundary.map(\.1), [2, 4])
        let prior = ModernBERTDurationPrior(logMean: log(2), logSD: 0.5, count: 12)
        let priorSpans = try spans(regular, ad: [2, 2, -4, 2], starts: [0, 0, 0, 0],
            ends: [0, 0, 0, 0], config: config(duration: 1), prior: prior)
        XCTAssertEqual(priorSpans.map(\.0), [0, 3])
        XCTAssertEqual(priorSpans.map(\.1), [2, 4])
        let acrossGap = words([(0, 1), (1, 2), (10, 11), (11, 12)])
        let gapSpans = try spans(acrossGap, ad: [3, 3, 3, 3], starts: [0, 0, 0, 0],
            ends: [0, 0, 0, 0], config: config())
        XCTAssertEqual(gapSpans.map(\.0), [0, 10])
        XCTAssertEqual(gapSpans.map(\.1), [2, 12])
        let five = words((0..<5).map { (Double($0), Double($0 + 1)) })
        let bounded = try spans(five, ad: [3, 3, 3, 3, 3], starts: [0, 0, 0, 0, 0],
            ends: [0, 0, 0, 0, 0], config: config(maxWords: 2))
        XCTAssertEqual(bounded.map(\.0), [0, 2, 4])
        XCTAssertEqual(bounded.map(\.1), [2, 4, 5])
    }

    func testBodyWindowTailAndFirstSubwordFusionMatchPython() throws {
        let windows = try ModernBERTDenseInference.windows(tokenCount: 12, size: 6, overlap: 2)
        XCTAssertEqual(windows.map(\.start), [0, 4, 6])
        XCTAssertEqual(windows.map(\.end), [6, 10, 12])
        // Word 0 occupies tokens 0 and 1; Python uses only token 0.
        // Word 1's first token 5 appears in windows 0 and 1 with depths 2 and 3.
        let alignment: [Int?] = [0, 0, 0, 0, 0, 1, 1, 1, 1, 1, 1, 1]
        let outputs = [
            ModernBERTLogits(adness: [10, 999, 0, 0, 0, 2], starts: [0, 0, 0, 0, 0, 2], ends: [0, 0, 0, 0, 0, 2]),
            ModernBERTLogits(adness: [0, 8, 0, 0, 0, 0], starts: [0, 8, 0, 0, 0, 0], ends: [0, 8, 0, 0, 0, 0]),
            ModernBERTLogits(adness: [0, 0, 0, 0, 0, 0], starts: [0, 0, 0, 0, 0, 0], ends: [0, 0, 0, 0, 0, 0])
        ]
        let result = try ModernBERTTextWindowing.reconcile(
            windows: windows, outputs: outputs, tokenCount: 12, alignment: alignment, wordCount: 2)
        XCTAssertEqual(result.adness[0], 10)
        XCTAssertEqual(result.adness[1], 5.6, accuracy: 0.000001)
        XCTAssertEqual(result.starts[1], 5.6, accuracy: 0.000001)
    }

    func testSemiMarkovUsesObservedEdgesAndContentWinsTies() throws {
        let config = try JSONDecoder().decode(ModernBERTSemiMarkovConfig.self,
            from: Data(#"{"mode":"semi_markov","threshold":0,"temperature":1,"boundary_weight":0,"duration_weight":0,"segment_penalty":2,"min_seconds":0.1,"max_seconds":300,"max_words":700,"max_gap_seconds":3}"#.utf8))
        let words = (0..<4).map { index in
            ModernBERTWord(text: "w\(index)", start: Double(index), end: Double(index + 1),
                charStart: index * 3, charEnd: index * 3 + 2,
                wordID: "w\(index)", segmentIndex: index)
        }
        let logits = ModernBERTLogits(adness: [5, 5, -10, 5], starts: [0, 0, 0, 0], ends: [0, 0, 0, 0])
        let spans = try ModernBERTSemiMarkovDecoder.decode(
            words: words, logits: logits, config: config, prior: nil)
        XCTAssertEqual(spans.map(\.start), [0, 3])
        XCTAssertEqual(spans.map(\.end), [2, 4])
        let tied = try ModernBERTSemiMarkovDecoder.decode(words: Array(words.prefix(1)),
            logits: .init(adness: [2], starts: [0], ends: [0]), config: config,
            prior: nil)
        XCTAssertTrue(tied.isEmpty)
    }

    func testWordsPreserveLeadingSpacesAndUnicodeScalarOffsets() throws {
        let bytes = Data(#"{"segments":[{"start":0,"end":3,"text":"unused","words":[{"s":0,"e":1,"t":"💖"},{"s":1,"e":2,"t":" café"},{"s":2,"e":3,"t":" "}]}]}"#.utf8)
        let transcript = try ModernBERTPredictionRunner.readTranscript(bytes)
        let result = try ModernBERTTranscriptBuilder.build(transcript)
        XCTAssertEqual(result.text, "💖  café")
        XCTAssertEqual(result.words.map(\.charStart), [0, 2])
        XCTAssertEqual(result.words.map(\.charEnd), [1, 7])
        XCTAssertEqual(result.words.map(\.wordID), ["s0:w0", "s0:w1"])
    }

    func testPhraseFallbackOnlyWhenNoWordTimedRowsExist() throws {
        let first = ListenArc.TranscriptSegment(start: 0, end: 2, text: "first")
        let second = ListenArc.TranscriptSegment(start: 2, end: 3, text: "second",
            words: [.init(start: 2, end: 3, text: "second", confidence: nil)])
        XCTAssertEqual(try ModernBERTTranscriptBuilder.build([first, second]).text, "second")
        XCTAssertEqual(try ModernBERTTranscriptBuilder.build([first]).text, "first")
    }

    func testRuntimeConfigurationRejectsIncompatibleWindowAndTemperature() throws {
        let decoder = JSONDecoder()
        let bad = try decoder.decode(ModernBERTRuntimeConfig.self, from: Data(#"{"overlapTokens":512,"calibrationTemperature":0}"#.utf8))
        XCTAssertThrowsError(try bad.resolved(sequenceLength: 2048))
        let valid = try decoder.decode(ModernBERTRuntimeConfig.self, from: Data(#"{"schemaVersion":1,"pretrainedRevision":"8949b909ec900327062f0ebf497f51aef5e6f0c8","maxSequenceLength":2048,"overlapTokens":512,"calibrationTemperature":2,"calibrated":true,"decoder":{"mode":"semi_markov","threshold":0,"temperature":2,"boundary_weight":0.25,"duration_weight":0.15,"segment_penalty":2,"min_seconds":0.1,"max_seconds":300,"max_words":700,"max_gap_seconds":3}}"#.utf8))
        let config = try valid.resolved(sequenceLength: 2048)
        XCTAssertEqual(config.overlap, 512)
        XCTAssertEqual(config.temperature, 2)
        XCTAssertEqual(config.decoder.maxGapSeconds, 3)
        XCTAssertThrowsError(try valid.resolved(sequenceLength: 1024))
        XCTAssertFalse(config.timed)
    }

    func testRuntimeConfigurationTimingSchemaMustMatchThisBuild() throws {
        func resolve(schema: Int, time: String?) throws -> Bool {
            let fields = time.map { #","timeFeatures":"# + $0 } ?? ""
            let json = #"{"schemaVersion":"# + "\(schema)" + #","pretrainedRevision":"8949b909ec900327062f0ebf497f51aef5e6f0c8","maxSequenceLength":2048,"overlapTokens":512,"calibrationTemperature":1,"calibrated":true,"decoder":{"mode":"semi_markov","threshold":0,"temperature":1,"boundary_weight":0.25,"duration_weight":0.15,"segment_penalty":2,"min_seconds":0.1,"max_seconds":300,"max_words":700,"max_gap_seconds":3}"# + fields + "}"
            return try JSONDecoder().decode(ModernBERTRuntimeConfig.self, from: Data(json.utf8))
                .resolved(sequenceLength: 2048).timed
        }
        let valid = #"{"schema":"listenarc-time-v1","digest":""# + ModernBERTTimeFeatures.digest + #"","count":5}"#
        XCTAssertTrue(try resolve(schema: 2, time: valid))
        XCTAssertThrowsError(try resolve(schema: 2, time: nil))
        XCTAssertThrowsError(try resolve(schema: 1, time: valid))
        XCTAssertThrowsError(try resolve(schema: 2, time: #"{"schema":"listenarc-time-v1","digest":"stale","count":5}"#))
        XCTAssertThrowsError(try resolve(schema: 2, time: #"{"schema":"listenarc-time-v1","digest":""# +
                                         ModernBERTTimeFeatures.digest + #"","count":6}"#))
    }

    func testParityReceiptBindsCandidateAndRejectsMissingHeads() throws {
        let word = ModernBERTWord(text: "hi", start: 0, end: 1, charStart: 0, charEnd: 2, wordID: "s0:w0", segmentIndex: 0)
        let prediction = ModernBERTDensePrediction(textSHA256: "text", words: [word], tokens: [.init(id: 1, start: 0, end: 2)],
            windows: [], logits: .init(adness: [1], starts: [2], ends: [3]), adness: [0.5], intervals: [])
        let receipt = ModernBERTPredictionRunner.Receipt(schema: "test", artifactDigest: "candidate", modelSHA256: "model",
            tokenizerSHA256: "tokenizer", configurationSHA256: "config", transcriptSHA256: "transcript",
            predictionSHA256: "prediction", runtime: "test", elapsedSeconds: 1, prediction: prediction)
        let reference = Data(#"{"artifact_digest":"candidate","input_ids":[1],"text_sha256":"text","words":[{"text":"hi","start":0,"end":1,"char_start":0,"char_end":2}],"adness_logits":[1],"start_logits":[2],"end_logits":[3]}"#.utf8)
        XCTAssertTrue(try ModernBERTPredictionRunner.compare(receipt, referenceData: reference).passed)
        XCTAssertThrowsError(try ModernBERTPredictionRunner.compare(receipt, referenceData: Data("{}".utf8)))
        let changed = Data(String(decoding: reference, as: UTF8.self).replacingOccurrences(of: "candidate", with: "different").utf8)
        XCTAssertThrowsError(try ModernBERTPredictionRunner.compare(receipt, referenceData: changed))
    }

    func testShippingReceiptBindsCandidateFreezeASRAudioAndRuntime() throws {
        let prediction = ModernBERTDensePrediction(
            textSHA256: hash("text"), words: [], tokens: [], windows: [],
            logits: .init(adness: [], starts: [], ends: []), adness: [], intervals: [])
        let receipt = ModernBERTCandidatePredictionReceipt(
            schema: "modernbert-shipping-prediction-v1", episodeID: "episode-1",
            candidateID: "candidate-1", freezeSHA256: hash("freeze"),
            artifactID: "candidate-1", artifactDigest: hash("artifact"),
            asrSHA256: hash("asr"), audioSHA256: hash("audio"),
            modelSHA256: hash("model"), tokenizerSHA256: hash("tokenizer"),
            configurationSHA256: hash("configuration"), runtimeSHA256: hash("runtime"),
            runtime: .init(appExecutableSHA256: hash("app"), bundleIdentifier: "test.bundle",
                           appVersion: "1", osVersion: "test-os"),
            elapsedSeconds: 1, predictionSHA256: hash("prediction"), prediction: prediction)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(receipt)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["candidate_id"] as? String, "candidate-1")
        XCTAssertEqual(object["freeze_sha256"] as? String, receipt.freezeSHA256)
        XCTAssertEqual(object["asr_sha256"] as? String, receipt.asrSHA256)
        XCTAssertEqual(object["audio_sha256"] as? String, receipt.audioSHA256)
        XCTAssertEqual(object["runtime_sha256"] as? String, receipt.runtimeSHA256)
        XCTAssertNotNil(object["prediction"])
    }

    func testCandidatePredictionReceiptDryRunDoesNotWriteIntoArtifact() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let artifact = base.appending(path: "candidate")
        let output = base.appending(path: "predictions/episode.json")
        try FileManager.default.createDirectory(at: artifact, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let prediction = ModernBERTDensePrediction(
            textSHA256: hash("text"), words: [], tokens: [], windows: [],
            logits: .init(adness: [], starts: [], ends: []), adness: [], intervals: [])
        let receipt = ModernBERTCandidatePredictionReceipt(
            schema: "modernbert-shipping-prediction-v1", episodeID: "episode-1",
            candidateID: "candidate-1", freezeSHA256: hash("freeze"),
            artifactID: "candidate-1", artifactDigest: hash("artifact"),
            asrSHA256: hash("asr"), audioSHA256: hash("audio"), modelSHA256: hash("model"),
            tokenizerSHA256: hash("tokenizer"), configurationSHA256: hash("configuration"),
            runtimeSHA256: hash("runtime"),
            runtime: .init(appExecutableSHA256: hash("app"), bundleIdentifier: nil,
                           appVersion: nil, osVersion: "test-os"), elapsedSeconds: 1,
            predictionSHA256: hash("prediction"), prediction: prediction)

        _ = try ModernBERTCandidateRunner.write(receipt, to: output,
                                                 artifactDirectory: artifact, dryRun: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertThrowsError(try ModernBERTCandidateRunner.write(
            receipt, to: artifact.appending(path: "must-not-write.json"),
            artifactDirectory: artifact, dryRun: false))
    }

    func testMeasuredParityAggregationRequiresAllFrozenEpisodeIdentities() throws {
        let candidate = "candidate-1", freeze = hash("freeze"), artifact = hash("artifact")
        let ids = Set((0..<32).map { "episode-\($0)" })
        let measurements = ids.map { episode in
            ModernBERTMeasuredEpisodeParity(
                episodeID: episode, candidateID: candidate, freezeSHA256: freeze,
                artifactID: candidate, artifactDigest: artifact, asrSHA256: hash(episode + "asr"),
                audioSHA256: hash(episode + "audio"), predictionSHA256: hash(episode + "prediction"),
                referenceSHA256: hash(episode + "reference"), maximumLogitError: 0,
                tolerance: 1e-4, tokenIDsEqual: true, wordsEqual: true,
                textHashesEqual: true, intervalsEqual: true, passed: true)
        }
        let aggregate = try ModernBERTCandidateRunner.aggregateParity(
            measurements, expectedEpisodeIDs: ids)
        XCTAssertTrue(aggregate.passed)
        XCTAssertEqual(aggregate.episodeCount, 32)
        XCTAssertThrowsError(try ModernBERTCandidateRunner.aggregateParity(
            Array(measurements.dropLast()), expectedEpisodeIDs: ids))
    }

    func testPipelineBridgePersistsExactDenseWordIntervals() throws {
        let words = [
            ModernBERTWord(text: "first", start: 0, end: 2, charStart: 0, charEnd: 5,
                wordID: "w0", segmentIndex: 0),
            ModernBERTWord(text: "second", start: 2, end: 4, charStart: 6, charEnd: 12,
                wordID: "w1", segmentIndex: 0),
            ModernBERTWord(text: "third", start: 4, end: 6, charStart: 13, charEnd: 18,
                wordID: "w2", segmentIndex: 0),
            ModernBERTWord(text: "fourth", start: 8, end: 10, charStart: 19, charEnd: 25,
                wordID: "w3", segmentIndex: 0)
        ]
        let intervals = try [
            makeInterval(start: 2.5, end: 6, startScore: 0.91, endScore: 0.88,
                startUncertainty: 0.2, endUncertainty: 0.2),
            makeInterval(start: 8.25, end: 9.5, startScore: 0.95, endScore: 0.93,
                startUncertainty: 0.1, endUncertainty: 0.1)
        ]
        let prediction = ModernBERTDensePrediction(textSHA256: "text", words: words, tokens: [], windows: [],
            logits: .init(adness: [], starts: [], ends: []), adness: [0.1, 0.8, 0.9, 0.7], intervals: intervals)

        let result = try ModernBERTPipelineIntegration.detectionResult(from: prediction)

        XCTAssertEqual(result.blocks.map(\.start), [2.5, 8.25])
        XCTAssertEqual(result.blocks.map(\.end), [6, 9.5])
        XCTAssertEqual(result.blocks.map(\.source), [.model, .model])
        XCTAssertEqual(result.blocks.map(\.confidence), [86, 70])
        XCTAssertTrue(result.blocks.allSatisfy { $0.evidence.contains("modernbert:dense-word-interval") })
    }

    func testPipelineBridgeRejectsMalformedDenseOutputInsteadOfReDecodingIt() throws {
        let word = ModernBERTWord(text: "ad", start: 0, end: 1, charStart: 0, charEnd: 2,
            wordID: "w0", segmentIndex: 0)
        let malformedInterval = try makeInterval(start: 0.8, end: 0.7,
            startScore: 0.9, endScore: 0.9, startUncertainty: 0.1, endUncertainty: 0.1)
        let malformed = ModernBERTDensePrediction(textSHA256: "text", words: [word], tokens: [], windows: [],
            logits: .init(adness: [], starts: [], ends: []), adness: [0.9], intervals: [malformedInterval])

        XCTAssertThrowsError(try ModernBERTPipelineIntegration.detectionResult(from: malformed))
    }

    private func makeInterval(start: Double, end: Double, startScore: Double, endScore: Double,
                              startUncertainty: Double, endUncertainty: Double) throws -> ModernBERTDetectedInterval {
        let payload: [String: Double] = [
            "start": start, "end": end,
            "start_score": startScore, "end_score": endScore,
            "start_uncertainty": startUncertainty, "end_uncertainty": endUncertainty
        ]
        return try JSONDecoder().decode(ModernBERTDetectedInterval.self,
            from: JSONSerialization.data(withJSONObject: payload))
    }

    private func hash(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
