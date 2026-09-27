import SwiftUI

/// One ad on the timeline. `skipped` is whether playback will skip it, which
/// depends on the ad's source and the model-skipping setting.
struct TimelineAd: Equatable, Sendable {
    let start: Double
    let end: Double
    let skipped: Bool
}

/// The player's timeline: chapter ticks above the line, hatched ads on it, a
/// dashed arc over the next ad before it happens, the playhead, and the hop
/// when a skip lands. Drawn for the player's always-dark ground.
///
/// This is the only player subtree that observes the 0.25 s playhead;
/// `ArcTimelineTrack` takes no time input, so its body is not rebuilt per tick.
struct ArcTimeline: View {
    let duration: Double
    let chapterStarts: [Double]
    let ads: [TimelineAd]
    let onTimeChange: (Double) -> Void

    @Environment(PlayerService.self) private var player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrubbing = false
    @State private var scrubValue: Double = 0
    @State private var width: CGFloat = 1
    @State private var hop: PlayerService.SkipEvent?
    @State private var hopProgress: CGFloat = 0
    @State private var hopOpacity: Double = 0

    private var displayedTime: Double { scrubbing ? scrubValue : player.time }

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                ArcTimelineTrack(duration: duration, chapterStarts: chapterStarts, ads: ads)
                ArcTimelineOverlay(time: displayedTime, duration: duration, ads: ads,
                                   previewsSkips: player.skipAdsEnabled && (player.current?.podcast?.skipsAdsEnabled ?? true), hop: hop,
                                   hopProgress: hopProgress, hopOpacity: hopOpacity)
            }
            .frame(height: 44)
            .contentShape(Rectangle())
            .gesture(scrub)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = max(1, $0) }

            HStack {
                Text(formatTime(displayedTime))
                Spacer()
                Text("−" + formatTime(max(0, duration - displayedTime)))
            }
            .font(.meta(.caption2))
            .foregroundStyle(Color.white.opacity(0.72))
        }
        .onAppear { onTimeChange(player.time) }
        .onChange(of: player.time) { _, time in onTimeChange(time) }
        .onChange(of: player.lastSkip) { _, event in animateHop(event) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Playback position")
        .accessibilityValue("\(formatTime(displayedTime)) of \(formatTime(duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: player.seek(to: displayedTime + 15)
            case .decrement: player.seek(to: displayedTime - 15)
            @unknown default: break
            }
        }
        .accessibilityAction(named: "Next chapter") { player.seekToNextChapter() }
        .accessibilityAction(named: "Previous chapter") { player.seekToPreviousChapter() }
        .accessibilityAction(named: "Skip past the next ad") {
            if let next = ads.first(where: { $0.start > displayedTime }) {
                player.seek(to: next.end)
            }
        }
    }

    private var scrub: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let total = max(duration, 1)
                scrubbing = true
                scrubValue = max(0, min(total, total * value.location.x / width))
            }
            .onEnded { _ in
                player.seek(to: scrubValue)
                scrubbing = false
            }
    }

    private func animateHop(_ event: PlayerService.SkipEvent?) {
        guard let event, !reduceMotion else { return }
        hop = event
        hopProgress = 0
        hopOpacity = 1
        withAnimation(.spring(duration: 0.45)) { hopProgress = 1 }
        withAnimation(.easeOut(duration: 0.8).delay(1.4)) { hopOpacity = 0 }
    }
}

/// The static layer: line, chapter ticks, and hatched ads.
private struct ArcTimelineTrack: View {
    let duration: Double
    let chapterStarts: [Double]
    let ads: [TimelineAd]

    var body: some View {
        Canvas { context, size in
            let total = max(duration, 1)
            let baseline = size.height * 0.64
            func x(_ time: Double) -> CGFloat { CGFloat(time / total) * size.width }

            var line = Path()
            line.move(to: CGPoint(x: 0, y: baseline))
            line.addLine(to: CGPoint(x: size.width, y: baseline))
            context.stroke(line, with: .color(.white.opacity(0.28)),
                           style: StrokeStyle(lineWidth: 4, lineCap: .round))

            var ticks = Path()
            for start in chapterStarts where start > 0.5 && start < total {
                ticks.move(to: CGPoint(x: x(start), y: baseline - 19))
                ticks.addLine(to: CGPoint(x: x(start), y: baseline - 11))
            }
            context.stroke(ticks, with: .color(.white.opacity(0.6)),
                           style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

            for ad in ads {
                let rect = CGRect(x: x(ad.start), y: baseline - 6,
                                  width: max(3, x(ad.end) - x(ad.start)), height: 12)
                let shape = Path(roundedRect: rect, cornerRadius: 3)
                context.fill(shape, with: .color(Palette.ink.opacity(0.55)))
                context.drawLayer { layer in
                    layer.clip(to: shape)
                    var stripes = Path()
                    var stripe = rect.minX - rect.height
                    while stripe < rect.maxX {
                        stripes.move(to: CGPoint(x: stripe, y: rect.maxY))
                        stripes.addLine(to: CGPoint(x: stripe + rect.height, y: rect.minY))
                        stripe += 5
                    }
                    layer.stroke(stripes, with: .color(.white.opacity(ad.skipped ? 0.6 : 0.28)),
                                 lineWidth: 1.8)
                }
            }
        }
        .accessibilityHidden(true)
    }
}

/// The time-dependent layer: progress, the next skip's arc, the hop, and the
/// playhead.
private struct ArcTimelineOverlay: View {
    let time: Double
    let duration: Double
    let ads: [TimelineAd]
    let previewsSkips: Bool
    let hop: PlayerService.SkipEvent?
    let hopProgress: CGFloat
    let hopOpacity: Double

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let baseline = geometry.size.height * 0.64
            let total = max(duration, 1)
            let x: (Double) -> CGFloat = { CGFloat(min(max($0, 0), total) / total) * width }
            ZStack(alignment: .topLeading) {
                Path { path in
                    path.move(to: CGPoint(x: 0, y: baseline))
                    path.addLine(to: CGPoint(x: x(time), y: baseline))
                }
                .stroke(Palette.highlighter, style: StrokeStyle(lineWidth: 4, lineCap: .round))

                if previewsSkips,
                   let next = ads.first(where: { $0.skipped && $0.start > time + 0.5 }) {
                    HopArc(from: x(next.start) - 3, to: x(next.end) + 3, baseline: baseline,
                           progress: 1)
                        .stroke(Palette.highlighter.opacity(0.7),
                                style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [3, 3]))
                }

                if let hop {
                    HopArc(from: x(hop.from), to: x(hop.to), baseline: baseline,
                           progress: hopProgress)
                        .stroke(Palette.highlighter,
                                style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .opacity(hopOpacity)
                    HopDot(from: x(hop.from), to: x(hop.to), baseline: baseline,
                           progress: hopProgress, radius: 6)
                        .fill(Palette.highlighter)
                        .opacity(hopOpacity * (hopProgress < 1 ? 1 : 0))
                }

                Circle()
                    .fill(Color.white)
                    .frame(width: 14, height: 14)
                    .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                    .position(x: x(time), y: baseline)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A semicircle from `from` to `to` above the baseline, trimmed by progress.
struct HopArc: Shape {
    var from: CGFloat
    var to: CGFloat
    var baseline: CGFloat
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let radius = max(2, (to - from) / 2)
        var arc = Path()
        arc.addArc(center: CGPoint(x: from + radius, y: baseline), radius: min(radius, baseline),
                   startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        return arc.trimmedPath(from: 0, to: max(0, min(1, progress)))
    }
}

/// The playhead in flight along a `HopArc`.
struct HopDot: Shape {
    var from: CGFloat
    var to: CGFloat
    var baseline: CGFloat
    var progress: CGFloat
    var radius: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let arcRadius = max(2, (to - from) / 2)
        let angle = Double.pi * (1 - Double(max(0, min(1, progress))))
        let center = CGPoint(x: from + arcRadius + cos(angle) * arcRadius,
                             y: baseline - sin(angle) * min(arcRadius, baseline))
        return Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                      width: radius * 2, height: radius * 2))
    }
}
