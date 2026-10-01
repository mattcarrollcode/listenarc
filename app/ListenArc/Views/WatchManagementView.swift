import SwiftData
import SwiftUI

/// Watch copies are chosen here from the Queue, not from the subscription list.
struct WatchManagementView: View {
    @Query(filter: #Predicate<Episode> { $0.addedToQueueAt != nil },
           sort: \Episode.addedToQueueAt) private var queued: [Episode]

    private var selected: [Episode] {
        queued.filter { $0.watchRequestedAt != nil || WatchSync.shared.onWatch.contains($0.episodeID) }
    }
    private var available: [Episode] {
        let ids = Set(selected.map(\.episodeID))
        return queued.filter { !ids.contains($0.episodeID) }
    }

    var body: some View {
        List {
            Section {
                Text("Choose episodes from the Queue to take with you. Each finishes all four preparation steps before sending. Removing it from the Queue also removes its Watch copy.")
                    .font(.footnote).foregroundStyle(Palette.secondary)
                if !WatchSync.shared.isAvailable {
                    Label("Pair your Apple Watch and install ListenArc to send episodes.",
                          systemImage: "applewatch.slash")
                }
            }
            if queued.isEmpty {
                ContentUnavailableView("Nothing up next", systemImage: "text.append",
                                       description: Text("Add an episode to the Queue first."))
            } else {
                if !selected.isEmpty {
                    Section("Selected for Apple Watch") { rows(selected) }
                }
                if !available.isEmpty {
                    Section("Add from the Queue") { rows(available) }
                }
            }
        }
        .navigationTitle("Apple Watch")
        .navigationBarTitleDisplayMode(.inline)
        .task { WatchSync.shared.sync() }
    }

    private func rows(_ episodes: [Episode]) -> some View {
        ForEach(episodes) { episode in
            VStack(alignment: .leading, spacing: 8) {
                Text(episode.podcast?.title ?? "").font(.caption).foregroundStyle(Palette.secondary)
                Text(episode.title).font(.headline)
                WatchSendRow(episode: episode)
            }
            .padding(.vertical, 4)
        }
    }
}
