import Foundation
import SwiftData

@MainActor
enum FeedRefresh {
    typealias FetchOperation = @Sendable (
        _ url: String, _ validators: FeedValidators
    ) async throws -> FeedFetchResult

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
        let diagnosticSpan = DiagnosticSpan.begin("Feeds.FeedRefresh.refreshAll")
        defer { diagnosticSpan?.end() }
        await refreshAll(
            podcasts,
            context: context,
            app: app,
            pipeline: pipeline,
            concurrencyLimit: concurrencyLimit,
            fetch: { url, validators in
                try await FeedService.fetch(url, validators: validators)
            })
    }

    /// Injection seam for deterministic scheduling/cancellation tests. The
    /// production overload above remains the only app-facing entry point.
    static func refreshAll(
        _ podcasts: [Podcast],
        context: ModelContext,
        app: AppModel? = nil,
        pipeline: Pipeline? = nil,
        concurrencyLimit: Int = 4,
        fetch: @escaping FetchOperation
    ) async {
        let diagnosticSpan = DiagnosticSpan.begin("Feeds.FeedRefresh.refreshAll")
        defer { diagnosticSpan?.end() }
        let limit = max(1, concurrencyLimit)
        let requests = podcasts.filter(\.isFollowed).map {
            RefreshRequest(
                episodeOwnerID: $0.podcastID,
                url: $0.feedURL,
                validators: FeedValidators(
                    eTag: $0.feedETag, lastModified: $0.feedLastModified))
        }
        let podcastsByID = Dictionary(
            podcasts.map { ($0.podcastID, $0) },
            uniquingKeysWith: { first, _ in first })
        await withTaskGroup(of: RefreshResponse.self) { group in
            var next = 0
            func submitNext() {
                guard next < requests.count else { return }
                let request = requests[next]
                next += 1
                group.addTask {
                    guard !Task.isCancelled else {
                        return RefreshResponse(id: request.episodeOwnerID,
                                               result: nil)
                    }
                    do {
                        let result = try await fetch(
                            request.url, request.validators)
                        return RefreshResponse(
                            id: request.episodeOwnerID, result: result)
                    } catch {
                        Diagnostics.emit("Feeds.FeedRefresh.error", outcome: "failed", error: error)
                        return RefreshResponse(
                            id: request.episodeOwnerID, result: nil)
                    }
                }
            }
            for _ in 0..<min(limit, requests.count) { submitNext() }
            for await response in group {
                if Task.isCancelled {
                    group.cancelAll()
                    return
                }
                if let podcast = podcastsByID[response.id],
                   let result = response.result {
                    _ = apply(
                        result, to: podcast, context: context,
                        app: app, pipeline: pipeline)
                }
                submitNext()
            }
        }
    }

    private struct RefreshRequest: Sendable {
        let episodeOwnerID: String
        let url: String
        let validators: FeedValidators
    }

    private struct RefreshResponse: Sendable {
        let id: String
        let result: FeedFetchResult?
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
        let diagnosticSpan = DiagnosticSpan.begin("Feeds.FeedRefresh.refresh")
        defer { diagnosticSpan?.end() }
        let validators = FeedValidators(
            eTag: podcast.feedETag, lastModified: podcast.feedLastModified)
        do {
            let result = try await FeedService.fetch(
                podcast.feedURL, validators: validators, timeout: timeout)
            return apply(result, to: podcast, context: context,
                         app: app, pipeline: pipeline)
        } catch {
            Diagnostics.emit("Feeds.FeedRefresh.error", outcome: "failed", error: error)
            return false
        }
    }

    static func apply(
        _ result: FeedFetchResult,
        to podcast: Podcast,
        context: ModelContext,
        app: AppModel?,
        pipeline: Pipeline?
    ) -> Bool {
        let diagnosticSpan = DiagnosticSpan.begin("Feeds.FeedRefresh.apply")
        defer { diagnosticSpan?.end() }
        let priorETag = podcast.feedETag
        let priorLastModified = podcast.feedLastModified
        let priorRefreshedAt = podcast.lastRefreshedAt
        do {
            switch result {
            case .notModified(let returned):
                podcast.feedETag = returned.eTag
                podcast.feedLastModified = returned.lastModified
                podcast.lastRefreshedAt = .now
                try Persistence.saveRequired(
                    context, operation: "Validate podcast feed", pipeline: pipeline)
            case .modified(let parsed, let returned):
                guard !parsed.items.isEmpty else { return false }
                let refreshed = try addPodcast(
                        feed: podcast.feedURL,
                        parsed: parsed,
                        context: context,
                        app: app,
                        pipeline: pipeline)
                refreshed.feedETag = returned.eTag
                refreshed.feedLastModified = returned.lastModified
                try Persistence.saveRequired(
                    context, operation: "Save feed validators", pipeline: pipeline)
            }
            return true
        } catch {
            Diagnostics.emit("Feeds.FeedRefresh.error", outcome: "failed", error: error)
            // A required validator write may fail after the model was changed.
            // Restore only this refresh operation so a later unrelated save
            // cannot make an unsuccessful refresh appear durable.
            podcast.feedETag = priorETag
            podcast.feedLastModified = priorLastModified
            podcast.lastRefreshedAt = priorRefreshedAt
            return false
        }
    }
}
