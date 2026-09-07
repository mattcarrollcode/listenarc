import Foundation

/// Admission is deliberately a value type so ordering and promotion can be
/// tested without SwiftData, tasks, or a simulator. The pipeline is the sole
/// owner; foreground and background callers request work through it.
struct PreparationCoordinator: Sendable, Equatable {
    enum Decision: Equatable {
        case duplicate
        case started
        case queued(position: Int)
    }

    private(set) var running: Set<String> = []
    private(set) var waiting: [String] = []

    mutating func admit(_ episodeID: String, capacity: Int) -> Decision {
        guard !running.contains(episodeID), !waiting.contains(episodeID)
        else { return .duplicate }
        if running.count < max(1, capacity) {
            running.insert(episodeID)
            return .started
        }
        waiting.append(episodeID)
        return .queued(position: waiting.count)
    }

    mutating func finish(_ episodeID: String, capacity: Int) -> String? {
        guard running.remove(episodeID) != nil else { return nil }
        return promoteIfPossible(capacity: capacity)
    }

    mutating func cancel(_ episodeID: String, capacity: Int) -> String? {
        if let index = waiting.firstIndex(of: episodeID) {
            waiting.remove(at: index)
            return nil
        }
        guard running.remove(episodeID) != nil else { return nil }
        return promoteIfPossible(capacity: capacity)
    }

    func isPending(_ episodeID: String) -> Bool {
        running.contains(episodeID) || waiting.contains(episodeID)
    }

    func position(of episodeID: String) -> Int? {
        guard let index = waiting.firstIndex(of: episodeID) else { return nil }
        return index + 1
    }

    private mutating func promoteIfPossible(capacity: Int) -> String? {
        guard running.count < max(1, capacity), !waiting.isEmpty else { return nil }
        let promoted = waiting.removeFirst()
        running.insert(promoted)
        return promoted
    }
}

/// Compatibility name retained for tests and callers while ownership is made
/// explicit in the production pipeline.
typealias PipelineAdmission = PreparationCoordinator

/// Process-local guard paired with the durable generation stored on Episode.
/// A superseded run cannot finish, pause, or publish delayed callbacks into
/// the replacement run's state.
struct PreparationGenerationRegistry: Sendable {
    private(set) var active: [String: String] = [:]

    mutating func begin(_ episodeID: String, generation: String = UUID().uuidString) -> String {
        active[episodeID] = generation
        return generation
    }

    func accepts(_ generation: String, for episodeID: String) -> Bool {
        active[episodeID] == generation
    }

    mutating func finish(_ generation: String, for episodeID: String) -> Bool {
        guard accepts(generation, for: episodeID) else { return false }
        active.removeValue(forKey: episodeID)
        return true
    }
}

/// Owns the scarce transcription slots and every continuation waiting for one.
/// A waiter is removed before it is resumed, so cancellation, promotion, and
/// replacement can race without resuming a continuation twice.
@MainActor
final class TranscriptionCapacityCoordinator {
    private struct Waiter {
        let episodeID: String
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let capacity: Int
    private(set) var running: Set<String> = []
    private var waiters: [Waiter] = []

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    var waitingEpisodeIDs: [String] { waiters.map(\.episodeID) }

    func acquire(
        _ episodeID: String,
        queued: (Int) -> Void = { _ in }
    ) async -> Bool {
        let diagnosticSpan = DiagnosticSpan.begin("PreparationCoordinator.acquire")
        defer { diagnosticSpan?.end() }
        Diagnostics.emit("speech.capacity", episode: episodeID,
                         fields: ["active": "\(running.count)", "waiting": "\(waiters.count)", "capacity": "\(capacity)"])
        if running.contains(episodeID) { return true }
        if running.count < capacity {
            running.insert(episodeID)
            return true
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                waiters.append(Waiter(
                    episodeID: episodeID, continuation: continuation))
                queued(waiters.count)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel(episodeID)
            }
        }
    }

    func release(_ episodeID: String) {
        let diagnosticSpan = DiagnosticSpan.begin("PreparationCoordinator.release")
        defer { diagnosticSpan?.end() }
        guard running.remove(episodeID) != nil else { return }
        promoteIfPossible()
    }

    func cancel(_ episodeID: String) {
        let diagnosticSpan = DiagnosticSpan.begin("PreparationCoordinator.cancel")
        defer { diagnosticSpan?.end() }
        if let index = waiters.firstIndex(where: { $0.episodeID == episodeID }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume(returning: false)
            return
        }
        // An active analyzer retains its slot until its owner's defer releases
        // it after shutdown. Canceling admission must not start a second one.
    }

    private func promoteIfPossible() {
        guard running.count < capacity, !waiters.isEmpty else { return }
        let waiter = waiters.removeFirst()
        running.insert(waiter.episodeID)
        waiter.continuation.resume(returning: true)
    }
}
