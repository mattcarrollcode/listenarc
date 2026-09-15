import SwiftUI

@main
struct ListenArcWatchApp: App {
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
