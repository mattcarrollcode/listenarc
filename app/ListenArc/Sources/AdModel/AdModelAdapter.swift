import AdDetectionCore
import Foundation

/// The model boundary used by the ad engine.
///
/// Model releases are free to use different tokenizers, window sizes, and
/// architectures. The engine only consumes one calibrated probability per
/// transcript line, in transcript order.
struct AdBoundaryPrediction: Sendable {
    var starts: [Double] = []
    var ends: [Double] = []
}

struct AdVerificationSpan: Sendable { let start: Double; let end: Double }

struct AdVerificationContext: Sendable {
    let release: String
    let rows: [TranscriptSegment]
    let embeddings: [Float]
    let rawProbabilities: [Double]
    let width: Int

    func features(for span: AdVerificationSpan) throws -> [Float] {
        guard width > 0, embeddings.count == rows.count * width, rawProbabilities.count == rows.count,
              span.start.isFinite, span.end.isFinite, span.start >= 0, span.end > span.start else {
            throw AdModelAdapterError.invalidVerificationContext
        }
        func indices(_ a: Double, _ b: Double) -> [Int] {
            rows.indices.filter { max(a, rows[$0].start) < min(b, rows[$0].end) }
        }
        func pool(_ ids: [Int]) -> [Float] {
            var result = [Float](repeating: 0, count: width)
            if !ids.isEmpty {
                for i in ids { for j in 0..<width { result[j] += embeddings[i * width + j] } }
                for j in 0..<width { result[j] /= Float(ids.count) }
            }
            return result
        }
        let inside = indices(span.start, span.end)
        guard !inside.isEmpty else { throw AdModelAdapterError.invalidVerificationContext }
        let p = inside.map { rawProbabilities[$0] }
        let numeric = [p.reduce(0, +) / Double(p.count), p.min()!, p.max()!, p[0], p[p.count - 1],
                       log1p(span.end - span.start) / 10, Double(inside.count) / 100, 0.5].map(Float.init)
        let result = pool(indices(max(0, span.start - 60), span.start)) + pool(inside)
            + pool(indices(span.end, span.end + 60)) + numeric
        guard result.allSatisfy(\.isFinite) else { throw AdModelAdapterError.invalidVerificationContext }
        return result
    }
}

struct AdModelPrediction: Sendable {
    var probabilities: [Double]
    var boundaries: AdBoundaryPrediction = .init()
    var verificationContext: AdVerificationContext? = nil
}

/// Decoder settings owned by a ModernBERT artifact.  Legacy releases keep
/// returning nil here, which lets the old detector continue to be exercised
/// without mixing its lexical evidence into a qualified ModernBERT pass.
struct ModernBERTDecoderConfiguration: Sendable {
    let enterThreshold: Double
    let stayThreshold: Double
    let spanPolicy: AdDetectionCore.AdSpanDecoder.Policy

    init(
        enterThreshold: Double,
        stayThreshold: Double,
        spanPolicy: AdDetectionCore.AdSpanDecoder.Policy
    ) {
        self.enterThreshold = enterThreshold
        self.stayThreshold = stayThreshold
        self.spanPolicy = spanPolicy
    }
}

protocol AdModelAdapter: Sendable {
    var hasVerifier: Bool { get }
    var verifierThreshold: Double { get }
    func verify(_ spans: [AdVerificationSpan], context: AdVerificationContext) async throws -> [Double]

    func prediction(for transcript: [TranscriptSegment], episodeDuration: Double?,
                    progress: (@Sendable (Double) -> Void)?) async throws -> AdModelPrediction

    /// Optional word-dense inference result. Consumers that support this
    /// contract must use its decoded intervals directly, not round-trip them
    /// through one-score-per-transcript-line summaries.
    func densePredictionIfAvailable(
        for transcript: [TranscriptSegment], episodeDuration: Double?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> ModernBERTDensePrediction?

    var version: String { get }
    var isCalibrated: Bool { get }
    var modernBERTDecoder: ModernBERTDecoderConfiguration? { get }

    /// Returns exactly one probability for each input line, in the same order.
    ///
    /// `progress` reports how much of the pass is done as a 0...1 fraction, so
    /// the pipeline can show movement during what is the slowest part of ad
    /// detection. A release with no natural checkpoints may report only the
    /// end; it must never report a value outside 0...1 or go backwards.
    func lineProbabilities(
        for transcript: [TranscriptSegment],
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [Double]

    func lineProbabilities(
        for transcript: [TranscriptSegment], episodeDuration: Double?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [Double]
}

extension AdModelAdapter {
    var modernBERTDecoder: ModernBERTDecoderConfiguration? { nil }
    func densePredictionIfAvailable(
        for transcript: [TranscriptSegment], episodeDuration: Double?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> ModernBERTDensePrediction? { nil }
    var hasVerifier: Bool { false }
    var verifierThreshold: Double { 0.8 }
    func verify(_ spans: [AdVerificationSpan], context: AdVerificationContext) async throws -> [Double] {
        throw AdModelAdapterError.invalidVerificationContext
    }

    func prediction(for transcript: [TranscriptSegment], episodeDuration: Double?,
                    progress: (@Sendable (Double) -> Void)?) async throws -> AdModelPrediction {
        AdModelPrediction(probabilities: try await lineProbabilities(
            for: transcript, episodeDuration: episodeDuration, progress: progress))
    }

    func lineProbabilities(
        for transcript: [TranscriptSegment], episodeDuration: Double?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [Double] {
        try await lineProbabilities(for: transcript, progress: progress)
    }
    /// For callers that only want the probabilities — parity tests, the
    /// diagnostics screen — and have nothing to report progress to.
    func lineProbabilities(for transcript: [TranscriptSegment]) async throws -> [Double] {
        try await lineProbabilities(for: transcript, progress: nil)
    }
}

/// Errors raised when an adapter cannot satisfy the line-probability
/// contract. In particular, a malformed release must not silently shift
/// probabilities onto neighbouring transcript lines.
enum AdModelAdapterError: Error, Equatable, LocalizedError, Sendable {
    case invalidProbabilityCount(expected: Int, actual: Int)
    case invalidVerificationContext

    var errorDescription: String? {
        switch self {
        case .invalidVerificationContext: return "The ad verifier received invalid or mismatched context."
        case .invalidProbabilityCount(let expected, let actual):
            return "The ad model returned \(actual) line probabilities; expected \(expected)."
        }
    }
}

/// Release-side calibration metadata.
///
/// Isotonic releases use the pair-array representation emitted by the model
/// tooling:
///
///     { "method": "isotonic", "knots": [[0.0, 0.01], [1.0, 0.98]] }
///
/// Platt releases use either a/b or a two-value parameters array. Both forms
/// use the conventional increasing logistic mapping sigmoid(a * raw + b).
struct AdModelCalibration: Codable, Equatable, Sendable {
    let method: String
    let knots: [[Double]]
    let plattA: Double?
    let plattB: Double?

    private enum CodingKeys: String, CodingKey {
        case method
        case knots
        case plattA
        case plattB
        case parameters
        case a
        case b
        case slope
        case intercept
    }

    enum ValidationError: Error, Equatable, LocalizedError, Sendable {
        case unsupportedMethod(String)
        case emptyKnots
        case invalidKnotShape(index: Int)
        case nonFiniteKnot(index: Int)
        case rawValueOutOfRange(index: Int, value: Double)
        case calibratedValueOutOfRange(index: Int, value: Double)
        case rawValuesNotIncreasing(index: Int)
        case calibratedValuesNotMonotonic(index: Int)
        case missingPlattParameters

        var errorDescription: String? {
            switch self {
            case .unsupportedMethod(let method):
                return "Unsupported ad-model calibration method: \(method)."
            case .emptyKnots:
                return "An isotonic calibration requires at least one knot."
            case .invalidKnotShape(let index):
                return "Calibration knot \(index) must contain exactly two values."
            case .nonFiniteKnot(let index):
                return "Calibration knot \(index) contains a non-finite value."
            case .rawValueOutOfRange(let index, let value):
                return "Calibration knot \(index) has raw probability \(value) outside 0...1."
            case .calibratedValueOutOfRange(let index, let value):
                return "Calibration knot \(index) has calibrated probability \(value) outside 0...1."
            case .rawValuesNotIncreasing(let index):
                return "Calibration raw values must be strictly increasing (knot \(index))."
            case .calibratedValuesNotMonotonic(let index):
                return "Isotonic calibrated values must be non-decreasing (knot \(index))."
            case .missingPlattParameters:
                return "A Platt calibration requires finite a and b parameters."
            }
        }
    }

    /// Creates and validates release metadata before it can be attached to an
    /// adapter. Isotonic mappings require knots; Platt mappings require the
    /// two logistic parameters.
    init(
        method: String,
        knots: [[Double]] = [],
        plattA: Double? = nil,
        plattB: Double? = nil
    ) throws {
        switch method.lowercased() {
        case "isotonic":
            guard !knots.isEmpty else {
                throw ValidationError.emptyKnots
            }

            var previousRaw: Double?
            var previousCalibrated: Double?
            for (index, knot) in knots.enumerated() {
                guard knot.count == 2 else {
                    throw ValidationError.invalidKnotShape(index: index)
                }
                let raw = knot[0]
                let calibrated = knot[1]
                guard raw.isFinite, calibrated.isFinite else {
                    throw ValidationError.nonFiniteKnot(index: index)
                }
                guard (0.0...1.0).contains(raw) else {
                    throw ValidationError.rawValueOutOfRange(index: index, value: raw)
                }
                guard (0.0...1.0).contains(calibrated) else {
                    throw ValidationError.calibratedValueOutOfRange(
                        index: index, value: calibrated)
                }
                if let previousRaw, raw <= previousRaw {
                    throw ValidationError.rawValuesNotIncreasing(index: index)
                }
                if let previousCalibrated, calibrated < previousCalibrated {
                    throw ValidationError.calibratedValuesNotMonotonic(index: index)
                }
                previousRaw = raw
                previousCalibrated = calibrated
            }

            self.method = "isotonic"
            self.knots = knots
            self.plattA = nil
            self.plattB = nil

        case "platt":
            guard let plattA, let plattB,
                  plattA.isFinite, plattB.isFinite else {
                throw ValidationError.missingPlattParameters
            }
            self.method = "platt"
            self.knots = []
            self.plattA = plattA
            self.plattB = plattB

        default:
            throw ValidationError.unsupportedMethod(method)
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let method = try container.decode(String.self, forKey: .method)
        switch method.lowercased() {
        case "isotonic":
            let knots = try container.decode([[Double]].self, forKey: .knots)
            try self.init(method: method, knots: knots)
        case "platt":
            let parameters = try container.decodeIfPresent(
                [Double].self, forKey: .parameters)
            let explicitA = try container.decodeIfPresent(Double.self, forKey: .a)
            let namedA = try container.decodeIfPresent(Double.self, forKey: .slope)
            let storedA = try container.decodeIfPresent(Double.self, forKey: .plattA)
            let explicitB = try container.decodeIfPresent(Double.self, forKey: .b)
            let namedB = try container.decodeIfPresent(Double.self, forKey: .intercept)
            let storedB = try container.decodeIfPresent(Double.self, forKey: .plattB)
            let a = explicitA ?? namedA ?? storedA ?? parameters?.first
            let b = explicitB ?? namedB ?? storedB
                ?? parameters.flatMap { $0.count > 1 ? $0[1] : nil }
            if let parameters, parameters.count != 2 {
                throw ValidationError.missingPlattParameters
            }
            try self.init(method: method, plattA: a, plattB: b)
        default:
            throw ValidationError.unsupportedMethod(method)
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(method, forKey: .method)
        switch method {
        case "isotonic":
            try container.encode(knots, forKey: .knots)
        case "platt":
            if let plattA, let plattB {
                try container.encode(plattA, forKey: .a)
                try container.encode(plattB, forKey: .b)
            }
        default:
            break
        }
    }

    /// Applies an isotonic mapping with endpoint clamping and linear
    /// interpolation between knots, or a Platt logistic mapping.
    func calibratedProbability(for rawProbability: Double) -> Double {
        switch method {
        case "isotonic":
            guard let first = knots.first, let last = knots.last else {
                // This state is impossible for validated metadata. Keep the
                // method total if a future decoder changes the invariants.
                return 0.0
            }
            // A non-finite model output cannot be interpreted as evidence.
            // Use the conservative lower endpoint instead of leaking NaN into
            // the engine's log-odds calculations.
            guard rawProbability.isFinite else { return first[1] }
            let x = min(max(rawProbability, 0.0), 1.0)
            if x <= first[0] { return first[1] }
            if x >= last[0] { return last[1] }

            for pair in zip(knots, knots.dropFirst()) {
                let lower = pair.0
                let upper = pair.1
                guard x <= upper[0] else { continue }
                let span = upper[0] - lower[0]
                // Validation guarantees a positive span. Keep the fallback
                // for defensive use if a future decoder changes invariants.
                guard span > 0, span.isFinite else { return lower[1] }
                let fraction = (x - lower[0]) / span
                let value = lower[1] + fraction * (upper[1] - lower[1])
                return min(max(value, 0.0), 1.0)
            }
            return last[1]

        case "platt":
            guard let a = plattA, let b = plattB, rawProbability.isFinite else {
                return 0.0
            }
            let logit = a * min(max(rawProbability, 0.0), 1.0) + b
            // A branch-stable sigmoid avoids overflow for release parameters
            // with a large intercept.
            if logit >= 0 {
                let exponent = exp(-logit)
                return 1.0 / (1.0 + exponent)
            } else {
                let exponent = exp(logit)
                return exponent / (1.0 + exponent)
            }

        default:
            return 0.0
        }
    }

}

/// Adapter for the shipped v2 token-level tagger. The detector retains its
/// old decode path for parity tests, while the engine consumes only the
/// extracted (and, when present, calibrated) line probabilities.
struct AdModelV2Adapter: AdModelAdapter {
    private let detector: AdModelDetector
    private let calibration: AdModelCalibration?

    let version: String

    var isCalibrated: Bool { calibration != nil }

    init(detector: AdModelDetector, config: AdModelConfig) {
        self.detector = detector
        self.calibration = config.calibration
        self.version = config.modelVersion
    }

    /// Convenience initializer for focused tests and future factory code.
    init(
        detector: AdModelDetector,
        version: String = "v2",
        calibration: AdModelCalibration? = nil
    ) {
        self.detector = detector
        self.calibration = calibration
        self.version = version
    }

    func lineProbabilities(
        for transcript: [TranscriptSegment],
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [Double] {
        let raw = try await detector.lineProbabilities(transcript, progress: progress)
        guard raw.count == transcript.count else {
            throw AdModelAdapterError.invalidProbabilityCount(
                expected: transcript.count, actual: raw.count)
        }
        guard let calibration else { return raw }
        return raw.map { calibration.calibratedProbability(for: $0) }
    }
}
