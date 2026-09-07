import Foundation
import UIKit
import Darwin

@MainActor
enum DiagnosticContext {
    private static var observers: [NSObjectProtocol] = []

    static func updateObservers() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        guard DiagnosticRecorder.shared.isEnabled else { return }
        for name in [Notification.Name.NSProcessInfoPowerStateDidChange,
                     ProcessInfo.thermalStateDidChangeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { notification in
                guard DiagnosticRecorder.shared.isEnabled else { return }
                let reason = notification.name.rawValue
                Task { @MainActor in snapshot(reason: reason) }
            })
        }
    }

    private static var hardwareClass: String {
        var system = utsname()
        guard uname(&system) == 0 else { return "unknown" }
        return withUnsafePointer(to: &system.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(cString: $0) }
        }
    }
    static func snapshot(reason: @autoclosure () -> String) {
        guard DiagnosticRecorder.shared.isEnabled else { return }
        Diagnostics.emit("context.snapshot", fields: fields(reason: reason()))
    }

    /// Explicit export is allowed to report current context without enabling
    /// collection or presenting it as historical evidence.
    static func exportSnapshot() -> [String: String] { fields(reason: "export_time") }

    private static func fields(reason: String) -> [String: String] {
        let process = ProcessInfo.processInfo
        return [
            "reason": reason, "app": AppVersion.display, "build": AppVersion.build,
            "commit": AppVersion.commit, "source": AppVersion.sourceHash,
            "os": process.operatingSystemVersionString, "hardware_class": hardwareClass,
            "application_state": "\(UIApplication.shared.applicationState.rawValue)",
            "protected_data": "\(UIApplication.shared.isProtectedDataAvailable)",
            "low_power": "\(process.isLowPowerModeEnabled)", "thermal": "\(process.thermalState.rawValue)",
            "charging": "\(UIDevice.current.batteryState.rawValue)",
            "system_task_live": "\(BackgroundRuntime.hasLiveSystemTask)",
            "grant_ids": BackgroundRuntime.diagnosticGrantIDs.sorted().joined(separator: ","),
            "prior_launch": DiagnosticRecorder.shared.priorLaunchStatus,
            "locale": Locale.current.identifier,
            "charging_preference": "\(UserDefaults.standard.bool(forKey: AppDefaults.prepareOnlyWhileChargingKey))",
            "automatic_queue": "\(UserDefaults.standard.bool(forKey: AppDefaults.autoPrepareQueuedEpisodesKey))"
        ]
    }
}
