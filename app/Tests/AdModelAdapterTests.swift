import Foundation
import XCTest
@testable import ListenArc

final class AdModelAdapterTests: XCTestCase {
    func testCalibrationInterpolatesAndClampsIsotonicKnots() throws {
        let calibration = try AdModelCalibration(
            method: "isotonic",
            knots: [[0.20, 0.10], [0.60, 0.50], [1.0, 0.90]])

        XCTAssertEqual(calibration.calibratedProbability(for: 0.0), 0.10, accuracy: 0.000001)
        XCTAssertEqual(calibration.calibratedProbability(for: 0.20), 0.10, accuracy: 0.000001)
        XCTAssertEqual(calibration.calibratedProbability(for: 0.40), 0.30, accuracy: 0.000001)
        XCTAssertEqual(calibration.calibratedProbability(for: 0.80), 0.70, accuracy: 0.000001)
        XCTAssertEqual(calibration.calibratedProbability(for: 1.2), 0.90, accuracy: 0.000001)
        XCTAssertEqual(calibration.calibratedProbability(for: .nan), 0.10, accuracy: 0.000001)
    }

    func testCalibrationRejectsMalformedOrNonMonotonicIsotonicRelease() {
        XCTAssertThrowsError(try AdModelCalibration(
            method: "isotonic", knots: [[0.0, 0.2], [0.0, 0.3]]))
        XCTAssertThrowsError(try AdModelCalibration(
            method: "isotonic", knots: [[0.0, 0.4], [1.0, 0.3]]))
        XCTAssertThrowsError(try AdModelCalibration(
            method: "isotonic", knots: [[-0.1, 0.2], [1.0, 0.3]]))
        XCTAssertThrowsError(try AdModelCalibration(
            method: "unknown", knots: [[0.0, 0.2], [1.0, 0.3]]))
    }

    func testCalibrationDecodesPlattParameters() throws {
        let data = Data(#"{"method":"platt","a":2.0,"b":-1.0}"#.utf8)
        let calibration = try JSONDecoder().decode(AdModelCalibration.self, from: data)

        XCTAssertEqual(calibration.method, "platt")
        XCTAssertEqual(calibration.plattA, 2.0)
        XCTAssertEqual(calibration.plattB, -1.0)
        XCTAssertEqual(
            calibration.calibratedProbability(for: 0.5),
            0.5,
            accuracy: 0.000001)
    }

    func testLegacyV2ConfigWithoutCalibrationRemainsUncalibrated() throws {
        let data = Data(#"""
            {
            "schemaVersion": 2,
            "modelVersion": "v2",
            "experimental": true,
            "gatePassed": false,
            "failedCriteria": [],
            "windowTokens": 512,
            "strideTokens": 256,
            "threshold": 0.96,
            "mergeGapLines": 3,
            "minBlockSec": 8.0
            }
        """#.utf8)

        let config = try JSONDecoder().decode(AdModelConfig.self, from: data)
        XCTAssertNil(config.calibration)
    }

    func testV2AdapterWithoutCalibrationIsShadowOnlyAndPreservesEmptyLineCount() async throws {
        let detector = try await AdModelStore.shared.makeDetector()
        let config = AdModelConfig(
            schemaVersion: 2,
            modelVersion: "v2",
            experimental: true,
            gatePassed: false,
            failedCriteria: [],
            windowTokens: 512,
            strideTokens: 256,
            threshold: 0.96,
            mergeGapLines: 3,
            minBlockSec: 8)
        let adapter = AdModelV2Adapter(detector: detector, config: config)

        XCTAssertEqual(adapter.version, "v2")
        XCTAssertFalse(adapter.isCalibrated)
        let values = try await adapter.lineProbabilities(for: [])
        XCTAssertEqual(values, [])
    }

    func testLineProbabilitiesPreserveReferenceDecodeParity() async throws {
        let detector = try await AdModelStore.shared.makeDetector()
        let config = try await AdModelStore.shared.configuration()
        let adapter = AdModelV2Adapter(detector: detector, config: config)
        let lines = (0..<4).map { index in
            let start = Double(index * 5)
            return TranscriptSegment(
                start: start,
                end: start + 5,
                text: "line \(index)")
        }

        let reference = try await detector.detect(lines)
        let probabilities = try await adapter.lineProbabilities(for: lines)

        XCTAssertEqual(probabilities.count, lines.count)
        XCTAssertEqual(
            reference.blocks,
            AdModelDetector.decode(
                lines: lines, probabilities: probabilities, config: config))
    }

    func testDecodeReferenceStillUsesOriginalThresholdAndDurationConstants() {
        let lines = (0..<3).map { index in
            let start = Double(index * 5)
            return TranscriptSegment(
                start: start,
                end: start + 5,
                text: "line \(index)")
        }
        let config = AdModelConfig(
            schemaVersion: 2,
            modelVersion: "v2",
            experimental: true,
            gatePassed: false,
            failedCriteria: [],
            windowTokens: 512,
            strideTokens: 256,
            threshold: 0.96,
            mergeGapLines: 0,
            minBlockSec: 8)

        let blocks = AdModelDetector.decode(
            lines: lines,
            probabilities: [0.99, 0.1, 0.99],
            config: config)
        XCTAssertTrue(blocks.isEmpty, "each reference run is five seconds and must be dropped")
    }
}
