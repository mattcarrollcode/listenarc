import UIKit

/// When to ask for an App Store review: once a listener has kept a few ad
/// skips, and at most once per version. iOS still decides whether the prompt
/// appears (never in TestFlight, at most three times a year).
enum ReviewPrompt {
    static let keptSkipsKey = "reviewPromptKeptSkips"
    static let askedVersionKey = "reviewPromptAskedVersion"
    static let skipsBeforeAsking = 5

    static func recordSkip(defaults: UserDefaults = .standard) {
        defaults.set(defaults.integer(forKey: keptSkipsKey) + 1, forKey: keptSkipsKey)
    }

    /// An undone skip was a wrong one, so it does not count toward asking.
    static func revertSkip(defaults: UserDefaults = .standard) {
        defaults.set(max(0, defaults.integer(forKey: keptSkipsKey) - 1), forKey: keptSkipsKey)
    }

    /// True at most once per version, after enough kept skips.
    static func takeIfDue(version: String = AppVersion.marketing,
                          defaults: UserDefaults = .standard) -> Bool {
        guard defaults.integer(forKey: keptSkipsKey) >= skipsBeforeAsking,
              defaults.string(forKey: askedVersionKey) != version else { return false }
        defaults.set(version, forKey: askedVersionKey)
        return true
    }
}

/// Where Settings → About sends people.
enum SupportLinks {
    static let support = URL(string: "https://listenarc.app/support")!
    static let privacy = URL(string: "https://listenarc.app/privacy")!

    /// A message to support with the build filled in, so a report names it.
    @MainActor static var feedback: URL {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = "support@listenarc.app"
        components.queryItems = [
            URLQueryItem(name: "subject", value: "ListenArc feedback"),
            URLQueryItem(name: "body", value: "\n\n—\nListenArc \(AppVersion.display) · \(AppVersion.commit)\niOS \(UIDevice.current.systemVersion)"),
        ]
        return components.url ?? URL(string: "mailto:support@listenarc.app")!
    }
}
