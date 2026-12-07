import SwiftUI
import WatchKit

/// The Watch has one library and one modal player. Returning to the library
/// leaves playback running; reopening the player never starts paused audio.
struct WatchLibraryView: View {
    @Environment(WatchLibrary.self) private var library
    @Environment(WatchPlayer.self) private var player
    @State private var showingPlayer = false

    var body: some View {
        NavigationStack {
            Group {
                if library.episodes.isEmpty {
                    WatchEmptyView()
                } else {
                    List(library.episodes) { episode in
                        WatchEpisodeCard(episode: episode) {
                            player.open(episode)
                            showingPlayer = true
                            player.play()
                        }
                        .listRowBackground(RoundedRectangle(cornerRadius: 22).fill(Palette.surface))
                    }
                    .listStyle(.carousel)
                }
            }
            .navigationTitle("ListenArc")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingPlayer = true } label: {
                        Image(systemName: player.isPlaying ? "waveform" : "play.circle")
                    }
                    .tint(.white.opacity(0.14)).foregroundStyle(.white)
                    .disabled(player.current == nil)
                    .accessibilityLabel("Now Playing")
                }
            }
        }
        .fullScreenCover(isPresented: $showingPlayer) { WatchNowPlayingView() }
        .alert("Couldn’t save library", isPresented: Binding(
            get: { library.storageError != nil },
            set: { if !$0 { library.clearStorageError() } })) {
                Button("OK") { library.clearStorageError() }
            } message: {
                Text(library.storageError ?? "")
            }
        .task {
            player.restoreLastEpisode()
            #if DEBUG
            if let preview = UserDefaults.standard.string(forKey: "watchPreview"),
               preview != "library", let episode = library.episodes.first {
                player.open(episode)
                showingPlayer = true
            }
            #endif
        }
    }
}

private struct WatchEpisodeCard: View {
    let episode: WatchEpisode
    let open: () -> Void
    @Environment(WatchLibrary.self) private var library
    @State private var showingActions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Button(action: open) {
                    HStack(spacing: 8) {
                        WatchArtwork(episode: episode).frame(width: 34, height: 34)
                        Text(episode.show)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Button { showingActions = true } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 30, height: 30)
                        .background(.white.opacity(0.10), in: Circle())
                }
                .accessibilityLabel("Actions for \(episode.title)")
            }
            Button(action: open) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(episode.title)
                        .font(.custom(BrandFont.title, size: 18, relativeTo: .headline))
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 5) {
                        Image(systemName: episode.played ? "checkmark" : "play.fill")
                        Text(episode.played ? "Played" : remaining)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.down.circle.fill")
                            .accessibilityLabel("Downloaded on this Watch")
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.secondary)
                }
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Palette.text)
        .padding(.vertical, 8)
        .confirmationDialog(episode.title, isPresented: $showingActions) {
            Button("Play", action: open)
            Button("Remove from Watch", role: .destructive) { library.delete([episode.id]) }
        }
    }

    private var remaining: String {
        episode.position > 30
            ? "\(formatDurationShort(max(0, episode.duration - episode.position))) left"
            : formatDurationShort(episode.duration)
    }
}

struct WatchNowPlayingView: View {
    @Environment(WatchPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var showingOptions = false
    @State private var showingVolume = false
    @State private var volumeDismissal: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Group {
                if let episode = player.current {
                    playing(episode)
                } else {
                    ContentUnavailableView("Nothing playing", systemImage: "play.circle")
                }
            }
            .background {
                LinearGradient(colors: [Palette.tint.opacity(0.22), Palette.ink, .black],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .tint(.white.opacity(0.14)).foregroundStyle(.white)
                        .accessibilityLabel("Close player")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingOptions = true } label: { Image(systemName: "ellipsis") }
                        .tint(.white.opacity(0.14)).foregroundStyle(.white)
                        .accessibilityLabel("Playback options")
                }
            }
        }
        .sheet(isPresented: $showingOptions) { WatchPlaybackOptionsView() }
        .onChange(of: player.current?.id) { _, id in if id == nil { dismiss() } }
        .onChange(of: player.outputVolume) { _, _ in
            guard !showingOptions else { return }
            showingVolume = true
            volumeDismissal?.cancel()
            volumeDismissal = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                showingVolume = false
            }
        }
        .onDisappear { volumeDismissal?.cancel() }
        #if DEBUG
        .task {
            showingOptions = UserDefaults.standard.string(forKey: "watchPreview") == "options"
        }
        #endif
    }

    /// Reserve space for every row. The artwork absorbs size differences;
    /// the title and transport controls never compete with a volume row.
    private func playing(_ episode: WatchEpisode) -> some View {
        GeometryReader { geometry in
            let compact = geometry.size.height < 190
            let gap: CGFloat = compact ? 4 : 7
            let transport: CGFloat = compact ? 44 : 52
            let artwork = max(36, min(116, geometry.size.height - transport - 39 - gap * 3))
            VStack(spacing: gap) {
                WatchArtwork(episode: episode)
                    .frame(width: artwork, height: artwork)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .trailing) {
                        WatchVolumeControl(focused: !showingOptions)
                            .frame(width: 40, height: 56)
                            .opacity(showingVolume ? 1 : 0.01)
                            .accessibilityLabel("Volume. Turn the Digital Crown to adjust.")
                    }
                ZStack {
                    if let notice = player.notice {
                        Text(notice).font(.system(size: 11))
                            .foregroundStyle(Palette.attention)
                            .lineLimit(1)
                    } else if let skip = player.lastSkip {
                        Button { player.undoSkip() } label: {
                            Text("Skipped \(formatTime(skip.duration)) · Undo")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Palette.highlighter)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)
                    } else {
                        WatchScrollingTitle(title: episode.title, fontSize: compact ? 15 : 17)
                    }
                }
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
                .frame(height: 22)
                // The chapter playing, under the episode title; the phone
                // sends each chapter's title or, until it is written, its type.
                HStack(spacing: 0) {
                    if let chapter = episode.chapters.filter({ $0.start <= player.time + 0.5 })
                        .max(by: { $0.start < $1.start }), !chapter.title.isEmpty {
                        Text(chapter.title + " · ").lineLimit(1)
                    }
                    Text("\(formatTime(max(0, player.duration - player.time))) left")
                        .fixedSize()
                }
                .font(.system(size: 13, design: .rounded))
                .foregroundStyle(Palette.secondary)
                .frame(height: 17)
                .monospacedDigit()
                HStack(spacing: 12) {
                    transportButton("gobackward.15", label: "Back 15 seconds", size: transport - 10) {
                        player.skip(by: -15)
                    }
                    Button { player.toggle() } label: {
                        Group {
                            if player.isStarting { ProgressView().tint(Palette.onTint) }
                            else { Image(systemName: player.isPlaying ? "pause.fill" : "play.fill") }
                        }
                        .font(.system(size: 23, weight: .bold))
                        .foregroundStyle(Palette.onTint)
                        .frame(width: transport, height: transport)
                        .background(Palette.tint, in: Circle())
                    }
                    .accessibilityLabel(player.isStarting ? "Cancel playback" : player.isPlaying ? "Pause" : "Play")
                    transportButton("goforward.30", label: "Forward 30 seconds", size: transport - 10) {
                        player.skip(by: 30)
                    }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center)
        }
        .padding(.horizontal, 6)
        .padding(.bottom, 8)
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private func transportButton(_ symbol: String, label: String, size: CGFloat,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .semibold))
                .frame(width: size, height: size)
                .background(.white.opacity(0.12), in: Circle())
        }
        .accessibilityLabel(label)
    }
}

private struct WatchPlaybackOptionsView: View {
    @Environment(WatchPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var showingOutput = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Button { showingOutput = true } label: {
                    HStack {
                        Text("AirPlay").font(.headline)
                        Spacer()
                        Image(systemName: "airplay.audio")
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 60)
                    .background(Palette.surface, in: RoundedRectangle(cornerRadius: 20))
                }
                HStack(spacing: 0) {
                    Button { player.changeSpeed(by: -0.25) } label: {
                        Image(systemName: "tortoise.fill").frame(maxWidth: .infinity, minHeight: 56)
                    }
                    .disabled(player.playbackRate <= 0.5)
                    .accessibilityLabel("Slower")
                    Divider().frame(height: 44)
                    Text(WatchPlaybackSpeed.label(player.playbackRate))
                        .font(.system(size: 20, weight: .semibold))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("Playback speed")
                        .accessibilityValue(WatchPlaybackSpeed.label(player.playbackRate))
                    Divider().frame(height: 44)
                    Button { player.changeSpeed(by: 0.25) } label: {
                        Image(systemName: "hare.fill").frame(maxWidth: .infinity, minHeight: 56)
                    }
                    .disabled(player.playbackRate >= 3)
                    .accessibilityLabel("Faster")
                }
                .background(Palette.surface, in: RoundedRectangle(cornerRadius: 20))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 4)
            .frame(maxHeight: .infinity, alignment: .center)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .tint(.white.opacity(0.14)).foregroundStyle(.white)
                        .accessibilityLabel("Close playback options")
                }
            }
        }
        .sheet(isPresented: $showingOutput) { WatchAudioOutputView() }
    }
}

/// A real system-volume control owns the crown only while the player is visible.
/// Avoid refocusing on every playback tick, which resets the system indicator.
private struct WatchVolumeControl: WKInterfaceObjectRepresentable {
    let focused: Bool
    final class Coordinator { var focused = false }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeWKInterfaceObject(context: Context) -> WKInterfaceVolumeControl {
        WKInterfaceVolumeControl(origin: .local)
    }
    func updateWKInterfaceObject(_ control: WKInterfaceVolumeControl, context: Context) {
        guard context.coordinator.focused != focused else { return }
        context.coordinator.focused = focused
        if focused { control.focus() } else { control.resignFocus() }
    }
    static func dismantleWKInterfaceObject(_ control: WKInterfaceVolumeControl, coordinator: Coordinator) {
        control.resignFocus()
    }
}

/// Long episode names pan within one reserved line, like the system player.
/// Reduce Motion and the dimmed always-on display keep the title still.
private struct WatchScrollingTitle: View {
    let title: String
    let fontSize: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isLuminanceReduced) private var dimmed
    @State private var textWidth: CGFloat = 0
    @State private var start = Date.now

    var body: some View {
        GeometryReader { geometry in
            let distance = max(0, textWidth - geometry.size.width)
            TimelineView(.animation(minimumInterval: 1.0 / 20,
                                    paused: distance == 0 || reduceMotion || dimmed)) { timeline in
                Text(title)
                    .font(.custom(BrandFont.title, size: fontSize))
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { textWidth = $0 }
                    .offset(x: offset(at: timeline.date, distance: distance))
                    .frame(width: geometry.size.width, height: geometry.size.height,
                           alignment: distance > 0 ? .leading : .center)
            }
            .clipped()
        }
        .onChange(of: title) { _, _ in start = .now }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }

    private func offset(at date: Date, distance: CGFloat) -> CGFloat {
        guard distance > 0, !reduceMotion, !dimmed else { return 0 }
        let travel = Double(distance) / 16
        let elapsed = max(0, date.timeIntervalSince(start)).truncatingRemainder(dividingBy: 2 * travel + 4)
        if elapsed < 2 { return 0 }
        if elapsed < 2 + travel { return -CGFloat(elapsed - 2) * 16 }
        if elapsed < 4 + travel { return -distance }
        return -distance + CGFloat(elapsed - 4 - travel) * 16
    }
}

private struct WatchArtwork: View {
    let episode: WatchEpisode
    var body: some View {
        Group {
            if let data = episode.artworkData, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Palette.ink
                    ArcMark(line: Palette.secondary, hatch: Palette.hatch, arc: Palette.highlighter)
                        .padding(10)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }
}

private struct WatchEmptyView: View {
    var body: some View {
        ContentUnavailableView {
            Label("No episodes yet", systemImage: "applewatch")
        } description: {
            Text("On iPhone, open the Queue, then ⋯ › Apple Watch, and select episodes to send.")
        }
    }
}
