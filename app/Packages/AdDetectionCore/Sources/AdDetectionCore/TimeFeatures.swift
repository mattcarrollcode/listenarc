import Foundation

/// Per-word episode timing inputs. Mirrors
/// ad-detection-model/text_ads/time_features.py exactly; the shared golden
/// fixture (tests/fixtures/time-features-golden.json) pins both.
///
/// Each word gets five Float32 values from its start `t` and the duration `D`
/// of the exact transcribed audio asset: log-scaled elapsed time, runtime and
/// remaining time, relative position, and an "available" flag. A word whose
/// timing can't be trusted gets the absent state: five zeros.
public enum TimeFeatures {
    public static let schema = "listenarc-time-v1"
    public static let count = 5
    public static let capSeconds = 86_400.0
    public static let overshootSeconds = 1.0
    public static let spec = "listenarc-time-v1|elapsed,runtime,relative,remaining,available|log1p(clamp(x,0,86400))/log1p(86400)|absent=zeros|overshoot=1"
    /// SHA-256 of `spec`; packaged runtime configs must declare this digest.
    public static let digest = "9a87c06b8141725052e1f423a910fbf8dbe3772b3bc4da288cba188e9f754c52"

    private static let logCap = log1p(capSeconds)

    private static func scaled(_ seconds: Double) -> Double {
        log1p(min(max(seconds, 0), capSeconds)) / logCap
    }

    public static func wordVector(start: Double?, duration: Double?) -> [Float] {
        guard let start, let duration, start.isFinite, duration.isFinite, duration > 0,
              start >= 0, start <= duration + overshootSeconds else {
            return Array(repeating: 0, count: count)
        }
        let t = min(start, duration)
        return [scaled(t), scaled(duration), min(max(t / duration, 0), 1), scaled(duration - t), 1]
            .map { Float($0) }
    }

    public static func vectors(words: [ModelWord], duration: Double?) -> [[Float]] {
        words.map { wordVector(start: $0.start, duration: duration) }
    }
}
