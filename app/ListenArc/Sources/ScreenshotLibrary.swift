#if DEBUG
import AVFoundation
import SwiftData
import UIKit

/// `-screenshotLibrary 1`: a fictional library for App Store screenshots, so
/// no publisher's name or art appears in them. Invented shows with artwork
/// drawn here, prepared episodes with ads and chapters, an invented
/// transcript around one ad, and a Queue. It seeds only an empty library.
///
/// It also writes the same episodes as a Watch library to
/// `tmp/watch-library`, which `brand/app-store/capture.sh` copies into the
/// Watch simulator's `Documents/Episodes`.
@MainActor
enum ScreenshotLibrary {
    /// The episode `-debugScreen player|transcript|episode` opens.
    static let heroGUID = "screenshot-lanternfish-1"

    private enum Motif { case sun, waves, rings, grid, moon, stripes }

    private struct Show {
        let slug: String
        let title: String
        let author: String
        let summary: String
        let colors: (top: UIColor, bottom: UIColor, mark: UIColor)
        let motif: Motif
        /// Title and minutes, newest first.
        let episodes: [(String, Double)]
    }

    private static func color(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    private static let shows: [Show] = [
        Show(slug: "lanternfish", title: "Lanternfish", author: "Ines Okoro",
             summary: "Stories from the deep sea, and the people who go looking.",
             colors: (color(0x0B1E3F), color(0x123E6B), color(0x7FE3F0)), motif: .rings,
             episodes: [("The fish that make their own light", 48), ("Whale falls: a feast that lasts fifty years", 52),
                        ("Mapping the midnight zone", 44), ("A submarine named for a sandwich", 39),
                        ("Listening to the ocean floor", 47)]),
        Show(slug: "quarter-past", title: "The Quarter Past", author: "Mara Ellison",
             summary: "The day's news in twenty minutes, every weekday at quarter past seven.",
             colors: (color(0xF3E9DA), color(0xE8D5B9), color(0xC8442B)), motif: .sun,
             episodes: [("Tuesday: the bridge vote, and a quiet comeback", 21),
                        ("Monday: what the port strike means for groceries", 19),
                        ("Friday: the week in five charts", 24), ("Thursday: a census of empty offices", 20),
                        ("Wednesday: the long road to cheaper insulin", 22)]),
        Show(slug: "patient-engine", title: "The Patient Engine", author: "Theo Marsh",
             summary: "The slow history of inventions that took their time.",
             colors: (color(0x2B2A33), color(0x3D3A4A), color(0xF2B33D)), motif: .grid,
             episodes: [("How the shipping container won", 57), ("The two-hundred-year typewriter", 49),
                        ("Elevators and the shape of cities", 53), ("Who invented the weekend?", 46)]),
        Show(slug: "low-tide", title: "Low Tide Almanac", author: "Ruth and Sam Kealoha",
             summary: "Walks along the shore, one tide at a time.",
             colors: (color(0xDCEFE4), color(0xB6DDC8), color(0x1F6F5C)), motif: .waves,
             episodes: [("Tidepools in winter", 31), ("The return of the oystercatchers", 28),
                        ("Kelp forests after the storm", 34), ("What the driftline remembers", 29)]),
        Show(slug: "ninth-street", title: "Ninth Street Supper", author: "Jonah Pell",
             summary: "Long conversations over long meals.",
             colors: (color(0x5A1E1B), color(0x7A2C22), color(0xF7C9A9)), motif: .moon,
             episodes: [("Bread that takes three days", 62), ("A night at the noodle counter", 55),
                        ("The case for eating lunch outside", 41)]),
        Show(slug: "final-whistle", title: "Final Whistle Club", author: "Dee Alvarez and Kofi Mensah",
             summary: "Sport, argued about kindly.",
             colors: (color(0x1E3B2A), color(0x2E5A3E), color(0xEDEDE3)), motif: .stripes,
             episodes: [("The comeback nobody saw coming", 43), ("In defense of the draw", 38),
                        ("Rain delays and other gifts", 40)]),
    ]

    static func seedIfRequested(in context: ModelContext) {
        guard UserDefaults.standard.bool(forKey: "screenshotLibrary"),
              ((try? context.fetchCount(FetchDescriptor<Podcast>())) ?? 0) == 0 else { return }
        let artDirectory = FileManager.default.temporaryDirectory.appending(path: "screenshot-artwork")
        try? FileManager.default.createDirectory(at: artDirectory, withIntermediateDirectories: true)
        let now = Date.now
        var watchEpisodes: [WatchEpisode] = []
        var queued: [Episode] = []

        for (showIndex, show) in shows.enumerated() {
            let art = artwork(for: show)
            let artURL = artDirectory.appending(path: "\(show.slug).png")
            try? art.pngData()?.write(to: artURL)
            let podcast = Podcast(feedURL: "listenarc://screenshots/\(show.slug)", title: show.title,
                                  author: show.author, artworkURL: artURL.absoluteString, summary: show.summary)
            podcast.lastRefreshedAt = now
            context.insert(podcast)

            for (index, (title, minutes)) in show.episodes.enumerated() {
                let hoursAgo = Double(index) * (show.slug == "quarter-past" ? 24 : 70) + Double(showIndex) * 5 + 2
                let duration = minutes * 60
                let guid = "screenshot-\(show.slug)-\(index + 1)"
                let episode = Episode(guid: guid, title: title, subtitle: show.summary,
                                      pubDate: now.addingTimeInterval(-hoursAgo * 3_600), duration: duration,
                                      enclosureURL: "https://example.invalid/\(show.slug)/\(index + 1).m4a")
                episode.podcast = podcast
                context.insert(episode)
                // The newest two of each show are prepared; older ones are not.
                guard index < 2 else {
                    if index == 3 { episode.isPlayed = true; episode.playedAt = now; episode.playPosition = duration }
                    continue
                }
                let ads = guid == heroGUID ? heroAds : adBreaks(duration: duration, seed: showIndex + index)
                for ad in ads {
                    let segment = AdSegment(start: ad.start, end: ad.end, evidence: ["screenshot"])
                    segment.episode = episode
                    context.insert(segment)
                }
                let titles = genericChapters(for: show)
                let chapters: [(start: Double, title: String)] = guid == heroGUID ? heroChapters
                    : titles.enumerated().map { (duration * Double($0.offset) / Double(titles.count), $0.element) }
                for (start, chapterTitle) in chapters {
                    // Publisher chapters: the simulator has no Apple
                    // Intelligence, and generated ones would say so.
                    let chapter = Chapter(start: start, title: chapterTitle, source: .publisher)
                    chapter.episode = episode
                    context.insert(chapter)
                }
                episode.transcriptJSON = try? TranscriptSegment.encode(
                    guid == heroGUID ? heroTranscript(duration: duration) : [])
                // Current analysis and chapters, so launch migrations leave
                // the episode ready.
                episode.transcriptRevision = UUID().uuidString
                episode.analysisRevision = "screenshot"
                episode.analysisTranscriptRevision = episode.transcriptRevision
                episode.analysisAssetIdentity = episode.currentAssetIdentity
                episode.chapterInputRevision = "screenshot"
                episode.processing = .ready
                if index == 0, showIndex < 4 { queued.append(episode) }
                watchEpisodes.append(WatchEpisode(
                    id: episode.episodeID, title: title, show: show.title, duration: duration,
                    published: episode.pubDate, ads: ads.map { .init(start: $0.start, end: $0.end) },
                    chapters: [], position: 0, played: false, managed: true,
                    fileName: "\(show.slug)-\(index + 1).m4a",
                    artworkData: thumbnail(art)))
            }
        }

        // The hero is part-way through, just before its mid-roll.
        if let hero = queued.first(where: { $0.guid == heroGUID }) {
            hero.playPosition = 17 * 60 + 40
        }
        for (order, episode) in queued.enumerated() {
            episode.addedToQueueAt = now.addingTimeInterval(Double(order))
        }
        // "Saved 38 min of ads this week" on the Queue.
        for (day, minutes) in [9.0, 6.5, 8.0, 4.5, 10.0].enumerated() {
            PlaybackStats.record(skipped: minutes * 60, at: now.addingTimeInterval(-Double(day) * 86_400))
        }
        try? context.save()
        writeWatchLibrary(watchEpisodes.prefix(4).map { $0 })
    }

    // MARK: - The hero episode

    private static let heroAds: [(start: Double, end: Double)] = [(0, 42), (18 * 60 + 2, 19 * 60 + 31), (41 * 60, 42 * 60 + 5)]

    /// Starts outside the ads, so no chapter splits one.
    private static let heroChapters: [(start: Double, title: String)] = [
        (0, "Cold open"), (6 * 60 + 20, "Why glow at all?"), (19 * 60 + 31, "How a fish makes light"),
        (29 * 60 + 40, "Counting lanternfish"), (42 * 60 + 5, "What we still don't know"),
    ]

    /// Invented dialogue around the mid-roll, with filler elsewhere. Ad
    /// lines fill exactly the ad blocks, so the transcript and the hatched
    /// timeline agree.
    private static func heroTranscript(duration: Double) -> [TranscriptSegment] {
        let preRoll = [
            "Before we dive in: Lanternfish is supported by Northbeam Coffee.",
            "Northbeam roasts small batches and ships them the same week.",
            "Use the code DEEP for your first bag free. Okay, on with the show.",
        ]
        let before = [
            "So the first time you saw one alive, what did it actually look like?",
            "Honestly? Like someone had sewn tiny headlights along its belly.",
            "And those lights are for what, exactly?",
            "Mostly for hiding. Light from below erases your silhouette.",
            "Counter-illumination. You match the faint glow coming down from the surface.",
            "So a predator looking up just sees more of the same dim blue.",
            "Exactly. And they tune it: brighter under a full moon, dimmer when it's cloudy.",
            "That's incredible. We'll get to how they make the light right after this.",
        ]
        let midRoll = [
            "This episode of Lanternfish is supported by Halcyon Linen.",
            "Halcyon makes sheets from organic cotton, washed soft before they ever reach you.",
            "I've slept on them for a year, and they really do get better with every wash.",
            "Lanternfish listeners get twenty percent off with the code GLOW at checkout.",
            "That's Halcyon Linen, code GLOW, for sheets you'll look forward to.",
        ]
        let after = [
            "And we're back. So, the chemistry. How does a fish make light?",
            "It's an enzyme, luciferase, acting on a molecule called luciferin.",
            "Some species make their own. Others get it from what they eat.",
            "Wait, so the glow is partly borrowed?",
            "Borrowed from tiny crustaceans, yes. You are what you eat, down there especially.",
            "And every species arranges its lights a little differently.",
            "Which is how researchers tell them apart in the dark. The pattern is a name tag.",
        ]
        let lateRoll = [
            "A quick word from Halcyon Linen, who make this show possible.",
            "Twenty percent off with the code GLOW.",
            "Now, the last question I always ask.",
        ]
        let filler = [
            "We spent most of that night on the deck, waiting for the nets to come up.",
            "There's a reason scientists call this the twilight zone.",
            "Every evening, billions of these fish rise toward the surface to feed.",
            "It's the largest migration on the planet, and it happens every single day.",
            "Most people have never heard of them, which still surprises me.",
            "You can see the layer on sonar. It looks like a false sea floor.",
        ]
        let mid = heroAds[1], late = heroAds[2]
        let beforeStart = mid.start - Double(before.count) * 7
        let afterEnd = mid.end + Double(after.count) * 7
        return lines(preRoll, from: 0, to: heroAds[0].end)
            + lines(fillerLines(filler, from: heroAds[0].end, to: beforeStart), from: heroAds[0].end, to: beforeStart)
            + lines(before, from: beforeStart, to: mid.start)
            + lines(midRoll, from: mid.start, to: mid.end)
            + lines(after, from: mid.end, to: afterEnd)
            + lines(fillerLines(filler, from: afterEnd, to: late.start), from: afterEnd, to: late.start)
            + lines(lateRoll, from: late.start, to: late.end)
            + lines(fillerLines(filler, from: late.end, to: duration), from: late.end, to: duration)
    }

    /// One filler line per six seconds, cycling.
    private static func fillerLines(_ filler: [String], from: Double, to: Double) -> [String] {
        (0..<max(1, Int((to - from) / 6))).map { filler[$0 % filler.count] }
    }

    /// `texts` spread evenly over `from..<to`.
    private static func lines(_ texts: [String], from: Double, to: Double) -> [TranscriptSegment] {
        let step = (to - from) / Double(texts.count)
        return texts.enumerated().map { index, text in
            TranscriptSegment(start: from + Double(index) * step,
                              end: from + Double(index + 1) * step - 0.3, text: text)
        }
    }

    private static func adBreaks(duration: Double, seed: Int) -> [(start: Double, end: Double)] {
        let mid = duration * (0.35 + Double(seed % 3) * 0.08)
        var breaks: [(start: Double, end: Double)] = [(0, 30 + Double(seed % 4) * 8), (mid, mid + 75)]
        if duration > 40 * 60 { breaks.append((duration * 0.78, duration * 0.78 + 60)) }
        return breaks
    }

    private static func genericChapters(for show: Show) -> [String] {
        switch show.slug {
        case "quarter-past": ["Headlines", "The main story", "Also today"]
        case "patient-engine": ["The problem", "First attempts", "The long middle", "Why it stuck"]
        case "low-tide": ["On the trail", "What we found", "Back at the car"]
        case "ninth-street": ["At the table", "The kitchen", "Dessert"]
        default: ["Kickoff", "The big question", "Extra time"]
        }
    }

    // MARK: - Artwork

    private static func artwork(for show: Show) -> UIImage {
        let side: CGFloat = 1400
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { renderer in
            let context = renderer.cgContext
            let colors = [show.colors.top.cgColor, show.colors.bottom.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: side), options: [])
            }
            show.colors.mark.setFill()
            show.colors.mark.setStroke()
            switch show.motif {
            case .rings:
                for ring in 0..<7 {
                    let radius = CGFloat(110 + ring * 75)
                    let path = UIBezierPath(arcCenter: CGPoint(x: side * 0.68, y: side * 0.36), radius: radius,
                                            startAngle: 0, endAngle: .pi * 2, clockwise: true)
                    path.lineWidth = 14
                    context.setAlpha(1 - CGFloat(ring) * 0.12)
                    path.stroke()
                }
                context.setAlpha(1)
                UIBezierPath(ovalIn: CGRect(x: side * 0.68 - 46, y: side * 0.36 - 46, width: 92, height: 92)).fill()
            case .sun:
                UIBezierPath(ovalIn: CGRect(x: side * 0.5 - 300, y: side * 0.18, width: 600, height: 600)).fill()
                show.colors.top.setFill()
                context.fill(CGRect(x: 0, y: side * 0.52, width: side, height: side * 0.48))
                show.colors.mark.setFill()
                for line in 0..<4 {
                    context.fill(CGRect(x: 160, y: side * 0.56 + CGFloat(line) * 44, width: side - 320, height: 16))
                }
            case .grid:
                context.setLineWidth(6)
                for step in stride(from: CGFloat(140), through: side - 140, by: 112) {
                    context.move(to: CGPoint(x: step, y: 140)); context.addLine(to: CGPoint(x: step, y: side * 0.62))
                    context.move(to: CGPoint(x: 140, y: step * 0.62 + 53)); context.addLine(to: CGPoint(x: side - 140, y: step * 0.62 + 53))
                }
                context.strokePath()
                let gear = UIBezierPath(ovalIn: CGRect(x: side * 0.5 - 170, y: side * 0.36 - 170, width: 340, height: 340))
                gear.lineWidth = 48
                gear.stroke()
            case .waves:
                for wave in 0..<6 {
                    let path = UIBezierPath()
                    let baseline = side * 0.22 + CGFloat(wave) * 85
                    path.move(to: CGPoint(x: -20, y: baseline))
                    for x in stride(from: CGFloat(0), through: side + 40, by: 20) {
                        path.addLine(to: CGPoint(x: x, y: baseline + sin(x / 110 + CGFloat(wave)) * 34))
                    }
                    path.lineWidth = 22
                    context.setAlpha(1 - CGFloat(wave) * 0.13)
                    path.stroke()
                }
                context.setAlpha(1)
            case .moon:
                UIBezierPath(ovalIn: CGRect(x: side * 0.5 - 280, y: 150, width: 560, height: 560)).fill()
                show.colors.top.setFill()
                UIBezierPath(ovalIn: CGRect(x: side * 0.5 - 150, y: 110, width: 520, height: 520)).fill()
            case .stripes:
                context.saveGState()
                context.rotate(by: -.pi / 9)
                for stripe in 0..<9 {
                    context.fill(CGRect(x: -400 + CGFloat(stripe) * 230, y: 0, width: 90, height: side * 0.62))
                }
                context.restoreGState()
                UIBezierPath(ovalIn: CGRect(x: side * 0.5 - 130, y: side * 0.3 - 130, width: 260, height: 260)).fill()
            }
            // The largest size at which no word breaks across lines.
            let width = side - 220
            var size: CGFloat = 250
            var font = UIFont(name: BrandFont.display, size: size) ?? .systemFont(ofSize: size, weight: .semibold)
            while size > 80, show.title.split(separator: " ").contains(where: {
                (String($0) as NSString).size(withAttributes: [.font: font]).width > width
            }) {
                size -= 10
                font = font.withSize(size)
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineHeightMultiple = 0.88
            let text = NSAttributedString(string: show.title, attributes: [
                .font: font, .foregroundColor: show.colors.mark, .paragraphStyle: paragraph, .kern: -3,
            ])
            let bounds = text.boundingRect(with: CGSize(width: width, height: side),
                                           options: [.usesLineFragmentOrigin], context: nil)
            text.draw(with: CGRect(x: 110, y: side - 110 - bounds.height, width: side - 220, height: bounds.height),
                      options: [.usesLineFragmentOrigin], context: nil)
        }
    }

    private static func thumbnail(_ image: UIImage) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: CGSize(width: 180, height: 180), format: format).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: 180, height: 180))
        }
        return small.jpegData(compressionQuality: 0.8)
    }

    // MARK: - Watch

    /// Library.json plus one second of silence per episode: the Watch
    /// checks only that each file exists.
    private static func writeWatchLibrary(_ episodes: [WatchEpisode]) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "watch-library")
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for episode in episodes { writeSilence(to: directory.appending(path: episode.fileName)) }
        struct Index: Encodable { let episodes: [WatchEpisode]; let deletions: [String: String] }
        if let data = try? JSONEncoder().encode(Index(episodes: episodes, deletions: [:])) {
            try? data.write(to: directory.appending(path: "Library.json"))
        }
    }

    private static func writeSilence(to url: URL) {
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
                                       AVNumberOfChannelsKey: 1]
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100),
              let file = try? AVAudioFile(forWriting: url, settings: settings) else { return }
        buffer.frameLength = 44_100
        try? file.write(from: buffer)
    }
}
#endif
