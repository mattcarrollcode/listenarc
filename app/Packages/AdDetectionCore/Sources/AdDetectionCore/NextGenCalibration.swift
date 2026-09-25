import Foundation

/// The probability map shipped with a checkpoint; shared with Python PlattMap.
public struct NextGenPlattMap: Codable, Sendable {
    public let method: String
    public let slope: Double
    public let intercept: Double

    public func probability(logit: Double) -> Double {
        // Python first converts logits to probabilities clipped to 1e-6.
        let bounded = max(-13.815509557963773, min(13.815509557963773, logit))
        let calibrated = max(-30, min(30, slope * bounded + intercept))
        return 1 / (1 + exp(-calibrated))
    }

    public var isValid: Bool { method == "platt" && slope.isFinite && intercept.isFinite }
}
