import SwiftUI

/// Four arcs that close into a ring as an episode downloads, is transcribed,
/// has its ads found, and gets chapters. Filled when ready; amber when it needs a retry.
struct ReadyRing: View {
    let readiness: Readiness
    var size: CGFloat = 24

    /// The gap between quarters, as a fraction of the circle.
    private let gap = 0.05

    var body: some View {
        let line = max(2, size * 0.11)
        ZStack {
            switch readiness {
            case .notPrepared:
                Circle()
                    .inset(by: line / 2)
                    .stroke(Palette.secondary.opacity(0.6),
                            style: StrokeStyle(lineWidth: line, lineCap: .round,
                                               dash: [0.1, line * 1.6]))
            case .queued:
                quarters(line: line, color: Palette.hatch)
            case .preparing(let stages, let paused):
                quarters(line: line, color: Palette.hatch)
                ForEach(Array([stages.download, stages.transcribe, stages.ads, stages.chapters].enumerated()),
                        id: \.offset) { index, fraction in
                    if fraction > 0 {
                        quarter(index, fraction: fraction)
                            .stroke(fraction >= 1 ? Palette.ringDone : Palette.ringActive,
                                    style: StrokeStyle(lineWidth: line, lineCap: .round))
                            .padding(line / 2)
                    }
                }
                .opacity(paused ? 0.55 : 1)
            case .ready:
                Circle().fill(Palette.ringDone)
                ArcGlyph(lineWidth: size * 0.1)
                    .stroke(Palette.ringGlyph,
                            style: StrokeStyle(lineWidth: size * 0.1, lineCap: .round))
                    .padding(size * 0.2)
            case .needsRetry:
                Circle()
                    .inset(by: line / 2)
                    .stroke(Palette.attention, lineWidth: line)
                Image(systemName: "exclamationmark")
                    .font(.system(size: size * 0.5, weight: .heavy))
                    .foregroundStyle(Palette.attention)
            }
        }
        .frame(width: size, height: size)
        .animation(.easeOut(duration: 0.3), value: readiness)
        .accessibilityElement()
        .accessibilityLabel(readiness.accessibilityLabel)
    }

    private func quarters(line: CGFloat, color: Color) -> some View {
        ZStack {
            ForEach(0..<4, id: \.self) { index in
                quarter(index, fraction: 1)
                    .stroke(color, style: StrokeStyle(lineWidth: line, lineCap: .round))
            }
        }
        .padding(line / 2)
    }

    private func quarter(_ index: Int, fraction: Double) -> some Shape {
        let start = Double(index) / 4 + gap / 2
        let end = Double(index + 1) / 4 - gap / 2
        return Circle()
            .trim(from: start, to: start + (end - start) * min(1, fraction))
            .rotation(.degrees(-90))
    }
}

/// The mark's arc with its two baseline stubs, small enough to sit inside the
/// ready disc.
struct ArcGlyph: Shape {
    var lineWidth: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let baseline = rect.minY + rect.height * 0.72
        let radius = rect.width * 0.27
        let center = CGPoint(x: rect.midX, y: baseline)
        path.move(to: CGPoint(x: rect.minX, y: baseline))
        path.addLine(to: CGPoint(x: center.x - radius, y: baseline))
        path.addArc(center: center, radius: radius, startAngle: .degrees(180),
                    endAngle: .degrees(0), clockwise: false)
        path.move(to: CGPoint(x: center.x + radius, y: baseline))
        path.addLine(to: CGPoint(x: rect.maxX, y: baseline))
        return path
    }
}

#Preview("Readiness ring") {
    HStack(spacing: 16) {
        ReadyRing(readiness: .notPrepared)
        ReadyRing(readiness: .queued)
        ReadyRing(readiness: .preparing(.init(download: 1, transcribe: 0.6), paused: false))
        ReadyRing(readiness: .ready)
        ReadyRing(readiness: .needsRetry)
    }
    .padding()
}
