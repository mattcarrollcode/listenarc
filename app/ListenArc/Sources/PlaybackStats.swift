import Foundation

/// Seconds of ads skipped, by day, for "Saved 41 min of ads this week".
/// Stored as a small dictionary keyed by calendar day and pruned to 30 days.
enum PlaybackStats {
    static let key = "adSecondsSkippedByDay"
    private static let retentionDays = 30

    static func record(skipped seconds: Double, at date: Date = .now,
                       defaults: UserDefaults = .standard) {
        adjust(by: seconds, at: date, defaults: defaults)
    }

    /// An undone skip gives its time back.
    static func revert(skipped seconds: Double, at date: Date = .now,
                       defaults: UserDefaults = .standard) {
        adjust(by: -seconds, at: date, defaults: defaults)
    }

    /// The last seven days, including today.
    static func savedThisWeek(now: Date = .now, defaults: UserDefaults = .standard,
                              calendar: Calendar = .current) -> Double {
        let days = byDay(defaults)
        return (0..<7).reduce(0) { total, offset in
            guard let day = calendar.date(byAdding: .day, value: -offset, to: now) else {
                return total
            }
            return total + (days[dayKey(day, calendar: calendar)] ?? 0)
        }
    }

    private static func adjust(by seconds: Double, at date: Date, defaults: UserDefaults) {
        guard seconds.isFinite, seconds != 0 else { return }
        let calendar = Calendar.current
        var days = byDay(defaults)
        let key = dayKey(date, calendar: calendar)
        days[key] = max(0, (days[key] ?? 0) + seconds)
        if let cutoff = calendar.date(byAdding: .day, value: -retentionDays, to: date) {
            let oldest = dayKey(cutoff, calendar: calendar)
            days = days.filter { $0.key >= oldest }
        }
        defaults.set(days, forKey: Self.key)
    }

    private static func byDay(_ defaults: UserDefaults) -> [String: Double] {
        defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
    }

    private static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
