import Foundation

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
