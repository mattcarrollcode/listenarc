import SwiftUI

struct WatchLibraryView: View {
    @Environment(WatchLibrary.self) private var library
    @Environment(WatchPlayer.self) private var player
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if library.episodes.isEmpty {
                    WatchEmptyView()
                } else {
                    list
                }
            }
            .navigationTitle("ListenArc")
            #if DEBUG
            .task { playIfRequested() }
            #endif
            .navigationDestination(for: String.self) { id in
                WatchNowPlayingView(episodeID: id)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink {
                        WatchSettingsView()
                    } label: {
                        Image(systemName: "gearshape")
                            .foregroundStyle(Palette.onTint)
                    }
                    .accessibilityLabel("Settings")
                }
            }
        }
    }

    private var list: some View {
        List {
            if let current = player.current {
                Section {
                    NavigationLink(value: current.id) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("NOW PLAYING")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Palette.highlighter)
                            Text(current.title)
                                .font(.custom(BrandFont.title, size: 15, relativeTo: .headline))
                                .foregroundStyle(Palette.text)
                                .lineLimit(2)
                        }
                    }
                }
            }
            Section {
                ForEach(library.episodes) { episode in
                    NavigationLink(value: episode.id) {
                        WatchEpisodeRow(episode: episode)
                    }
                }
                .onDelete { offsets in
                    library.delete(Set(offsets.map { library.episodes[$0].id }))
                }
            } header: {
                Text("On this watch")
            }
        }
    }
}

#if DEBUG
extension WatchLibraryView {
    /// Debug hook: `-debugPlay <seconds>` plays the first episode from there,
    /// so a skip can be watched without tapping.
    private func playIfRequested() {
        guard let value = UserDefaults.standard.string(forKey: "debugPlay"),
              let seconds = Double(value), let episode = library.episodes.first else { return }
        player.open(episode)
        player.seek(to: seconds)
        player.play()
        path = [episode.id]
    }
}
#endif

private struct WatchEpisodeRow: View {
    let episode: WatchEpisode

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(episode.show.uppercased())
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.secondary)
                .lineLimit(1)
            Text(episode.title)
                .font(.custom(BrandFont.title, size: 15, relativeTo: .headline))
                .foregroundStyle(Palette.text)
                .lineLimit(3)
            Text(meta)
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(Palette.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    /// "52 min · 3 ads", "18 min left · no ads", or "played".
    private var meta: String {
        let time: String
        if episode.played {
            time = "played"
        } else if episode.position > 30, episode.duration - episode.position > 60 {
            time = "\(formatDurationShort(episode.duration - episode.position)) left"
        } else {
            time = formatDurationShort(episode.duration)
        }
        let ads = episode.ads.isEmpty
            ? "no ads" : "\(episode.ads.count) ad\(episode.ads.count == 1 ? "" : "s")"
        return [time, ads].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

struct WatchNowPlayingView: View {
    let episodeID: String

    @Environment(WatchLibrary.self) private var library
    @Environment(WatchPlayer.self) private var player

    var body: some View {
        Group {
            if let episode = player.current, episode.id == episodeID {
                playing(episode)
            } else {
                ProgressView()
            }
        }
        .onAppear {
            guard player.current?.id != episodeID,
                  let episode = library.episode(episodeID) else { return }
            player.open(episode)
            player.play()
        }
    }

    private func playing(_ episode: WatchEpisode) -> some View {
        let total = max(player.duration, episode.duration, 1)
        return ScrollView {
            VStack(spacing: 8) {
                // A skip stands in for the title while it shows: nothing
                // moves, nothing is covered, and it stays on small screens.
                ZStack {
                    Text(episode.title)
                        .font(.custom(BrandFont.title, size: 15, relativeTo: .headline))
                        .foregroundStyle(Palette.text)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .opacity(player.lastSkip == nil ? 1 : 0)
                        .accessibilityHidden(player.lastSkip != nil)
                    if let skip = player.lastSkip {
                        WatchSkipToast(event: skip) { player.undoSkip() }
                            .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    }
                }
                .animation(.spring(duration: 0.3), value: player.lastSkip)
                WatchTimeline(time: player.time, duration: total, ads: episode.ads)
                    .frame(height: 14)
                HStack {
                    Text(formatTime(player.time))
                    Spacer()
                    Text("−" + formatTime(max(0, total - player.time)))
                }
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(Palette.secondary)
                HStack(spacing: 10) {
                    Button { player.skip(by: -15) } label: {
                        Image(systemName: "gobackward.15").font(.title3)
                    }
                    .accessibilityLabel("Back 15 seconds")
                    Button { player.toggle() } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(Palette.onTint)
                            .frame(width: 54, height: 54)
                            .background(Palette.tint, in: Circle())
                    }
                    .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                    Button { player.skip(by: 30) } label: {
                        Image(systemName: "goforward.30").font(.title3)
                    }
                    .accessibilityLabel("Forward 30 seconds")
                }
                .buttonStyle(.plain)
                if let notice = player.notice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(Palette.attention)
                        .multilineTextAlignment(.center)
                } else {
                    Text(adsLine(episode))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Palette.secondary)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .navigationTitle(episode.show)
    }

    /// "3 ads · 2:41 to skip", which is the point of having them here.
    private func adsLine(_ episode: WatchEpisode) -> String {
        guard !episode.ads.isEmpty else { return "No ads found" }
        let count = "\(episode.ads.count) ad\(episode.ads.count == 1 ? "" : "s")"
        return player.skipsAds
            ? "\(count) · \(formatTime(episode.adSeconds)) to skip"
            : "\(count) · skipping off"
    }
}

/// The episode as a line: hatched ads, what's played, and the playhead.
struct WatchTimeline: View {
    let time: Double
    let duration: Double
    let ads: [WatchEpisode.Ad]

    var body: some View {
        Canvas { context, size in
            let total = max(duration, 1)
            let middle = size.height / 2
            func x(_ seconds: Double) -> CGFloat {
                CGFloat(min(max(seconds, 0), total) / total) * size.width
            }
            var line = Path()
            line.move(to: CGPoint(x: 0, y: middle))
            line.addLine(to: CGPoint(x: size.width, y: middle))
            context.stroke(line, with: .color(Palette.hatch),
                           style: StrokeStyle(lineWidth: 3, lineCap: .round))
            for ad in ads {
                let rect = CGRect(x: x(ad.start), y: middle - 5,
                                  width: max(2, x(ad.end) - x(ad.start)), height: 10)
                let shape = Path(roundedRect: rect, cornerRadius: 2)
                context.fill(shape, with: .color(.black))
                context.drawLayer { layer in
                    layer.clip(to: shape)
                    var stripes = Path()
                    var stripe = rect.minX - rect.height
                    while stripe < rect.maxX {
                        stripes.move(to: CGPoint(x: stripe, y: rect.maxY))
                        stripes.addLine(to: CGPoint(x: stripe + rect.height, y: rect.minY))
                        stripe += 4
                    }
                    layer.stroke(stripes, with: .color(Palette.secondary), lineWidth: 1.5)
                }
            }
            var played = Path()
            played.move(to: CGPoint(x: 0, y: middle))
            played.addLine(to: CGPoint(x: x(time), y: middle))
            context.stroke(played, with: .color(Palette.highlighter),
                           style: StrokeStyle(lineWidth: 3, lineCap: .round))
            context.fill(Path(ellipseIn: CGRect(x: x(time) - 5, y: middle - 5, width: 10, height: 10)),
                         with: .color(.white))
        }
        .accessibilityElement()
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(formatTime(time)) of \(formatTime(duration)), \(ads.count) ads")
    }
}

/// "Skipped 1:32 · Undo", with a click as the playhead lands.
private struct WatchSkipToast: View {
    let event: PlaybackSkipPolicy.Event
    let undo: () -> Void

    var body: some View {
        Button(action: undo) {
            HStack(spacing: 6) {
                WatchArcGlyph()
                    .stroke(Palette.highlighter, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .frame(width: 16, height: 9)
                Text("Skipped \(formatTime(event.duration))")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.white)
                Text("Undo")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(Palette.highlighter)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Palette.ink, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Skipped \(formatTime(event.duration)) of ads. Undo")
    }
}

/// The mark's arc and baseline stubs, small.
private struct WatchArcGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let radius = rect.width * 0.3
        let center = CGPoint(x: rect.midX, y: rect.maxY)
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: center.x - radius, y: rect.maxY))
        path.addArc(center: center, radius: radius, startAngle: .degrees(180),
                    endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        return path
    }
}

private struct WatchEmptyView: View {
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                ArcMark(line: Palette.secondary, hatch: Palette.hatch, arc: Palette.highlighter)
                    .frame(width: 70)
                Text("Nothing on your watch")
                    .font(.custom(BrandFont.title, size: 16, relativeTo: .headline))
                    .foregroundStyle(Palette.text)
                    .multilineTextAlignment(.center)
                Text("On iPhone, open an episode and choose Send, or keep Up Next on your watch in Settings.")
                    .font(.footnote)
                    .foregroundStyle(Palette.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.top, 6)
        }
    }
}

private struct WatchSettingsView: View {
    @Environment(WatchLibrary.self) private var library
    @Environment(WatchPlayer.self) private var player

    var body: some View {
        @Bindable var player = player
        List {
            Toggle("Skip ads", isOn: $player.skipsAds)
            LabeledContent("Episodes", value: "\(library.episodes.count)")
            LabeledContent("Storage",
                           value: ByteCountFormatter.string(fromByteCount: library.storageBytes,
                                                            countStyle: .file))
            if library.episodes.contains(where: \.played) {
                Button("Remove played episodes", role: .destructive) {
                    library.delete(Set(library.episodes.filter(\.played).map(\.id)))
                }
            }
        }
        .navigationTitle("Settings")
    }
}
