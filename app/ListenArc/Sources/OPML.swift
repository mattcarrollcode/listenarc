import Foundation
import SwiftData
import UniformTypeIdentifiers

struct OPMLSubscription: Hashable, Sendable {
    let title: String
    let feedURL: String
}

/// Imports the RSS outline entries used by common podcast apps. Nested
/// folders are intentionally flattened because ListenArc currently has one
/// subscription library rather than folder-specific collections.
final class OPMLParser: NSObject, XMLParserDelegate {
    private var subscriptions: [OPMLSubscription] = []
    private var seen = Set<String>()

    static func parse(_ data: Data) -> [OPMLSubscription] {
        let parserDelegate = OPMLParser()
        let parser = XMLParser(data: data)
        parser.delegate = parserDelegate
        parser.shouldProcessNamespaces = false
        _ = parser.parse()
        return parserDelegate.subscriptions
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        guard elementName.caseInsensitiveCompare("outline") == .orderedSame else { return }

        let feedURL = attributeDict["xmlUrl"]
            ?? attributeDict["xmlURL"]
            ?? attributeDict["xmlurl"]
        guard let feedURL, !feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              URL(string: feedURL) != nil else { return }

        let title = attributeDict["title"]
            ?? attributeDict["text"]
            ?? ""
        let normalizedURL = feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard seen.insert(normalizedURL).inserted else { return }
        subscriptions.append(OPMLSubscription(title: title, feedURL: normalizedURL))
    }
}

extension UTType {
    /// Declared by the app's Info.plist (`UTImportedTypeDeclarations`), which
    /// is also what lets another podcast app hand ListenArc an export.
    static let opml = UTType(importedAs: "org.opml.opml")
}

enum OPMLImportError: LocalizedError, Equatable {
    case noSubscriptions
    case unreadable

    var errorDescription: String? {
        switch self {
        case .noSubscriptions:
            return "The selected file does not contain any podcast subscriptions."
        case .unreadable:
            return "ListenArc could not read that file."
        }
    }
}

/// Subscribing to every feed in an OPML export.
///
/// Lives here rather than in Settings because there are two ways in: the file
/// picker in Settings, and another app handing us a file through the share
/// sheet (`CFBundleDocumentTypes` in the Info.plist, delivered to
/// `RootView.onOpenURL`). Both must behave identically, including the feed
/// timeout and the "already subscribed" accounting, so neither owns it.
@MainActor
enum OPMLImport {
    typealias FetchOperation = @Sendable (String) async throws -> ParsedFeed?

    struct Summary: Equatable, Sendable {
        var added = 0
        var refreshed = 0
        var unavailable = 0

        var message: String {
            "Added \(added) subscription\(added == 1 ? "" : "s"), "
            + "refreshed \(refreshed), unavailable \(unavailable)."
        }
    }

    /// Read a file that arrived from outside the app.
    ///
    /// A file picked in Files is security-scoped and unreadable without the
    /// claim; one handed over by another app lands in `Documents/Inbox` and is
    /// already ours. `startAccessingSecurityScopedResource` returning false is
    /// therefore not an error — it is the second case — so the read is
    /// attempted either way.
    static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        Diagnostics.emit("opml.read", outcome: "started", fields: ["security_scope": "\(scoped)", "owned_copy": "\(isOwnedInboxCopy(url))"])
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            Diagnostics.emit("opml.read", outcome: "failed", fields: ["reason": "unreadable"])
            throw OPMLImportError.unreadable
        }
        // A file handed over by another app is copied into our own
        // Documents/Inbox (LSSupportsOpeningDocumentsInPlace is false). Those
        // copies are ours to clean up, and nothing else ever will — every
        // OPML someone shares would otherwise stay on disk forever. A file
        // still living in its own app's container is left alone.
        if isOwnedInboxCopy(url) {
            try? FileManager.default.removeItem(at: url)
        }
        return data
    }

    static func isOwnedInboxCopy(
        _ url: URL,
        documentsDirectory: URL = .documentsDirectory
    ) -> Bool {
        let inbox = documentsDirectory.appending(
            path: "Inbox", directoryHint: .isDirectory).standardizedFileURL
        let candidate = url.standardizedFileURL
        let inboxComponents = inbox.pathComponents
        guard candidate.pathComponents.starts(with: inboxComponents),
              candidate.pathComponents.count > inboxComponents.count else {
            return false
        }
        // Never follow a link while deciding what app-owned input to dispose.
        guard (try? candidate.resourceValues(
            forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            return false
        }
        let resolvedInbox = inbox.resolvingSymlinksInPath().standardizedFileURL
        let resolvedCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL
        return resolvedCandidate.pathComponents.starts(
            with: resolvedInbox.pathComponents)
            && resolvedCandidate.pathComponents.count
                > resolvedInbox.pathComponents.count
    }

    /// Subscribe to every feed in `data`, reporting `(completed, total)` as it
    /// goes. Each feed is fetched with a timeout, so a large export takes
    /// minutes and the caller needs something to put on screen.
    static func run(
        _ data: Data, context: ModelContext, app: AppModel?, pipeline: Pipeline?,
        progress: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async throws -> Summary {
        try await run(data, context: context, app: app, pipeline: pipeline,
                      fetch: { try await FeedService.fetch($0) }, progress: progress)
    }

    static func run(
        _ data: Data,
        context: ModelContext,
        app: AppModel?,
        pipeline: Pipeline?,
        fetch: FetchOperation,
        progress: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async throws -> Summary {
        try Task.checkCancellation()
        Diagnostics.emit("opml.import", outcome: "started", fields: ["bytes": "\(data.count)"])
        let subscriptions = OPMLParser.parse(data)
        guard !subscriptions.isEmpty else { throw OPMLImportError.noSubscriptions }

        var summary = Summary()
        var completed = 0
        progress(0, subscriptions.count)

        for subscription in subscriptions {
            try Task.checkCancellation()
            defer { completed += 1; progress(completed, subscriptions.count) }
            let feedURL = subscription.feedURL
            let existing = try? context.fetch(
                FetchDescriptor<Podcast>(predicate: #Predicate {
                    $0.feedURL == feedURL && $0.isFollowed
                })).first

            let fetched: ParsedFeed?
            do { fetched = try await fetch(feedURL) }
            catch is CancellationError { throw CancellationError() }
            catch let error as URLError where error.code == .cancelled { throw CancellationError() }
            catch { fetched = nil }
            try Task.checkCancellation()
            if var parsed = fetched,
               !parsed.items.isEmpty {
                if parsed.title.isEmpty { parsed.title = subscription.title }
                let podcast = try? addPodcast(
                    feed: feedURL, parsed: parsed, context: context,
                    app: app, pipeline: pipeline)
                if podcast != nil {
                    if existing == nil { summary.added += 1 }
                    else { summary.refreshed += 1 }
                    continue
                }
            }

            summary.unavailable += 1
        }

        try Persistence.saveRequired(
            context, operation: "Import subscriptions", pipeline: pipeline)
        Diagnostics.emit("opml.import", outcome: "succeeded", fields: ["added": "\(summary.added)", "refreshed": "\(summary.refreshed)", "unavailable": "\(summary.unavailable)"])
        return summary
    }
}
