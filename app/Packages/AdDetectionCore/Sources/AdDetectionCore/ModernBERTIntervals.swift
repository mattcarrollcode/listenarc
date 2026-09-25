import Foundation

/// The half-open token range emitted by a bounded ModernBERT runtime.
/// Special tokens are represented by ordinary indices; callers decide whether
/// to include them in a model window before converting the range to time.
public struct ModernBERTTokenRange: Codable, Equatable, Sendable {
    public let start: Int
    public let end: Int

    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }
}

/// Time assigned to one model token. Token indices must be contiguous and
/// zero-based when passed to `ModernBERTIntervalConverter`.
public struct ModernBERTTokenTiming: Codable, Equatable, Sendable {
    public let index: Int
    public let start: Double
    public let end: Double

    public init(index: Int, start: Double, end: Double) {
        self.index = index
        self.start = start
        self.end = end
    }
}

public struct ModernBERTTimeInterval: Codable, Equatable, Sendable {
    public let start: Double
    public let end: Double

    public init(start: Double, end: Double) {
        self.start = start
        self.end = end
    }
}

public enum ModernBERTIntervalConversionError: Error, Equatable, Sendable {
    case invalidTokenRange
    case invalidTimeInterval
    case emptyTokenTimings
    case invalidTokenTiming(Int)
    case nonContiguousTokenIndex(expected: Int, actual: Int)
    case noOverlappingTokens
    case invalidMinimumOverlap
}

/// Pure conversion at the runtime boundary. Keeping this in AdDetectionCore
/// makes token-to-time behavior identical in the app and replay tooling and
/// avoids making a model format or CoreML implementation part of the contract.
public enum ModernBERTIntervalConverter {
    public static func timeInterval(
        for tokenRange: ModernBERTTokenRange,
        in timings: [ModernBERTTokenTiming]
    ) throws -> ModernBERTTimeInterval {
        try validate(timings)
        guard tokenRange.start >= 0,
              tokenRange.end > tokenRange.start,
              tokenRange.end <= timings.count else {
            throw ModernBERTIntervalConversionError.invalidTokenRange
        }
        let selected = timings[tokenRange.start..<tokenRange.end]
        guard let first = selected.first, let last = selected.last else {
            throw ModernBERTIntervalConversionError.invalidTokenRange
        }
        return ModernBERTTimeInterval(start: first.start, end: last.end)
    }

    /// Returns the smallest half-open token range whose tokens overlap the
    /// requested time interval. `minimumOverlap` is the fraction of each
    /// selected token that must lie inside the interval.
    public static func tokenRange(
        for interval: ModernBERTTimeInterval,
        in timings: [ModernBERTTokenTiming],
        minimumOverlap: Double = 0
    ) throws -> ModernBERTTokenRange {
        try validate(timings)
        guard interval.start.isFinite, interval.end.isFinite,
              interval.end > interval.start else {
            throw ModernBERTIntervalConversionError.invalidTimeInterval
        }
        guard minimumOverlap.isFinite, (0...1).contains(minimumOverlap) else {
            throw ModernBERTIntervalConversionError.invalidMinimumOverlap
        }

        let selected = timings.indices.filter { index in
            let timing = timings[index]
            let overlap = max(0, min(timing.end, interval.end) -
                max(timing.start, interval.start))
            return overlap > 0 && overlap / (timing.end - timing.start) >= minimumOverlap
        }
        guard let first = selected.first, let last = selected.last else {
            throw ModernBERTIntervalConversionError.noOverlappingTokens
        }
        return ModernBERTTokenRange(start: first, end: last + 1)
    }

    private static func validate(_ timings: [ModernBERTTokenTiming]) throws {
        guard !timings.isEmpty else {
            throw ModernBERTIntervalConversionError.emptyTokenTimings
        }
        for (position, timing) in timings.enumerated() {
            guard timing.start.isFinite, timing.end.isFinite,
                  timing.end > timing.start else {
                throw ModernBERTIntervalConversionError.invalidTokenTiming(position)
            }
            guard timing.index == position else {
                throw ModernBERTIntervalConversionError.nonContiguousTokenIndex(
                    expected: position, actual: timing.index)
            }
            if position > 0, timing.start < timings[position - 1].start ||
                timing.end < timings[position - 1].end {
                throw ModernBERTIntervalConversionError.invalidTokenTiming(position)
            }
        }
    }
}
