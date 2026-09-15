import WatchKit
import WatchConnectivity

/// Keep WatchConnectivity's wake alive until delivered files and their index
/// are committed. Every background task must be completed, including expiry.
@MainActor
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    private var pending: Set<WKRefreshBackgroundTask> = []
    private var check: Task<Void, Never>?

    func handle(_ backgroundTasks: Set<WKRefreshBackgroundTask>) {
        for task in backgroundTasks {
            if task is WKWatchConnectivityRefreshBackgroundTask {
                pending.insert(task)
                task.expirationHandler = { [weak self, weak task] in
                    Task { @MainActor in
                        guard let task else { return }
                        self?.complete(task)
                    }
                }
            } else if let snapshot = task as? WKSnapshotRefreshBackgroundTask {
                snapshot.setTaskCompleted(restoredDefaultState: true,
                                          estimatedSnapshotExpiration: .distantFuture, userInfo: nil)
            } else {
                task.setTaskCompletedWithSnapshot(false)
            }
        }
        guard !pending.isEmpty, check == nil else { return }
        check = Task { @MainActor [weak self] in
            while let self, !self.pending.isEmpty, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                if WCSession.default.activationState == .activated,
                   !WCSession.default.hasContentPending,
                   !WatchSession.shared.hasPendingDeliveries {
                    for task in self.pending { self.complete(task) }
                }
            }
            self?.check = nil
        }
    }

    private func complete(_ task: WKRefreshBackgroundTask) {
        guard pending.remove(task) != nil else { return }
        task.expirationHandler = nil
        task.setTaskCompletedWithSnapshot(false)
        if pending.isEmpty {
            check?.cancel()
            check = nil
        }
    }
}
