import Foundation
import SwiftData

@MainActor
enum FeedRefresh {
    /// Refresh a library with cancellation checks and a small concurrency
    /// window. Feed parsing and URLSession work yield off the main actor while
    /// SwiftData updates remain serialized here.
    static func refreshAll(
        _ podcasts: [Podcast],
        context: ModelContext,
        app: AppModel? = nil,
        pipeline: Pipeline? = nil,
        concurrencyLimit: Int = 4
    ) async {
        let limit = max(1, concurrencyLimit)
        var offset = 0
        while offset < podcasts.count, !Task.isCancelled {
            let end = min(podcasts.count, offset + limit)
            let batch = Array(podcasts[offset..<end])
            let tasks = batch.map { podcast in
                Task { @MainActor in
                    guard !Task.isCancelled else { return false }
                    return await refresh(
                        podcast, context: context, app: app, pipeline: pipeline)
                }
            }
            for task in tasks {
                guard !Task.isCancelled else {
                    tasks.forEach { $0.cancel() }
                    return
                }
                _ = await task.value
            }
            offset = end
        }
    }

    /// Returns true for both a parsed 2xx response and a cache-validating 304.
    @discardableResult
    static func refresh(
        _ podcast: Podcast,
        context: ModelContext,
        app: AppModel? = nil,
        pipeline: Pipeline? = nil,
        timeout: TimeInterval = 10
    ) async -> Bool {
        let validators = FeedValidators(
            eTag: podcast.feedETag, lastModified: podcast.feedLastModified)
        do {
            let result = try await FeedService.fetch(
                podcast.feedURL, validators: validators, timeout: timeout)
            switch result {
            case .notModified(let returned):
                podcast.feedETag = returned.eTag
                podcast.feedLastModified = returned.lastModified
                podcast.lastRefreshedAt = .now
                Persistence.save(
                    context, operation: "Validate podcast feed", pipeline: pipeline)
            case .modified(let parsed, let returned):
                guard !parsed.items.isEmpty,
                      let refreshed = addPodcast(
                        feed: podcast.feedURL,
                        parsed: parsed,
                        context: context,
                        app: app,
                        pipeline: pipeline) else { return false }
                refreshed.feedETag = returned.eTag
                refreshed.feedLastModified = returned.lastModified
                Persistence.save(
                    context, operation: "Save feed validators", pipeline: pipeline)
            }
            return true
        } catch {
            return false
        }
    }
}
