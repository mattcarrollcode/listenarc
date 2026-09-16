import SwiftUI
import WidgetKit

private struct LauncherEntry: TimelineEntry {
    let date: Date
}

/// A launcher has no changing data and needs no background refreshes.
private struct LauncherProvider: TimelineProvider {
    func placeholder(in context: Context) -> LauncherEntry { LauncherEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (LauncherEntry) -> Void) {
        completion(LauncherEntry(date: .now))
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<LauncherEntry>) -> Void) {
        completion(Timeline(entries: [LauncherEntry(date: .now)], policy: .never))
    }
}

@main
struct ListenArcComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ListenArcWatchLauncher", provider: LauncherProvider()) { _ in
            LauncherView()
                .containerBackground(.clear, for: .widget)
                .accessibilityLabel("Open ListenArc")
        }
        .configurationDisplayName("ListenArc")
        .description("Open your podcasts on Apple Watch.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner,
                            .accessoryInline, .accessoryRectangular])
    }
}

private struct LauncherView: View {
    @Environment(\.widgetFamily) private var family

    private var mark: some View {
        // Foreground colors let the watch face apply its tint and rendering mode.
        ArcMark(line: .primary, hatch: .secondary, arc: .primary)
            .widgetAccentable()
    }

    var body: some View {
        switch family {
        case .accessoryInline:
            Label("ListenArc", systemImage: "headphones")
        case .accessoryCorner:
            mark
                .padding(4)
                .widgetLabel { Text("ListenArc") }
        case .accessoryRectangular:
            HStack(spacing: 8) {
                mark.frame(width: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("ListenArc").font(.headline)
                    Text("Open podcasts").font(.caption)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            }
        default:
            ZStack {
                AccessoryWidgetBackground()
                mark.padding(6)
            }
        }
    }
}

#Preview(as: .accessoryCircular) {
    ListenArcComplication()
} timeline: {
    LauncherEntry(date: .now)
}

#Preview(as: .accessoryRectangular) {
    ListenArcComplication()
} timeline: {
    LauncherEntry(date: .now)
}
