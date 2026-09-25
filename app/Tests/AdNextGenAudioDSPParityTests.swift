import AVFoundation
import AdDetectionCore
import CryptoKit
import XCTest
@testable import ListenArc

final class AdNextGenAudioDSPParityTests: XCTestCase {
    // This is the already-declared full-episode feature ceiling. Keep the
    // Python/Swift parity assertion at or below it; do not tune it to pass.
    private let featureTolerance = 0.001
    private let spectrumTolerance: Float = 0.001

    func testPythonDSPV1ShortFramesAndNegativeZeroContract() {
        let expectedFrameSizes: [(Int, Int)] = [
            (1, 1), (2, 2), (3, 3), (63, 63), (64, 64),
            (65, 64), (2_048, 2_048), (2_049, 2_048),
        ]
        for (samples, expected) in expectedFrameSizes {
            XCTAssertEqual(NextGenAudioFeatureExtractor.frameSize(sampleCount: samples), expected)
            XCTAssertEqual(NextGenAudioFeatureExtractor.spectralPower([Float](repeating: 0, count: samples)).count,
                           expected / 2 + 1, "one-sided rFFT bin count for N=\(samples)")
        }

        let single = NextGenAudioFeatureExtractor.evaluate([1])
        XCTAssertEqual(single.features["spectral_flatness"] ?? -1, 0.9999997019767761,
                       accuracy: featureTolerance)
        XCTAssertEqual(single.features["music_likelihood"] ?? -1, 0.6499990658895514,
                       accuracy: featureTolerance)
        XCTAssertEqual(single.fingerprint.count, 16)
        for value in single.fingerprint {
            XCTAssertEqual(value, 0, accuracy: featureTolerance)
        }

        let twoSamples = NextGenAudioFeatureExtractor.evaluate([-1, 1])
        XCTAssertEqual(twoSamples.features["rms"] ?? -1, 1, accuracy: featureTolerance)
        XCTAssertEqual(twoSamples.features["spectral_centroid"] ?? -1, 0.5,
                       accuracy: featureTolerance)
        XCTAssertEqual(twoSamples.features["spectral_flatness"] ?? -1,
                       0.9999997019767761, accuracy: featureTolerance)

        let threeSamples = NextGenAudioFeatureExtractor.evaluate([1, -1, 0])
        XCTAssertEqual(threeSamples.features["spectral_centroid"] ?? -1,
                       0.333333313, accuracy: featureTolerance)
        XCTAssertEqual(threeSamples.features["spectral_flatness"] ?? -1, 1,
                       accuracy: featureTolerance)

        let signedZero = NextGenAudioFeatureExtractor.evaluate([-0.0, 0.0])
        XCTAssertEqual(signedZero.features["zero_crossing"], 1,
                       "NumPy signbit counts the -0.0 to +0.0 transition")
        XCTAssertEqual(signedZero.fingerprint.count, 16)

        let oddFrame = NextGenAudioFeatureExtractor.spectralPower([1, -1, 0])
        XCTAssertEqual(oddFrame.count, 2)
        XCTAssertEqual(oddFrame[0], 1, accuracy: spectrumTolerance)
        XCTAssertEqual(oddFrame[1], 1, accuracy: spectrumTolerance)

        let shortOdd = NextGenAudioFeatureExtractor.evaluate((0..<63).map { index in
            Float(0.3 * sin(2 * .pi * 523 * Double(index) / 8_000))
        })
        XCTAssertEqual(shortOdd.features["rms"] ?? -1, 0.837635338,
                       accuracy: featureTolerance)
        XCTAssertEqual(shortOdd.features["spectral_centroid"] ?? -1, 0.130741873,
                       accuracy: featureTolerance)
        XCTAssertEqual(shortOdd.fingerprint[9], 3.101356, accuracy: featureTolerance)

        let truncated65 = NextGenAudioFeatureExtractor.evaluate((0..<65).map { index in
            Float(0.3 * sin(2 * .pi * 523 * Double(index) / 8_000))
        })
        XCTAssertEqual(truncated65.features["rms"] ?? -1, 0.841192603,
                       accuracy: featureTolerance)
        XCTAssertEqual(truncated65.features["spectral_centroid"] ?? -1, 0.130399465,
                       accuracy: featureTolerance)

        let mixed2048 = NextGenAudioFeatureExtractor.evaluate((0..<2_048).map { index in
            let sample = Double(index)
            let toneA = 0.2 * sin(2.0 * Double.pi * 440.0 * sample / 8_000.0)
            let toneB = 0.07 * cos(2.0 * Double.pi * 1_700.0 * sample / 8_000.0)
            let deterministicNoise = 0.01 * (Double((index * 37) % 101) / 50.0 - 1.0)
            return Float(toneA + toneB + deterministicNoise)
        })
        XCTAssertEqual(mixed2048.features["rms"] ?? -1, 0.599427462,
                       accuracy: featureTolerance)
        XCTAssertEqual(mixed2048.features["spectral_centroid"] ?? -1, 0.145121286,
                       accuracy: featureTolerance)
        XCTAssertEqual(mixed2048.fingerprint[9], 3.528879, accuracy: featureTolerance)
    }

    func testPythonDSPV1HannScalingIncludesNyquistBin() {
        var impulse = [Float](repeating: 0, count: 64)
        impulse[31] = 1
        let power = NextGenAudioFeatureExtractor.spectralPower(impulse)
        XCTAssertEqual(power.count, 33, "even-length rFFT includes Nyquist")
        for bin in [0, 1, 15, 16, 31, 32] {
            XCTAssertEqual(power[bin], 0.9987572431564331,
                           accuracy: spectrumTolerance,
                           "NumPy Float32 Hann/rFFT power at bin \(bin)")
        }

        let alternating = NextGenAudioFeatureExtractor.evaluate(
            (0..<64).map { $0.isMultiple(of: 2) ? Float(1) : Float(-1) })
        XCTAssertEqual(alternating.features["spectral_centroid"] ?? -1,
                       0.993513013, accuracy: featureTolerance)
        XCTAssertEqual(alternating.fingerprint.count, 16)
        XCTAssertEqual(alternating.fingerprint[15], 3.872983, accuracy: featureTolerance)
    }

    func testPythonRoundUsesTiesToEvenOnTheResampledTimeline() throws {
        XCTAssertEqual(NextGenAudioFeatureExtractor.roundedSampleIndex(0.5 / 8_000), 0)
        XCTAssertEqual(NextGenAudioFeatureExtractor.roundedSampleIndex(1.5 / 8_000), 2)
        XCTAssertEqual(NextGenAudioFeatureExtractor.roundedSampleIndex(2.5 / 8_000), 2)
        XCTAssertEqual(NextGenAudioFeatureExtractor.roundedSampleIndex(3.5 / 8_000), 4)
        XCTAssertEqual(NextGenAudioFeatureExtractor.sampleRange(
            start: 0.5 / 8_000, end: 1.5 / 8_000, sampleCount: 10), 0..<2)
        XCTAssertEqual(NextGenAudioFeatureExtractor.sampleRange(
            start: 1.5 / 8_000, end: 2.5 / 8_000, sampleCount: 10), 2..<2)
        XCTAssertEqual(NextGenAudioFeatureExtractor.sampleRange(
            start: 2.5 / 8_000, end: 3.5 / 8_000, sampleCount: 10), 2..<4)
        XCTAssertEqual(NextGenAudioFeatureExtractor.sampleRange(
            start: 9.5 / 8_000, end: 10.5 / 8_000, sampleCount: 10), 10..<10)
    }

    func testCompressedAACDecodeAndResampleAgainstFFmpegDSPV1Goldens() throws {
        // This one-second AAC file is generated from a synthetic multitone, not
        // podcast content. Its checked-in bytes are decoded by both FFmpeg and
        // AVFoundation so codec/container parity is exercised without an
        // external local file or a widened tolerance.
        let url = FileManager.default.temporaryDirectory
            .appending(path: "nextgen-aac-(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = try XCTUnwrap(Data(base64Encoded: Self.syntheticAACBase64,
                                       options: .ignoreUnknownCharacters))
        try bytes.write(to: url, options: .atomic)
        let units = [
            NextGenEvidenceUnit(index: 0, start: 0, end: 0.25, text: "first quarter"),
            NextGenEvidenceUnit(index: 1, start: 0.25, end: 0.5, text: "second quarter"),
            NextGenEvidenceUnit(index: 2, start: 0.5, end: 0.75, text: "third quarter"),
            NextGenEvidenceUnit(index: 3, start: 0.75, end: 1.0, text: "last quarter"),
        ]
        let actual = try NextGenAudioFeatureExtractor.attach(to: units, from: url)
        let expectedRMS = [0.7930351495742798, 0.7937662601470947,
                           0.7814522981643677, 0.790439248085022]
        let expectedCentroid = [0.13390420340737072, 0.13550652069148886,
                                0.13503390163186338, 0.132348238352097]
        XCTAssertEqual(actual.count, expectedRMS.count)
        for index in actual.indices {
            XCTAssertEqual(actual[index].audio["feature_version"], 1)
            XCTAssertEqual(actual[index].audio["rms"] ?? -1, expectedRMS[index],
                           accuracy: featureTolerance, "AAC RMS at unit (index)")
            XCTAssertEqual(actual[index].audio["spectral_centroid"] ?? -1, expectedCentroid[index],
                           accuracy: featureTolerance, "AAC centroid at unit (index)")
        }
        let expectedFingerprint: [Double] = [
            -0.446385, -0.447087, -0.444502, -0.439274,
            -0.428838, -0.429454, -0.422312, -0.301770,
             0.290914,  3.566918, -0.346629,  0.169175,
            -0.438463,  1.011994, -0.447004, -0.447284,
        ]
        XCTAssertEqual(actual[0].audioFingerprint.count, expectedFingerprint.count)
        for (got, expected) in zip(actual[0].audioFingerprint, expectedFingerprint) {
            XCTAssertEqual(got, expected, accuracy: featureTolerance)
        }
    }

    func testCompressedStereoMP3DecodeAndDownmixAgainstFFmpegDSPV1Goldens() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "nextgen-mp3-\(UUID().uuidString).mp3")
        defer { try? FileManager.default.removeItem(at: url) }
        let bytes = try XCTUnwrap(Data(base64Encoded: Self.syntheticMP3Base64,
                                       options: .ignoreUnknownCharacters))
        try bytes.write(to: url, options: .atomic)
        let units = [
            NextGenEvidenceUnit(index: 0, start: 0, end: 0.25, text: "first quarter"),
            NextGenEvidenceUnit(index: 1, start: 0.25, end: 0.5, text: "second quarter"),
            NextGenEvidenceUnit(index: 2, start: 0.5, end: 0.75, text: "third quarter"),
            NextGenEvidenceUnit(index: 3, start: 0.75, end: 1.0, text: "last quarter"),
        ]
        let actual = try NextGenAudioFeatureExtractor.attach(to: units, from: url)
        let expectedRMS = [0.4907931685447693, 0.49073755741119385,
                           0.4887312054634094, 0.48989835381507874]
        let expectedCentroid = [0.14566168276801933, 0.1458078651678185,
                                0.1452889013632967, 0.14588587625387922]
        for index in actual.indices {
            XCTAssertEqual(actual[index].audio["feature_version"], 1)
            XCTAssertEqual(actual[index].audio["rms"] ?? -1, expectedRMS[index],
                           accuracy: featureTolerance, "stereo MP3 RMS at unit \(index)")
            XCTAssertEqual(actual[index].audio["spectral_centroid"] ?? -1, expectedCentroid[index],
                           accuracy: featureTolerance, "stereo MP3 centroid at unit \(index)")
        }
        let expectedFingerprint: [Double] = [
            -0.454399, -0.454399, -0.454389, -0.454396,
            -0.454398, -0.454367, -0.454363, -0.454308,
            -0.453830,  2.886437,  2.244527, -0.454350,
             0.386396, -0.454373, -0.065387, -0.454402,
        ]
        for (got, expected) in zip(actual[0].audioFingerprint, expectedFingerprint) {
            XCTAssertEqual(got, expected, accuracy: featureTolerance)
        }
        XCTAssertEqual(actual[0].audioFingerprint.count, expectedFingerprint.count)

        // Optional development-only real-speech parity. The path is supplied
        // only by a local test invocation; no podcast audio is bundled or
        // copied into the app/test target. The expected features were produced
        // from this exact, hashed MP3 with the training FFmpeg DSP-v1 path.
        if let path = ProcessInfo.processInfo.environment["AD_NEXTGEN_REAL_MP3_FIXTURE"] {
            let speechURL = URL(fileURLWithPath: path)
            let digest = SHA256.hash(data: try Data(contentsOf: speechURL))
                .map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(digest, "f00559f6a3fd92d4d9e487263bfd411e39b6685f41d62a375c996df841e61a7b")
            let speechUnits = [
                NextGenEvidenceUnit(index: 0, start: 0, end: 3, text: "speech, first interval"),
                NextGenEvidenceUnit(index: 1, start: 3, end: 6, text: "speech, second interval"),
                NextGenEvidenceUnit(index: 2, start: 6, end: 9, text: "speech, third interval"),
                NextGenEvidenceUnit(index: 3, start: 9, end: 12, text: "speech, final interval"),
            ]
            let speech = try NextGenAudioFeatureExtractor.attach(to: speechUnits, from: speechURL)
            let speechRMS = [0.47616681456565857, 0.5638514161109924,
                             0.5967950820922852, 0.5581048727035522]
            let speechCentroid = [0.09034852889670197, 0.14849188917963665,
                                  0.3878209824882518, 0.11792845356468305]
            for index in speech.indices {
                XCTAssertEqual(speech[index].audio["rms"] ?? -1, speechRMS[index],
                               accuracy: featureTolerance, "real MP3 speech RMS at unit \(index)")
                XCTAssertEqual(speech[index].audio["spectral_centroid"] ?? -1,
                               speechCentroid[index], accuracy: featureTolerance,
                               "real MP3 speech centroid at unit \(index)")
            }
            let speechFingerprint: [Double] = [
                -0.753046, -0.752949, -0.752154, -0.748852,
                -0.466089,  1.739903,  0.061169,  1.630728,
                 1.543365,  1.792692,  0.028864, -0.548844,
                -0.617456, -0.707229, -0.699106, -0.750997,
            ]
            for (got, expected) in zip(speech[0].audioFingerprint, speechFingerprint) {
                XCTAssertEqual(got, expected, accuracy: featureTolerance,
                               "real MP3 speech fingerprint")
            }
        }
    }

    func testUnsupportedMultichannelAudioFailsClosed() throws {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "nextgen-multichannel-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_3_0_A))
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 8_000,
                                   interleaved: false, channelLayout: layout)
        let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 800))
        buffer.frameLength = 800
        for channel in 0..<3 {
            let samples = try XCTUnwrap(buffer.floatChannelData?[channel])
            for index in 0..<800 { samples[index] = Float((channel + 1) * index) / 2_400 }
        }
        try file.write(from: buffer)
        XCTAssertThrowsError(try NextGenAudioFeatureExtractor.attach(to: [
            NextGenEvidenceUnit(index: 0, start: 0, end: 0.1, text: "unsupported layout")
        ], from: url)) { error in
            XCTAssertEqual(error as? NextGenAudioFeatureError, .unsupportedChannelCount(0, 3))
        }
    }

    func testContinuousCAFDecodeAndResampleAgainstFFmpegDSPV1Goldens() throws {
        let sourceRate = 44_100.0
        let sampleCount = 44_100
        let url = try writeFloatCAF(sampleRate: sourceRate, samples: (0..<sampleCount).map { index in
            let time = Double(index) / sourceRate
            let deterministicNoise = 0.002 * (Double((index * 73) % 257) / 128 - 1)
            return Float(0.25 * sin(2 * .pi * 440 * time)
                         + 0.07 * sin(2 * .pi * 1_700 * time) + deterministicNoise)
        })
        defer { try? FileManager.default.removeItem(at: url) }

        let units = [
            NextGenEvidenceUnit(index: 0, start: 0, end: 0.25, text: "first"),
            NextGenEvidenceUnit(index: 1, start: 0.25, end: 0.5, text: "second"),
            // 4000.5 and 6000.5 output samples both round to even.
            NextGenEvidenceUnit(index: 2, start: 4_000.5 / 8_000, end: 6_000.5 / 8_000, text: "ties"),
            NextGenEvidenceUnit(index: 3, start: 0.75, end: 1, text: "last quarter"),
            NextGenEvidenceUnit(index: 4, start: 7_999.0 / 8_000, end: 8_001.0 / 8_000, text: "last sample"),
            NextGenEvidenceUnit(index: 5, start: 1, end: 1.000125, text: "past eof"),
        ]
        let actual = try NextGenAudioFeatureExtractor.attach(to: units, from: url)
        XCTAssertEqual(actual.count, units.count)
        XCTAssertEqual(actual.map(\.index), units.map(\.index))

        let first = try XCTUnwrap(actual.first)
        XCTAssertEqual(first.audio["feature_version"], 1,
                       "audio DSP contract marker is ffmpeg-dsp-v1; model feature_contract is separate")
        XCTAssertEqual(first.audio["rms"] ?? -1, 0.7343021631240845, accuracy: featureTolerance)
        XCTAssertEqual(first.audio["spectral_centroid"] ?? -1, 0.13290174291371143,
                       accuracy: featureTolerance)
        XCTAssertEqual(first.audio["spectral_flatness"] ?? -1, 0.000000002881678,
                       accuracy: featureTolerance)
        XCTAssertEqual(first.audio["music_likelihood"] ?? -1, 0.0996551786917372,
                       accuracy: featureTolerance)
        XCTAssertEqual(first.audioFingerprint.count, 16)
        let firstFingerprint: [Double] = [
            -0.336043, -0.336043, -0.336043, -0.336043,
            -0.336043, -0.336043, -0.336040, -0.336042,
            -0.335611, 3.647229, -0.336040, -0.336028,
            -0.336042, 1.056918, -0.336042, -0.336041,
        ]
        for (got, expected) in zip(first.audioFingerprint, firstFingerprint) {
            XCTAssertEqual(got, expected, accuracy: featureTolerance)
        }

        let tied = actual[2]
        XCTAssertEqual(tied.audio["rms"] ?? -1, 0.7343029975891113,
                       accuracy: featureTolerance)
        XCTAssertEqual(tied.audio["spectral_centroid"] ?? -1, 0.13290154107315286,
                       accuracy: featureTolerance)
        XCTAssertEqual(actual[4].audio["rms"] ?? -1, 0.000004, accuracy: featureTolerance,
                       "the final decoded 8 kHz sample exists at index 7999")
        XCTAssertEqual(actual[5].audio["missing"], 1,
                       "frames beyond FFmpeg's 8000-sample output are an empty slice")
        XCTAssertTrue(actual[5].audioFingerprint.isEmpty)
    }

    private func writeFloatCAF(sampleRate: Double, samples: [Float]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "nextgen-dsp-\(UUID().uuidString).caf")
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
            channels: 1, interleaved: false))
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings,
            commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = AVAudioFrameCount(samples.count)
        let channel = try XCTUnwrap(buffer.floatChannelData?.pointee)
        for index in samples.indices { channel[index] = samples[index] }
        try file.write(from: buffer)
        return url
    }

    private static let syntheticMP3Base64 = """
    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
    qkxBTUU0LjCqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq
    qqqqqqqqqqqqqqqqqqqqqqqq//tSRO0AAV4MUEVxgA43IfndrmwBzUC3Zbj3gBGily13HvACqqqqqqqqqqqqqqqqqqqqqqqqqqqq
    qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq
    qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq
    qqr/+1JkqI/xkQ8/nzBgABUAOELhjAGAAAGkAAAAIAAANIAAAASqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq
    qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq
    qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqg==
    """

    private static let syntheticAACBase64 = """
    AAAAHGZ0eXBNNEEgAAACAE00QSBpc29taXNvMgAAA65tb292AAAAbG12aGQAAAAAAAAAAAAAAAAAAKxEAACsRAABAAABAAAAAAAA
    AAAAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAACAAAC2XRy
    YWsAAABcdGtoZAAAAAMAAAAAAAAAAAAAAAEAAAAAAACsRAAAAAAAAAAAAAAAAQEAAAAAAQAAAAAAAAAAAAAAAAAAAAEAAAAAAAAA
    AAAAAAAAAEAAAAAAAAAAAAAAAAAAACRlZHRzAAAAHGVsc3QAAAAAAAAAAQAArEQAAAQAAAEAAAAAAlFtZGlhAAAAIG1kaGQAAAAA
    AAAAAAAAAAAAAKxEAACwRFXEAAAAAAAtaGRscgAAAAAAAAAAc291bgAAAAAAAAAAAAAAAFNvdW5kSGFuZGxlcgAAAAH8bWluZgAA
    ABBzbWhkAAAAAAAAAAAAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAHAc3RibAAAAGpzdHNkAAAAAAAAAAEA
    AABabXA0YQAAAAAAAAABAAAAAAAAAAAAAQAQAAAAAKxEAAAAAAA2ZXNkcwAAAAADgICAJQABAASAgIAXQBUAAAAAAFJ9AABSfQWA
    gIAFEghW5QAGgICAAQIAAAAgc3R0cwAAAAAAAAACAAAALAAABAAAAAABAAAARAAAABxzdHNjAAAAAAAAAAEAAAABAAAALQAAAAEA
    AADIc3RzegAAAAAAAAAAAAAALQAAAEQAAABWAAAAOQAAAD4AAAA8AAAAPQAAAD8AAAA9AAAAQQAAADsAAAA+AAAAPAAAADwAAAA7
    AAAAPAAAAD0AAAA8AAAAPAAAAD4AAABDAAAAOwAAADwAAAA8AAAAPQAAAD8AAAA7AAAAPAAAADsAAAA7AAAAOgAAAD0AAAA6AAAA
    OgAAADsAAAA7AAAAPAAAAD0AAABCAAAAQAAAAD8AAAA9AAAAOwAAADUAAAA/AAAABQAAABRzdGNvAAAAAAAAAAEAAAPaAAAAGnNn
    cGQBAAAAcm9sbAAAAAIAAAAB//8AAAAcc2JncAAAAAByb2xsAAAAAQAAAC0AAAABAAAAYXVkdGEAAABZbWV0YQAAAAAAAAAhaGRs
    cgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAAAAAAAAAsaWxzdAAAACSpdG9vAAAAHGRhdGEAAAABAAAAAExhdmY2My4xLjEwMQAAAAhm
    cmVlAAAKlW1kYXTcAExhdmM2My4xLjEwMQACsJcVzN+ufvxxx76+s/tx9+OJIH0+n0vvjqqqqByBAXjAhMWWKL5fLL8uMXGKKKKK
    KKKIuAFAjNrI2iVojbJV48f7/HH/bvn/n21/08d/+3nX9vfv/56gb/W3stGMSXol9lI3T4QZbTQM2pn05gwfSi/rx38kFX0J3vdD
    W1azVD4a2OXia6rvpRRwAULriu8c9/s/f26+//b6/f9P9fv9/xxersO5/fOm7NmM0L4Q+2Eg7A2Bn0Qh/4MPf3IfHwYe/uXAAQwr
    iuyvz//Z/j/1/9pr/+l/p/9vt//n/f//191yWPpRQjAioMYOGH0+gSEqCgl5555555555555555557gBDCuK7K+f/79//r971//W
    /f/9ft//n/f/+T4XLsfKec51FOqcIMJ5wcHYGA8888888888888888888/ABDiuK7mvt//a/P/r/7TX/9P9//1/P/+j9//4/wkuD
    5RRLOY0RRCowniCQlQUIooooiiiKKIoooooooouAAQgrhihnde///J/6/9bv/+n/5f/f+v/+j9//4/9iSDXKeWWGOuetfMUUUmmy
    mDAwMDAwMmDAyYMDD0wYGHpuAQ4riu3Xz//T7/9f/a7//q/v/+v5//v/v//6+ElwfT6a0JItev6BZAPBIdUIw888888888888888
    88889wEAK4YoZ6r8//1O//X/zmv/637//x/p//o/f//1+q7ljZbZWkIbI7FoFFGKbMdIGBh6YMDDwYGBgYGBkwYGBgZwARAriu2+
    f/6r/5/31P/6X+//r6//0fv/+/6XJY+U6jnjNPPOGEIohIHYxGERRRRRRRRRRRRRRRRRRRcBCiuK7uvt//a/T/1/9rv/+l+//8n9
    f/9P+P/3f4SSDiiJchjRRRBww5HGAfuBCaeeeeeeeeeeeeeeeeeefgEOK4ruXv//yv//zxd//1f3//Xx//r/0//L9ZckH0eYlLLn
    nmBBhzvCQLjBg88888888888888888889wESK4rsr7f/xft/6/+01//Y/f/7ev/9H+P/1+65INdFCHSKgxhUYUUBYQQILooooNRR
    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
    fneeeeeZwAEYgbRw
    """
}
