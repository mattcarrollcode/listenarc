import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A portable subscription list. Episode downloads and listening history are
/// deliberately outside the OPML format.
enum OPMLExport {
    @MainActor
    static func data(for podcasts: [Podcast]) -> Data {
        encode(podcasts.filter(\.isFollowed).map {
            OPMLSubscription(title: $0.title, feedURL: $0.feedURL)
        })
    }

    static func encode(_ subscriptions: [OPMLSubscription]) -> Data {
        let sorted = subscriptions.sorted {
            if $0.title == $1.title { return $0.feedURL < $1.feedURL }
            return $0.title < $1.title
        }
        var seen = Set<String>()
        let outlines = sorted.compactMap { subscription -> String? in
            let url = subscription.feedURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty, seen.insert(url).inserted else { return nil }
            let title = subscription.title.isEmpty ? url : subscription.title
            return "    <outline type=\"rss\" text=\"\(attribute(title))\" title=\"\(attribute(title))\" xmlUrl=\"\(attribute(url))\"/>"
        }.joined(separator: "\n")
        return Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>ListenArc Subscriptions</title></head>
          <body>
        \(outlines)
          </body>
        </opml>

        """.utf8)
    }

    private static func attribute(_ value: String) -> String {
        // XML 1.0 excludes most control characters. Preserve attribute
        // whitespace with references so another parser can round-trip it.
        var result = ""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x26: result += "&amp;"
            case 0x3C: result += "&lt;"
            case 0x3E: result += "&gt;"
            case 0x22: result += "&quot;"
            case 0x27: result += "&apos;"
            case 0x09: result += "&#9;"
            case 0x0A: result += "&#10;"
            case 0x0D: result += "&#13;"
            case 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF:
                result.unicodeScalars.append(scalar)
            default: break
            }
        }
        return result
    }
}

struct OPMLDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.opml] }
    var data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
