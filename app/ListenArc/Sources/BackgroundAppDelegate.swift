import Foundation
import UIKit
import CloudKit

// MARK: - App delegate

private final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
/// Owns launch-time background registration and URL-session event delivery.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions:
                        [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // This delegate callback is the last safe registration point. A SwiftUI
        // view task is too late and might never run on a background relaunch.
        BackgroundWork.registerLaunchHandlers()
        DiagnosticContext.snapshot(reason: "delegate_launch")
        BackgroundDownloader.shared.activate()
        return true
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        // UIKit hands this over as a non-Sendable closure; it is documented to
        // be called on the main thread, so hop back there to invoke it.
        let box = UncheckedBox(completionHandler)
        Diagnostics.emit("download.system_delivery", fields: ["identifier": identifier])
        BackgroundDownloader.shared.systemCompletionHandler = {
            DispatchQueue.main.async { box.value() }
        }
        BackgroundDownloader.shared.activate()
    }

    func applicationProtectedDataDidBecomeAvailable(_ application: UIApplication) {
        DiagnosticContext.snapshot(reason: "protected_data_available")
        LibrarySyncCoordinator.shared.requestSync()
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        guard CKNotification(fromRemoteNotificationDictionary: userInfo)?.containerIdentifier == CloudLibrarySync.containerIdentifier else {
            completionHandler(.noData); return
        }
        let callback = UncheckedBox(completionHandler)
        Task { @MainActor in
            let completed = await LibrarySyncCoordinator.shared.backgroundSync()
            callback.value(completed ? .newData : .noData)
        }
    }

    func applicationProtectedDataWillBecomeUnavailable(_ application: UIApplication) {
        DiagnosticContext.snapshot(reason: "protected_data_will_become_unavailable")
    }
}
