import Foundation

/// Quarter-speed steps match the Watch's two-button speed control. Invalid
/// stored preferences recover to normal speed without starting playback.
enum WatchPlaybackSpeed {
    static func normalized(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 1 }
        return min(3, max(0.5, (value * 4).rounded() / 4))
    }

    static func label(_ value: Double) -> String {
        normalized(value).formatted(.number.precision(.fractionLength(0...2))) + "×"
    }
}
