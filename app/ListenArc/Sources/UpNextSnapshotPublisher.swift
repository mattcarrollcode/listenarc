import Foundation
import SwiftData
import WidgetKit

extension UpNextSnapshot {
    /// Writes the queue's state for the widgets, and reloads them only when
    /// it changed.
    @MainActor
    static func publish(from context: ModelContext) {
        guard let url = fileURL else { return }
        let descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.addedToQueueAt != nil },
            sortBy: [SortDescriptor(\Episode.addedToQueueAt)])
        let queued = ((try? context.fetch(descriptor)) ?? []).sorted(by: Episode.queuePrecedes)
        let readiness = queued.map { Pipeline.forecast(for: $0).isComplete }
        let adCounts = queued.map { $0.processing == .ready ? $0.activeAdCount : 0 }
        let snapshot = UpNextSnapshot(
            items: queued.prefix(3).enumerated().map { index, episode in
                Item(title: episode.title,
                     show: episode.podcast?.title ?? "",
                     ready: readiness[index],
                     adCount: adCounts[index],
                     minutesLeft: Int(exactly: (max(0, episode.duration - episode.playPosition) / 60).rounded(.towardZero)) ?? 0)
            },
            readyCount: readiness.filter { $0 }.count,
            total: queued.count,
            adsToSkip: zip(readiness, adCounts).reduce(0) { $0 + ($1.0 ? $1.1 : 0) },
            updated: .now)
        if let existing = load(), existing.matches(snapshot) { return }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
        WidgetCenter.shared.reloadAllTimelines()
    }
}
