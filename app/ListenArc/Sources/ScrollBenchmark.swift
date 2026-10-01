#if DEBUG
import SwiftData
import SwiftUI
import UIKit

/// Debug-only scroll benchmark.
///
/// `-seedLibrary 1` fills an empty store with a synthetic library shaped like a
/// real one: followed shows with local 1400 px artwork, a month of episodes,
/// prepared ones with full transcripts, ads and chapters, a queue, and some
/// started episodes. `-scrollBenchmark latest|upNext|library` then drives the
/// tab's scroll view at a steady speed and records every frame's duration, so
/// changes to list performance can be compared as numbers.
@MainActor
enum ScrollBenchmark {
    static func seedLibraryIfRequested(in context: ModelContext) {
        guard UserDefaults.standard.bool(forKey: "seedLibrary") else { return }
        let existing = (try? context.fetchCount(FetchDescriptor<Podcast>())) ?? 0
        guard existing == 0 else { return }
        let artworkDirectory = FileManager.default.temporaryDirectory.appending(path: "bench-artwork")
        try? FileManager.default.createDirectory(at: artworkDirectory, withIntermediateDirectories: true)
        let segments = (0..<900).map { index in
            TranscriptSegment(start: Double(index) * 4, end: Double(index) * 4 + 4,
                              text: "Line \(index) of a long conversation about the week in podcasts and the news.")
        }
        let transcript = try? TranscriptSegment.encode(segments)
        for show in 0..<25 {
            let artwork = artworkDirectory.appending(path: "show-\(show).png")
            if !FileManager.default.fileExists(atPath: artwork.path) {
                let hue = CGFloat(show) / 25
                let image = UIGraphicsImageRenderer(size: CGSize(width: 1400, height: 1400)).image { renderer in
                    UIColor(hue: hue, saturation: 0.6, brightness: 0.8, alpha: 1).setFill()
                    renderer.fill(CGRect(x: 0, y: 0, width: 1400, height: 1400))
                    UIColor.white.setFill()
                    renderer.fill(CGRect(x: 300, y: 300, width: 800, height: 800))
                }
                try? image.pngData()?.write(to: artwork)
            }
            let podcast = Podcast(feedURL: "https://bench.invalid/\(show)", title: "Benchmark Show \(show)",
                                  artworkURL: artwork.absoluteString)
            context.insert(podcast)
            for index in 0..<40 {
                let episode = Episode(
                    guid: "bench-\(show)-\(index)", title: "Episode \(index): a title long enough to wrap onto a second line",
                    pubDate: .now.addingTimeInterval(-Double(index * 17 + show) * 3_600), duration: 3_600,
                    enclosureURL: "https://bench.invalid/\(show)/\(index).mp3")
                episode.podcast = podcast
                context.insert(episode)
                if index < 10 {
                    episode.transcriptJSON = transcript
                    episode.transcriptRevision = UUID().uuidString
                    episode.processing = .ready
                    for ad in 0..<12 {
                        let segment = AdSegment(start: Double(ad * 280), end: Double(ad * 280 + 60))
                        segment.episode = episode
                        context.insert(segment)
                    }
                    for chapter in 0..<10 {
                        let item = Chapter(start: Double(chapter * 360), title: "Chapter \(chapter)")
                        item.episode = episode
                        context.insert(item)
                    }
                }
                if index % 7 == 3 { episode.playPosition = 1_200 }
                if show < 4 && index < 3 { episode.addedToQueueAt = .now.addingTimeInterval(Double(show * 3 + index)) }
            }
        }
        try? context.save()
    }

    /// `-scrollBenchmark home|queue|allEpisodes`: open that list, then scroll
    /// it and report frame times.
    static func runIfRequested(open: @escaping (HomeSheet?) -> Void, pipeline: Pipeline) {
        guard let name = UserDefaults.standard.string(forKey: "scrollBenchmark") else { return }
        switch name {
        case "home": open(nil)
        case "queue": open(.playlist(Playlist.queueID))
        case "allEpisodes": open(.playlist(Playlist.allEpisodesID))
        default: return
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            quietIfRequested(pipeline)
            guard let scrollView = largestScrollView() else { return }
            let result = await Runner(scrollView: scrollView).run()
            let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appending(path: "scroll-benchmark.txt")
            try? "\(name) \(result)\n".write(to: file, atomically: true, encoding: .utf8)
        }
    }

    /// `-sheetBenchmark 1`: open and close the main sheets every 1.5 s and
    /// report the longest frame after each, which is what a tap feels like.
    static func runSheetsIfRequested(open: @escaping (HomeSheet?) -> Void, pipeline: Pipeline) {
        guard UserDefaults.standard.bool(forKey: "sheetBenchmark") else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            quietIfRequested(pipeline)
            let order: [(String, HomeSheet?)] = [
                ("allEpisodes", .playlist(Playlist.allEpisodesID)), ("home", nil),
                ("queue", .playlist(Playlist.queueID)), ("home", nil),
                ("settings", .settings), ("home", nil)]
            var report: [String] = []
            for (name, sheet) in order {
                let meter = FrameMeter()
                open(sheet)
                try? await Task.sleep(for: .seconds(1.5))
                report.append(String(format: "%@=%.0fms", name, meter.stop() * 1000))
            }
            let line = "sheets " + report.joined(separator: " ")
            let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appending(path: "scroll-benchmark.txt")
            try? "\(line)\n".write(to: file, atomically: true, encoding: .utf8)
        }
    }

    /// The longest frame since creation.
    private final class FrameMeter: NSObject {
        var link: CADisplayLink?
        var last: CFTimeInterval = 0
        var longest: CFTimeInterval = 0
        override init() {
            super.init()
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        @objc func tick(_ link: CADisplayLink) {
            if last > 0 { longest = max(longest, link.timestamp - last) }
            last = link.timestamp
        }
        func stop() -> CFTimeInterval { link?.invalidate(); link = nil; return longest }
    }

    /// `-benchQuiet 1` stops chapter generation, whose checkpoints would
    /// otherwise mix background saves into UI measurements.
    private static func quietIfRequested(_ pipeline: Pipeline) {
        if UserDefaults.standard.bool(forKey: "benchQuiet") { pipeline.chapterWork.pause() }
    }

    private static func largestScrollView() -> UIScrollView? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var best: UIScrollView?
        func visit(_ view: UIView) {
            if let scroll = view as? UIScrollView, !view.isHidden, view.window != nil,
               scroll.contentSize.height > (best?.contentSize.height ?? 0) {
                best = scroll
            }
            view.subviews.forEach(visit)
        }
        windows.forEach(visit)
        return best
    }

    /// Scrolls down and back up at 2,400 pt/s and times every frame.
    private final class Runner: NSObject {
        let scrollView: UIScrollView
        var link: CADisplayLink?
        var last: CFTimeInterval = 0
        var durations: [Double] = []
        var direction: CGFloat = 1
        var passes = 0
        var continuation: CheckedContinuation<String, Never>?
        let speed = CGFloat(UserDefaults.standard.object(forKey: "scrollSpeed") as? Double ?? 2_400)

        init(scrollView: UIScrollView) { self.scrollView = scrollView }

        func run() async -> String {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
                link.add(to: .main, forMode: .common)
                self.link = link
            }
        }

        @objc func tick(_ link: CADisplayLink) {
            if last > 0 { durations.append(link.timestamp - last) }
            let step = CGFloat(link.timestamp - (last > 0 ? last : link.timestamp)) * speed * direction
            last = link.timestamp
            let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            let minY = -scrollView.adjustedContentInset.top
            var y = scrollView.contentOffset.y + step
            if y >= maxY { y = maxY; direction = -1; passes += 1 }
            if y <= minY && direction < 0 { y = minY; direction = 1; passes += 1 }
            scrollView.contentOffset.y = y
            if passes >= 4 || durations.count > 3_000 { finish(target: link.targetTimestamp - link.timestamp) }
        }

        func finish(target: Double) {
            link?.invalidate()
            link = nil
            let frame = durations.sorted()
            let expected = frame[frame.count / 2]
            let hitched = durations.filter { $0 > expected * 1.5 }
            let hitchTime = hitched.reduce(0) { $0 + ($1 - expected) }
            let total = durations.reduce(0, +)
            let result = String(format: "frames=%d median=%.1fms p95=%.1fms p99=%.1fms max=%.1fms hitches=%d hitchRatio=%.1fms/s",
                                durations.count, expected * 1000, frame[frame.count * 95 / 100] * 1000,
                                frame[frame.count * 99 / 100] * 1000, (frame.last ?? 0) * 1000,
                                hitched.count, hitchTime / total * 1000)
            continuation?.resume(returning: result)
            continuation = nil
        }
    }
}
#endif
