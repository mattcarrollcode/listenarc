import SwiftData
import SwiftUI

/// Runs `action` (debounced) after a save that can change which episodes a
/// list shows, or their order. Lists fetch by hand rather than with @Query
/// because saves are frequent: playback checkpoints every few seconds, and
/// transcription checkpoints every couple of seconds while an episode is
/// prepared. Those change no membership, so they are compared field by field
/// and ignored.
private struct LibraryChangeObserver: ViewModifier {
    let action: () -> Void

    @Environment(\.modelContext) private var context
    @State private var task: Task<Void, Never>?
    /// What each episode seen in a save last looked like, as far as lists care.
    @State private var known = Known()

    final class Known {
        var states: [PersistentIdentifier: Membership] = [:]
    }

    /// The fields playlists filter and order on.
    struct Membership: Equatable {
        let completed: Bool
        let started: Bool
        let queuedAt: Date?
        let downloaded: Bool

        init(_ episode: Episode) {
            completed = episode.isCompleted
            started = episode.playPosition > 30
            queuedAt = episode.addedToQueueAt
            downloaded = episode.localFileName != nil
        }
    }

    func body(content: Content) -> some View {
        content.onReceive(NotificationCenter.default.publisher(for: ModelContext.didSave)) { note in
            guard matters(note) else { return }
            task?.cancel()
            task = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { action() }
            }
        }
    }

    private func matters(_ note: Notification) -> Bool {
        func ids(_ key: ModelContext.NotificationKey) -> [PersistentIdentifier] {
            note.userInfo?[key.rawValue] as? [PersistentIdentifier] ?? []
        }
        let added = ids(.insertedIdentifiers) + ids(.deletedIdentifiers)
        if added.contains(where: { $0.entityName == "Episode" || $0.entityName == "Podcast" }) { return true }
        var changed = false
        for id in ids(.updatedIdentifiers) {
            if id.entityName == "Podcast" { changed = true; continue }
            guard id.entityName == "Episode",
                  let episode: Episode = context.registeredModel(for: id) else { continue }
            let state = Membership(episode)
            if known.states.updateValue(state, forKey: id) != state { changed = true }
        }
        return changed
    }
}

extension View {
    func onLibraryChange(perform action: @escaping () -> Void) -> some View {
        modifier(LibraryChangeObserver(action: action))
    }
}
