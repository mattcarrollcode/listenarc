import Darwin
import Foundation

// MARK: - Background window history

/// One window of runtime and what it achieved. The history is how the device
/// acceptance in docs/plans/archive/SILENT-BACKGROUND-PREPARATION.md is judged.
struct BackgroundWindowRecord: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    let kind: String
    let onPower: Bool
    let startedAt: Date
    let seconds: Double
    let cpuSeconds: Double
    let stagesCompleted: Int
    let chaptersCompleted: Int
    let episodesAdvanced: Int
    let outcome: String
}

enum BackgroundRunHistory {
    static let key = "backgroundWindowHistory"
    static let limit = 20

    static func record(_ entry: BackgroundWindowRecord,
                       defaults: UserDefaults = .standard) {
        var entries = load(defaults: defaults)
        entries.insert(entry, at: 0)
        if let data = try? JSONEncoder().encode(Array(entries.prefix(limit))) {
            defaults.set(data, forKey: key)
        }
    }

    /// Newest first.
    static func load(defaults: UserDefaults = .standard) -> [BackgroundWindowRecord] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([BackgroundWindowRecord].self, from: data)) ?? []
    }
}

/// Measures one window from the moment it is created.
@MainActor
struct BackgroundWindowMeter {
    let kind: PreparationWindow
    private let startedAt = Date.now
    private let cpuAtStart = Self.processCPUSeconds()
    private let stagesAtStart = BackgroundRuntime.stageCompletions
    private let chaptersAtStart = BackgroundRuntime.chapterCompletions
    private let onPower = BackgroundRuntime.isOnExternalPower

    init(kind: PreparationWindow) {
        self.kind = kind
    }

    /// `endedAt` is when the work stopped, for a window recorded only later:
    /// a grace window whose stages all ended before the app returned.
    func finish(outcome: String, episodesAdvanced: Int = 0, endedAt: Date? = nil) {
        let record = BackgroundWindowRecord(
            kind: kind.rawValue, onPower: onPower, startedAt: startedAt,
            seconds: max(0, (endedAt ?? .now).timeIntervalSince(startedAt)),
            cpuSeconds: max(0, Self.processCPUSeconds() - cpuAtStart),
            stagesCompleted: BackgroundRuntime.stageCompletions - stagesAtStart,
            chaptersCompleted: BackgroundRuntime.chapterCompletions - chaptersAtStart,
            episodesAdvanced: episodesAdvanced, outcome: outcome)
        BackgroundRunHistory.record(record)
        Diagnostics.emit("window.end", outcome: outcome, fields: [
            "kind": record.kind, "on_power": "\(record.onPower)",
            "seconds": "\(record.seconds)", "cpu_seconds": "\(record.cpuSeconds)",
            "stages": "\(record.stagesCompleted)", "chapters": "\(record.chaptersCompleted)",
            "advanced": "\(record.episodesAdvanced)"])
    }

    /// User plus system CPU time of this process so far.
    static func processCPUSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func seconds(_ value: timeval) -> Double {
            Double(value.tv_sec) + Double(value.tv_usec) / 1_000_000
        }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }
}
