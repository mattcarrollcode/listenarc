import Foundation

/// What the Queue widgets show. The app writes it to the shared app group
/// container; the widget extension only reads it.
struct UpNextSnapshot: Codable, Equatable, Sendable {
    struct Item: Codable, Equatable, Sendable {
        var title: String
        var show: String
        var ready: Bool
        var adCount: Int
        var minutesLeft: Int
    }

    var items: [Item]
    var readyCount: Int
    var total: Int
    var adsToSkip: Int
    var updated: Date

    /// From Info.plist (ListenArcAppGroup), so builds under another team use
    /// their own group; see app/Config/ListenArc.xcconfig.
    static let appGroup = Bundle.main.object(forInfoDictionaryKey: "ListenArcAppGroup") as? String ?? ""
    static let fileName = "UpNext.json"

    static var fileURL: URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appending(path: fileName)
    }

    static func load() -> UpNextSnapshot? {
        guard let url = fileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(UpNextSnapshot.self, from: data)
    }

    /// Same content, ignoring when it was written.
    func matches(_ other: UpNextSnapshot) -> Bool {
        items == other.items && readyCount == other.readyCount
            && total == other.total && adsToSkip == other.adsToSkip
    }

    /// "4 ready · 11 ads to skip", or "2 of 4 ready".
    var summary: String {
        guard total > 0 else { return "Nothing up next" }
        var text = readyCount == total ? "\(total) ready" : "\(readyCount) of \(total) ready"
        if adsToSkip > 0 { text += " · \(adsToSkip) ad\(adsToSkip == 1 ? "" : "s") to skip" }
        return text
    }

    static let placeholder = UpNextSnapshot(
        items: [Item(title: "Why’s everybody going to Japan?", show: "Search Engine",
                     ready: true, adCount: 2, minutesLeft: 60),
                Item(title: "74. Fonts", show: "The Economics of Everyday Things",
                     ready: false, adCount: 0, minutesLeft: 19)],
        readyCount: 1, total: 2, adsToSkip: 2, updated: .now)
}
