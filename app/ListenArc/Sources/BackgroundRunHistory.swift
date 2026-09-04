import Foundation

// MARK: - Feed refresh and run history

enum BackgroundRunHistory {
    static let refreshDateKey = "lastBackgroundRefreshAt"
    static let refreshOutcomeKey = "lastBackgroundRefreshOutcome"
    static let refreshCountKey = "lastBackgroundRefreshFeedCount"
    static let processingDateKey = "lastBackgroundProcessingAt"
    static let processingOutcomeKey = "lastBackgroundProcessingOutcome"
    static let processingCountKey = "lastBackgroundProcessingEpisodeCount"

    static func recordRefresh(outcome: String, feeds: Int,
                              defaults: UserDefaults = .standard) {
        defaults.set(Date.now, forKey: refreshDateKey)
        defaults.set(outcome, forKey: refreshOutcomeKey)
        defaults.set(feeds, forKey: refreshCountKey)
    }

    static func recordProcessing(outcome: String, episodes: Int,
                                 defaults: UserDefaults = .standard) {
        defaults.set(Date.now, forKey: processingDateKey)
        defaults.set(outcome, forKey: processingOutcomeKey)
        defaults.set(episodes, forKey: processingCountKey)
    }
}
