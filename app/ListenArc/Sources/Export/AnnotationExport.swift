import Foundation

enum AnnotationExport {
    /// Exports at episode granularity: every detector prediction for an
    /// annotated episode ships alongside the user's corrections, making the
    /// result an evaluation set rather than a bug list.
    static func build(episodes: [Episode]) -> String {
        var lines: [String] = []
        for episode in episodes where !episode.annotations.isEmpty {
            let segments = transcriptSegments(episode)
            var payload: [String: Any] = [
                "schema": 1,
                "episode": [
                    "show": episode.podcast?.title ?? "",
                    "feedURL": episode.podcast?.feedURL ?? "",
                    "guid": episode.guid,
                    "title": episode.title,
                    "duration": episode.duration
                ],
                "detector": [
                    "version": AdDetector.version,
                    "app": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1"
                ]
            ]
            payload["predictions"] = episode.adSegments
                .filter { $0.source == .detector || $0.source == .model }
                .map { segment in
                    [
                        "start": segment.start,
                        "end": segment.end,
                        "evidence": segment.evidence,
                        "source": segment.source == .model ? "model" : "detector",
                        "user": segment.override == .notAnAd ? "rejected" : "confirmed"
                    ] as [String: Any]
                }
            payload["annotations"] = episode.annotations.map { note in
                [
                    "start": note.start, "end": note.end, "type": note.kind,
                    "category": note.category, "source": note.sourceKind,
                    "needsReview": note.needsReview
                ] as [String: Any]
            }

            var windows: [ClosedRange<Double>] = []
            for segment in episode.adSegments {
                windows.append((segment.start - 60)...(segment.end + 60))
            }
            for note in episode.annotations {
                windows.append((note.start - 60)...(note.end + 60))
            }
            let excerpt = segments.filter { segment in
                windows.contains { $0.contains(segment.start) || $0.contains(segment.end) }
            }
            payload["transcript"] = excerpt.map {
                ["start": $0.start, "end": $0.end, "text": $0.text] as [String: Any]
            }
            if let data = try? JSONSerialization.data(withJSONObject: payload),
               let line = String(data: data, encoding: .utf8) {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }

    static func write(_ contents: String) -> URL? {
        let url = URL.documentsDirectory.appending(path: "listenarc-annotations.jsonl")
        try? contents.write(to: url, atomically: true, encoding: .utf8)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
}
