import Foundation
import BackgroundTasks
import CryptoKit
import SwiftData
import UIKit
import OSLog

/// Background downloads and background processing.
///
/// Two distinct mechanisms, because iOS treats them differently:
///
/// * **Downloads** use a background `URLSession`, which the system continues
///   after the app is suspended and even after it is terminated. Completion is
///   delivered by relaunching the app into the background.
/// * **Transcription and ad detection** use `BGProcessingTask`, which the
///   system schedules when the device is idle and (as we request) charging.
///   It is discretionary: iOS decides when, and may decide never.
///
/// Because of that second point, background processing is treated as an
/// optimisation, never a guarantee. Everything it does is also done in the
/// foreground, and every stage is resumable.
enum BackgroundIdentifiers {
    static let processing = "app.listenarc.processing"
    static let refresh = "app.listenarc.refresh"
    static let continuedPrefix = "app.listenarc.prepare."
    static let downloadSession = "app.listenarc.downloads"

    /// Concrete continued-processing identifiers. `BGTaskScheduler.register`
    /// **rejects a wildcard identifier** —
    /// registering `app.listenarc.prepare.*` logs "Registration rejected; …
    /// is not advertised in the application's Info.plist" and returns false,
    /// even though `BGTaskSchedulerPermittedIdentifiers` advertises exactly
    /// that wildcard. The plist wildcard only permits the concrete names
    /// below; each one still has to be registered by name at launch.
    ///
    /// These are deliberately unrelated to pipeline concurrency: slot 0 is
    /// the queue drainer and slot 1 is the direct, jump-the-queue request. The
    /// Info.plist permits exactly these names, so keeping them concrete also
    /// prevents a permitted-but-unregistered submission from terminating us.
    static let continuedDrainer = "\(continuedPrefix)0"
    static let continuedDirect = "\(continuedPrefix)1"
    static let continuedSlots = [continuedDrainer, continuedDirect]
}
