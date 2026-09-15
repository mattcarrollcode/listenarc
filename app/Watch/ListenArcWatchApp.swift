import SwiftUI
import WatchKit

@main
struct ListenArcWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var appDelegate
    init() {
        WatchSession.shared.activate()
    }

    var body: some Scene {
        WindowGroup {
            WatchLibraryView()
                .environment(WatchLibrary.shared)
                .environment(WatchPlayer.shared)
                .tint(Palette.tint)
        }
    }
}
