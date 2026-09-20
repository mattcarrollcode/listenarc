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
        let ready = queued.filter { Pipeline.forecast(for: $0).isComplete }
        let snapshot = UpNextSnapshot(
            items: queued.prefix(3).map { episode in
                Item(title: episode.title,
                     show: episode.podcast?.title ?? "",
                     ready: Pipeline.forecast(for: episode).isComplete,
                     adCount: episode.processing == .ready ? episode.activeAdSegments.count : 0,
                     minutesLeft: Int(max(0, episode.duration - episode.playPosition) / 60))
            },
            readyCount: ready.count,
            total: queued.count,
            adsToSkip: ready.reduce(0) { $0 + $1.activeAdSegments.count },
            updated: .now)
        if let existing = load(), existing.matches(snapshot) { return }
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: url, options: .atomic)
        WidgetCenter.shared.reloadAllTimelines()
    }
}
