import SwiftUI
import SwiftData
import Combine

struct TranscriptView: View {
    let episode: Episode

    @Environment(PlayerService.self) private var player
    @Environment(Pipeline.self) private var pipeline
    @State private var query = ""
    @State private var chapterRefresh = 0

    private var segments: [TranscriptSegment] { transcriptSegments(episode) }
    private var searching: Bool { !query.isEmpty }

    var body: some View {
        Group {
            if segments.isEmpty {
                ContentUnavailableView {
                    Label("No transcript yet", systemImage: "text.quote")
                } description: {
                    Text("Download and process this episode to browse its transcript.")
                }
            } else if searching {
                List {
                    ForEach(matchingLines) { item in
                        TranscriptLineRow(line: item.line, episode: episode) {
                            play(item.line)
                        }
                    }
                }
                .listStyle(.plain)
            } else {
                List {
                    ForEach(chapterSections) { section in
                        if let chapter = section.chapter {
                            Section {
                                ForEach(section.lines) { item in
                                    TranscriptLineRow(line: item.line, episode: episode) {
                                        play(item.line)
                                    }
                                }
                            } header: {
                                Button {
                                    play(at: chapter.start)
                                } label: {
                                    HStack(spacing: 6) {
                                        Text(chapter.title)
                                        Spacer(minLength: 0)
                                        Image(systemName: "play.fill")
                                            .font(.caption2)
                                    }
                                }
                                .buttonStyle(.plain)
                                .foregroundStyle(.primary)
                            }
                        } else {
                            Section {
                                ForEach(section.lines) { item in
                                    TranscriptLineRow(line: item.line, episode: episode) {
                                        play(item.line)
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        // Establish an observation dependency even on SwiftData versions that
        // do not invalidate a view for a relationship row being inserted.
        .id(chapterRefresh)
        .navigationTitle("Transcript")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search transcript")
        .task(id: episode.guid) {
            guard episode.processing == .ready, episode.chapters.isEmpty else { return }
            await pipeline.generateChaptersIfNeeded(episode)
        }
        .onReceive(NotificationCenter.default.publisher(
            for: .listenArcEpisodeChaptersDidChange)) { note in
                guard note.object as? String == episode.guid else { return }
                chapterRefresh &+= 1
            }
    }

    private var matchingLines: [TranscriptLineItem] {
        segments.enumerated().compactMap { index, line in
            guard line.text.localizedStandardContains(query) else { return nil }
            return TranscriptLineItem(index: index, line: line)
        }
    }

    private var chapterSections: [TranscriptSection] {
        let chapters = episode.chapters.sorted { $0.start < $1.start }
        guard !chapters.isEmpty else {
            return [TranscriptSection(id: 0, chapter: nil,
                                      lines: indexedSegments)]
        }

        var buckets = Array(repeating: [TranscriptLineItem](), count: chapters.count + 1)
        for item in indexedSegments {
            let chapterIndex = chapters.lastIndex(where: { $0.start <= item.line.start })
            buckets[(chapterIndex ?? -1) + 1].append(item)
        }

        var sections: [TranscriptSection] = []
        if !buckets[0].isEmpty {
            sections.append(TranscriptSection(id: 0, chapter: nil, lines: buckets[0]))
        }
        for (index, chapter) in chapters.enumerated() where !buckets[index + 1].isEmpty {
            sections.append(TranscriptSection(id: index + 1,
                                              chapter: chapter,
                                              lines: buckets[index + 1]))
        }
        return sections
    }

    private var indexedSegments: [TranscriptLineItem] {
        segments.enumerated().map { TranscriptLineItem(index: $0.offset, line: $0.element) }
    }

    private func play(_ line: TranscriptSegment) {
        if player.current?.guid != episode.guid {
            guard player.load(episode, autoplay: false) else { return }
        }
        player.seek(to: line.start)
        player.play()
    }

    private func play(at seconds: Double) {
        if player.current?.guid != episode.guid {
            guard player.load(episode, autoplay: false) else { return }
        }
        player.seek(to: seconds)
        player.play()
    }
}

private struct TranscriptLineItem: Identifiable {
    let index: Int
    let line: TranscriptSegment
    var id: Int { index }
}

private struct TranscriptSection: Identifiable {
    let id: Int
    let chapter: Chapter?
    let lines: [TranscriptLineItem]
}

private struct TranscriptLineRow: View {
    let line: TranscriptSegment
    let episode: Episode
    let action: () -> Void

    @Environment(PlayerService.self) private var player

    private var isAd: Bool {
        episode.activeAdSegments.contains {
            line.start >= $0.start - 0.01 && line.end <= $0.end + 0.01
        }
    }

    private var isCurrent: Bool {
        player.current?.guid == episode.guid &&
        line.start <= player.time && player.time < line.end
    }

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "waveform")
                    .font(.caption)
                    .foregroundStyle(.tint)
                    .frame(width: 16, alignment: .center)
                    .opacity(isCurrent ? 1 : 0)
                Text(formatTime(line.start))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .frame(width: 44, alignment: .leading)
                Text(line.text)
                    .font(.callout)
                    .foregroundStyle(isAd ? AnyShapeStyle(.secondary)
                                      : AnyShapeStyle(.primary))
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .listRowBackground(isCurrent ? Color.accentColor.opacity(0.08) :
                            (isAd ? Color.orange.opacity(0.08) : Color.clear))
    }
}
