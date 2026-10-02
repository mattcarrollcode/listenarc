import SwiftData
import SwiftUI

/// Runs `action` (debounced) after a save that can change which episodes a
/// list shows. Lists fetch by hand rather than with @Query because playback
/// checkpoints save every few seconds; those saves touch only the playing
/// episode and are ignored unless it finished or left the Queue.
private struct LibraryChangeObserver: ViewModifier {
    let action: () -> Void

    @Environment(PlayerService.self) private var player
    @State private var task: Task<Void, Never>?
    @State private var seen: (id: PersistentIdentifier, completed: Bool, queued: Bool)?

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
        if !ids(.insertedIdentifiers).isEmpty || !ids(.deletedIdentifiers).isEmpty { return true }
        let updated = ids(.updatedIdentifiers)
        guard let current = player.current else { return !updated.isEmpty }
        if updated.contains(where: { $0 != current.persistentModelID }) { return true }
        let state = (id: current.persistentModelID, completed: current.isCompleted,
                     queued: current.addedToQueueAt != nil)
        defer { seen = state }
        guard let seen, seen.id == state.id else { return !updated.isEmpty }
        return seen.completed != state.completed || seen.queued != state.queued
    }
}

extension View {
    func onLibraryChange(perform action: @escaping () -> Void) -> some View {
        modifier(LibraryChangeObserver(action: action))
    }
}
