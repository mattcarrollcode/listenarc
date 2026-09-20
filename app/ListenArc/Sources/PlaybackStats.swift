import Foundation
import LibraryTransferCore

/// Seconds of ads skipped, by day, for "Saved 41 min of ads this week".
/// Stored as a small dictionary keyed by calendar day and pruned to 30 days.
enum PlaybackStats {
    static let key = "adSecondsSkippedByDay"
    static let componentsKey = "libraryStatisticsComponents"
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
        let key = dayKey(date, calendar: calendar)
        var components = syncComponents(defaults: defaults)
        let author = defaults.string(forKey: "librarySyncInstallationID") ?? UUID().uuidString
        defaults.set(author, forKey: "librarySyncInstallationID")
        var component = components[author] ?? LibraryStatisticsComponent()
        // Undo cannot make the visible total negative, while the counter itself
        // stays monotone and can be merged after arbitrarily delayed delivery.
        let delta = seconds < 0 ? max(seconds, -(byDay(defaults)[key] ?? 0)) : seconds
        component.add(delta, day: key); components[author] = component
        if let encoded = try? TransferFiles.encoder().encode(components) { defaults.set(encoded, forKey: componentsKey) }
        var days = LibraryStatisticsComponent.totals(Array(components.values))
        if let cutoff = calendar.date(byAdding: .day, value: -retentionDays, to: date) {
            let oldest = dayKey(cutoff, calendar: calendar)
            days = days.filter { $0.key >= oldest }
        }
        defaults.set(days, forKey: Self.key)
    }

    static func syncComponents(defaults: UserDefaults = .standard) -> [String: LibraryStatisticsComponent] {
        if let data = defaults.data(forKey: componentsKey), let components = try? JSONDecoder().decode([String: LibraryStatisticsComponent].self, from: data) { return components }
        let days = byDay(defaults)
        guard !days.isEmpty else { return [:] }
        var baseline = LibraryStatisticsComponent(); baseline.positive = days
        let id = "baseline-" + UUID().uuidString
        let components = [id: baseline]
        if let data = try? TransferFiles.encoder().encode(components) { defaults.set(data, forKey: componentsKey) }
        return components
    }

    static func applySyncComponents(_ components: [String: LibraryStatisticsComponent], defaults: UserDefaults = .standard) throws {
        var merged = syncComponents(defaults: defaults)
        guard Set(merged.keys).union(components.keys).count <= 128 else { throw TransferError.invalid("too many statistics authors") }
        for (author, incoming) in components {
            var component = merged[author] ?? LibraryStatisticsComponent()
            try component.merge(incoming); merged[author] = component
        }
        defaults.set(try TransferFiles.encoder().encode(merged), forKey: componentsKey)
        let oldest = dayKey(Calendar.current.date(byAdding: .day, value: -retentionDays, to: .now) ?? .distantPast, calendar: .current)
        defaults.set(LibraryStatisticsComponent.totals(Array(merged.values)).filter { $0.key >= oldest }, forKey: key)
    }

    private static func byDay(_ defaults: UserDefaults) -> [String: Double] {
        defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
    }

    private static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
