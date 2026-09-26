import Foundation

/// Background downloads and background processing.
///
/// Two mechanisms, because iOS treats them differently:
///
/// * **Downloads** use a background `URLSession`, which the system continues
///   after the app is suspended and even after it is terminated. Completion is
///   delivered by relaunching the app into the background.
/// * **Transcription, ad detection, and chapters** run in the foreground, in
///   the leaving grace window, and in `BGProcessingTask`s, which the system
///   schedules when the device is idle — typically overnight on the charger.
///   They are discretionary: iOS decides when.
///
/// None of it shows system UI. The app no longer submits continued-processing
/// tasks (docs/plans/archive/SILENT-BACKGROUND-PREPARATION.md, G4), so background work is
/// an optimisation, never a guarantee: everything also happens in the
/// foreground, and every stage is resumable.
enum BackgroundIdentifiers {
    static let processing = "app.listenarc.processing"
    /// The same work, requested only while connected to power.
    static let processingOnPower = "app.listenarc.processing.power"
    static let processingIdentifiers = [processing, processingOnPower]
    static let refresh = "app.listenarc.refresh"
    static let downloadSession = "app.listenarc.downloads"

    /// Continued-processing slots from earlier builds. Nothing submits them
    /// any more. They stay permitted and registered for one release, with
    /// handlers that complete at once, because iOS terminates an app when a
    /// permitted identifier with a pending request has no registered
    /// handler. Remove them from Info.plist in the release after.
    static let retiredContinuedSlots = ["app.listenarc.prepare.0", "app.listenarc.prepare.1"]
}
