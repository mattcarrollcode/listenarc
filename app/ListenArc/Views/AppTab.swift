import Foundation

/// The four tabs. Up Next is home; Settings lives in Library's toolbar.
enum AppTab: String, CaseIterable, Sendable {
    case upNext
    case latest
    case library
    case search
}

/// Earlier builds stored the last tab as an Int under `startTab`:
/// 0 Library, 1 Feed, 2 Queue, 3 Search (retired), 4 Settings.
enum AppTabMigration {
    static let legacyKey = "startTab"

    static func migrate(defaults: UserDefaults = .standard) {
        guard defaults.string(forKey: AppDefaults.selectedTabKey) == nil,
              let legacy = defaults.object(forKey: legacyKey) as? Int else { return }
        defaults.set(tab(forLegacy: legacy).rawValue, forKey: AppDefaults.selectedTabKey)
        defaults.removeObject(forKey: legacyKey)
    }

    static func tab(forLegacy value: Int) -> AppTab {
        switch value {
        case 1: .latest
        case 2: .upNext
        default: .library
        }
    }
}
