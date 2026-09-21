import SwiftData
import SwiftUI

/// Home. The queue, with its readiness in one line, the next episode first,
/// and the time the ads would have cost.
struct UpNextView: View {
    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app
    @Query(filter: #Predicate<Episode> { $0.addedToQueueAt != nil },
           sort: \Episode.addedToQueueAt) private var queuedRows: [Episode]
    private var queued: [Episode] { queuedRows.sorted(by: Episode.queuePrecedes) }
    @State private var savedThisWeek: Double = 0

    var body: some View {
        let episodes = queued
        NavigationStack {
            Group {
                if episodes.isEmpty {
                    ScrollView {
                        EmptyState(
                            title: "Nothing up next",
                            message: "Add episodes from Latest or a show. ListenArc gets them ready, ads found, before you press play."
                        ) {
                            Button("Browse Latest") { app.selectedTab = .latest }
                                .buttonStyle(.brandFilledCompact)
                        }
                        .padding(.top, 60)
                    }
                } else {
                    queueList(episodes)
                }
            }
            .background(Palette.ground)
            .navigationTitle("Up Next")
            .navigationDestination(for: Episode.self) { EpisodeDetailView(episode: $0) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink { WatchManagementView() } label: { Image(systemName: "applewatch") }
                        .accessibilityLabel("Manage Apple Watch")
                }
                if episodes.count > 1 { ToolbarItem(placement: .topBarLeading) { EditButton() } }
            }
            .task { savedThisWeek = PlaybackStats.savedThisWeek() }
            .onChange(of: player.lastSkip) { _, _ in
                savedThisWeek = PlaybackStats.savedThisWeek()
            }
        }
    }

    private func queueList(_ queued: [Episode]) -> some View {
        let requested = app.autoPrepareQueuedEpisodes
        return List {
            Section {
                SummaryHeader(episodes: queued, requested: requested, retry: retryFailed)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 8, trailing: 20))

                ForEach(Array(queued.enumerated()), id: \.element.persistentModelID) { index, episode in
                    Group {
                        if index == 0 {
                            NavigationLink(value: episode) {
                                NextUpCard(episode: episode, requested: requested)
                            }
                            .navigationLinkIndicatorVisibility(.hidden)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 14, trailing: 16))
                        } else {
                            NavigationLink(value: episode) {
                                EpisodeRow(episode: episode, requested: requested)
                            }
                            .listRowBackground(Color.clear)
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 64 }
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button {
                            EpisodeAutomation.removeFromQueue(
                                episode, context: context, pipeline: pipeline)
                        } label: {
                            Label("Remove", systemImage: "minus.circle")
                        }
                        .tint(Palette.secondary)
                    }
                    .swipeActions(edge: .leading) {
                        Button {
                            if player.load(episode) { app.showingPlayer = true }
                        } label: {
                            Label("Play", systemImage: "play.fill")
                        }
                        .tint(Palette.tint)
                    }
                    .contextMenu { EpisodeContextMenu(episode: episode) }
                }
                .onMove(perform: move)
                .onDelete { offsets in
                    for episode in offsets.map({ queued[$0] }) {
                        EpisodeAutomation.removeFromQueue(
                            episode, context: context, pipeline: pipeline)
                    }
                }
            }

            if savedThisWeek >= 60 {
                Section {
                    HStack(spacing: 8) {
                        Image("GlyphTimeBack")
                            .renderingMode(.template)
                            .foregroundStyle(Palette.secondary)
                            .accessibilityHidden(true)
                        Text("Saved \(formatDurationShort(savedThisWeek)) of ads this week")
                            .font(.footnote)
                            .foregroundStyle(Palette.secondary)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .padding(.top, 8)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    private func move(from source: IndexSet, to destination: Int) {
        var reordered = queued
        reordered.move(fromOffsets: source, toOffset: destination)
        let base = Date.now
        do {
            try Persistence.transaction(context, operation: "Reorder queue", pipeline: pipeline) {
                for (index, episode) in reordered.enumerated() {
                    episode.addedToQueueAt = base.addingTimeInterval(Double(index - reordered.count))
                }
            }
        } catch { return }
        WatchSync.shared.sync()
    }

    private func retryFailed() {
        for episode in queued where Readiness.of(episode, progress: pipeline.rowProgress(for: episode)) == .needsRetry {
            if episode.processing == .ready { pipeline.requestChapters(episode, retry: true) }
            else { BackgroundWork.prepareNow(episode, pipeline: pipeline) }
        }
    }
}

/// "2 of 4 ready · 1 preparing · 1 needs a retry", then the time and ads ahead.
private struct SummaryHeader: View {
    let episodes: [Episode]
    let requested: Bool
    @Environment(Pipeline.self) private var pipeline

    private var states: [Readiness] {
        episodes.map { Readiness.of($0, progress: pipeline.rowProgress(for: $0),
                                    requested: requested) }
    }
    let retry: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let states = states
        let summary = ReadinessSummary(states)
        VStack(alignment: .leading, spacing: 6) {
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 10))
            layout {
                Text(summary.text)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(summary.allReady ? Palette.onHighlight : Palette.text)
                    .padding(.horizontal, summary.allReady ? 6 : 0)
                    .padding(.vertical, summary.allReady ? 2 : 0)
                    .background(summary.allReady ? Palette.highlighterWash : .clear,
                                in: RoundedRectangle(cornerRadius: 4))
                if summary.needsRetry > 0 {
                    Button("Retry", action: retry)
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.borderless)
                }
            }
            Text(aheadText(states: states))
                .font(.meta(.caption))
                .foregroundStyle(Palette.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// "3 h 12 min · 11 ads to skip", over what is still to play.
    private func aheadText(states: [Readiness]) -> String {
        let seconds = episodes.reduce(0.0) {
            $0 + max(0, $1.duration - ($1.isCompleted ? $1.duration : $1.playPosition))
        }
        let ads = zip(episodes, states).reduce(0) {
            $0 + ($1.1 == .ready ? $1.0.activeAdCount : 0)
        }
        var parts: [String] = []
        if let time = Estimates.format(seconds) { parts.append(time) }
        if ads > 0 { parts.append("\(ads) ad\(ads == 1 ? "" : "s") to skip") }
        return parts.isEmpty ? " " : parts.joined(separator: " · ")
    }
}

/// The next episode, larger, with a play button.
private struct NextUpCard: View {
    let episode: Episode
    let requested: Bool

    @Environment(Pipeline.self) private var pipeline
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let progress = pipeline.rowProgress(for: episode)
        let readiness = Readiness.of(episode, progress: progress, requested: requested)
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 14))
        layout {
            Artwork(url: episode.podcast?.artworkURL, size: 76, corner: 16)
            VStack(alignment: .leading, spacing: 4) {
                if let show = episode.podcast?.title {
                    Text(show).eyebrow().lineLimit(1)
                }
                Text(episode.title)
                    .font(.headline)
                    .foregroundStyle(Palette.text)
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                HStack(spacing: 10) {
                    EpisodeMetaLine(episode: episode, readiness: readiness,
                                    progress: progress)
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                    Spacer(minLength: 0)
                    PlayCircleButton(episode: episode, size: 38)
                }
            }
        }
        .padding(14)
        .background(Palette.surface,
                    in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
            .strokeBorder(Palette.rule.opacity(0.6)))
    }
}

/// The long-press menu every episode row shares.
struct EpisodeContextMenu: View {
    let episode: Episode

    @Environment(\.modelContext) private var context
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player
    @Environment(AppModel.self) private var app

    var body: some View {
        Button {
            if player.load(episode) { app.showingPlayer = true }
        } label: {
            Label("Play", systemImage: "play.fill")
        }
        Button {
            EpisodeAutomation.toggleQueue(episode, context: context, app: app, pipeline: pipeline)
        } label: {
            if episode.addedToQueueAt == nil {
                Label("Add to Up Next", systemImage: "text.append")
            } else {
                Label("Remove from Up Next", systemImage: "minus.circle")
            }
        }
        if episode.addedToQueueAt != nil, WatchSync.shared.state(for: episode) == .notSent {
            Button {
                WatchSync.shared.request(episode)
            } label: {
                Label("Send to Apple Watch", systemImage: "applewatch")
            }
        }
        if episode.processing != .ready {
            PrepareEpisodeButton(episode: episode) {
                Label("Prepare now", systemImage: "arrow.down.circle")
            }
        }
    }
}
