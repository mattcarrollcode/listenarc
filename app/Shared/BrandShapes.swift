import SwiftUI

/// Diagonal hatching: how ads are drawn everywhere. An ad is a passage struck
/// from the show, not an error.
struct Hatch: View {
    var color: Color = Palette.hatch
    var spacing: CGFloat = 6
    var lineWidth: CGFloat = 2

    var body: some View {
        Canvas { context, size in
            var path = Path()
            var x = -size.height
            while x < size.width {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                x += spacing
            }
            context.stroke(path, with: .color(color), lineWidth: lineWidth)
        }
        .accessibilityHidden(true)
    }
}

/// The ListenArc mark: a baseline, a hatched ad block, and the arc that
/// takes off before the block and lands after it. Drawn from the same
/// geometry as the icon masters in brand/identity.
struct ArcMark: View {
    var line: Color = Palette.secondary
    var hatch: Color = Palette.hatch
    var arc: Color = Palette.ringDone

    /// The mark's canvas, in icon units.
    static let aspectRatio: CGFloat = 672 / 236

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width / 672, size.height / 236)
            let origin = CGPoint(x: (size.width - 672 * scale) / 2,
                                 y: (size.height - 236 * scale) / 2)
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: origin.x + x * scale, y: origin.y + y * scale)
            }
            let baseline: CGFloat = 204

            var stubs = Path()
            stubs.move(to: point(20, baseline))
            stubs.addLine(to: point(156, baseline))
            stubs.move(to: point(516, baseline))
            stubs.addLine(to: point(652, baseline))
            context.stroke(stubs, with: .color(line),
                           style: StrokeStyle(lineWidth: 28 * scale, lineCap: .round))

            let block = Path(roundedRect: CGRect(origin: point(214, 162),
                                                 size: CGSize(width: 244 * scale,
                                                              height: 56 * scale)),
                             cornerRadius: 12 * scale)
            context.fill(block, with: .color(hatch.opacity(0.25)))
            context.drawLayer { layer in
                layer.clip(to: block)
                var stripes = Path()
                var x: CGFloat = 158
                while x < 470 {
                    stripes.move(to: point(x, 218))
                    stripes.addLine(to: point(x + 56, 162))
                    x += 26
                }
                layer.stroke(stripes, with: .color(hatch), lineWidth: 10 * scale)
            }

            var arcPath = Path()
            arcPath.addArc(center: point(336, baseline), radius: 180 * scale,
                           startAngle: .degrees(180), endAngle: .degrees(0),
                           clockwise: false)
            context.stroke(arcPath, with: .color(arc),
                           style: StrokeStyle(lineWidth: 60 * scale, lineCap: .round))
        }
        .aspectRatio(Self.aspectRatio, contentMode: .fit)
        .accessibilityHidden(true)
    }
}

/// A playhead traveling a line, over an ad along an arc, and on: the skip,
/// drawn as a path that can be trimmed by progress.
struct SkipPath: Shape {
    /// Where the arc takes off and lands, as fractions of the width.
    var takeoff: CGFloat = 0.4
    var landing: CGFloat = 0.6
    var baselineFraction: CGFloat = 0.78

    func path(in rect: CGRect) -> Path {
        let baseline = rect.minY + rect.height * baselineFraction
        let start = rect.minX + rect.width * takeoff
        let end = rect.minX + rect.width * landing
        let radius = (end - start) / 2
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: baseline))
        path.addLine(to: CGPoint(x: start, y: baseline))
        path.addArc(center: CGPoint(x: start + radius, y: baseline), radius: radius,
                    startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        path.addLine(to: CGPoint(x: rect.maxX, y: baseline))
        return path
    }
}

/// The skip, animated once: the playhead runs the line, hops the hatched ad,
/// and lands. Still when Reduce Motion is on.
struct SkipDemo: View {
    var lineColor: Color = Palette.hatch
    var travelColor: Color = Palette.ringDone
    @State private var progress: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            let rect = CGRect(origin: .zero, size: geometry.size)
            let path = SkipPath().path(in: rect)
            let baseline = rect.height * 0.78
            let blockWidth = rect.width * 0.14
            ZStack(alignment: .topLeading) {
                Path { track in
                    track.move(to: CGPoint(x: 0, y: baseline))
                    track.addLine(to: CGPoint(x: rect.width, y: baseline))
                }
                .stroke(lineColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                Hatch(color: lineColor, spacing: 7, lineWidth: 2.5)
                    .frame(width: blockWidth, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .position(x: rect.width * 0.5, y: baseline - 5)
                SkipPath()
                    .trim(from: 0, to: progress)
                    .stroke(travelColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                Circle()
                    .fill(travelColor)
                    .frame(width: 16, height: 16)
                    .position(path.trimmedPath(from: 0, to: max(0.001, progress)).currentPoint
                              ?? CGPoint(x: 0, y: baseline))
            }
        }
        .onAppear {
            if reduceMotion {
                progress = 0.85
            } else {
                withAnimation(.easeInOut(duration: 2.4).delay(0.3)) { progress = 0.85 }
            }
        }
        .accessibilityElement()
        .accessibilityLabel("The playhead skips over an ad")
    }
}
