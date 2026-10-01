import SwiftUI
import WidgetKit

@main
struct ListenArcWidgets: WidgetBundle {
    var body: some Widget {
        UpNextWidget()
        UpNextLockScreenWidget()
    }
}

struct UpNextEntry: TimelineEntry {
    let date: Date
    let snapshot: UpNextSnapshot
}

/// Reads what the app last wrote. The app reloads the widgets whenever the
/// queue's state changes; the hourly policy is only a fallback.
struct UpNextProvider: TimelineProvider {
    private static let empty = UpNextSnapshot(items: [], readyCount: 0, total: 0,
                                              adsToSkip: 0, updated: .now)

    func placeholder(in context: Context) -> UpNextEntry {
        UpNextEntry(date: .now, snapshot: .placeholder)
    }

    func getSnapshot(in context: Context, completion: @escaping (UpNextEntry) -> Void) {
        let snapshot = context.isPreview ? .placeholder : (UpNextSnapshot.load() ?? Self.empty)
        completion(UpNextEntry(date: .now, snapshot: snapshot))
    }

    func getTimeline(in context: Context,
                     completion: @escaping (Timeline<UpNextEntry>) -> Void) {
        let entry = UpNextEntry(date: .now, snapshot: UpNextSnapshot.load() ?? Self.empty)
        completion(Timeline(entries: [entry], policy: .after(.now.addingTimeInterval(3_600))))
    }
}

private let playNextURL = URL(string: "listenarc://up-next/play")

struct UpNextWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "UpNext", provider: UpNextProvider()) { entry in
            UpNextHomeView(snapshot: entry.snapshot)
                .containerBackground(Palette.ground, for: .widget)
                .widgetURL(playNextURL)
        }
        .configurationDisplayName("Queue")
        .description("The next episode, and how much of the Queue is ready.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct UpNextLockScreenWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "UpNextLockScreen", provider: UpNextProvider()) { entry in
            UpNextAccessoryView(snapshot: entry.snapshot)
                .containerBackground(.clear, for: .widget)
                .widgetURL(playNextURL)
        }
        .configurationDisplayName("Queue")
        .description("How much of the Queue is ready, and the ads it will skip.")
        .supportedFamilies([.accessoryRectangular, .accessoryCircular, .accessoryInline])
    }
}

private struct UpNextHomeView: View {
    let snapshot: UpNextSnapshot
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let next = snapshot.items.first {
            if family == .systemMedium {
                HStack(alignment: .top, spacing: 16) {
                    nextEpisode(next)
                    later
                }
            } else {
                nextEpisode(next)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                mark
                Spacer(minLength: 0)
                Text("Nothing up next")
                    .font(.custom(BrandFont.title, size: 15))
                    .foregroundStyle(Palette.text)
                Text("Add episodes in ListenArc")
                    .font(.caption2)
                    .foregroundStyle(Palette.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        }
    }

    private var mark: some View {
        ArcMark(line: Palette.secondary, hatch: Palette.hatch, arc: Palette.ringDone)
            .frame(width: 34)
    }

    private func nextEpisode(_ next: UpNextSnapshot.Item) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center) {
                mark
                Spacer(minLength: 0)
                Circle()
                    .fill(next.ready ? Palette.ringDone : Palette.hatch)
                    .frame(width: 9, height: 9)
                    .accessibilityLabel(next.ready ? "Ready" : "Preparing")
            }
            Spacer(minLength: 0)
            Text(next.show.uppercased())
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(Palette.secondary)
                .lineLimit(1)
            Text(next.title)
                .font(.custom(BrandFont.title, size: 15))
                .foregroundStyle(Palette.text)
                .lineLimit(3)
            Text(snapshot.summary)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(Palette.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var later: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("LATER")
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.5)
                .foregroundStyle(Palette.secondary)
            let rest = Array(snapshot.items.dropFirst().prefix(2))
            if rest.isEmpty {
                Text("Only this one")
                    .font(.caption)
                    .foregroundStyle(Palette.secondary)
            }
            ForEach(rest.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 2) {
                    Text(rest[index].title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Palette.text)
                        .lineLimit(2)
                    Text(rest[index].ready
                         ? "\(rest[index].minutesLeft) min · \(rest[index].adCount) ads"
                         : "\(rest[index].minutesLeft) min · preparing")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Palette.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct UpNextAccessoryView: View {
    let snapshot: UpNextSnapshot
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular:
            Gauge(value: Double(snapshot.readyCount), in: 0...Double(max(snapshot.total, 1))) {
                Text("Ready")
            } currentValueLabel: {
                Text("\(snapshot.readyCount)")
            }
            .gaugeStyle(.accessoryCircularCapacity)
        case .accessoryInline:
            Text(snapshot.summary)
        default:
            VStack(alignment: .leading, spacing: 1) {
                Text("UP NEXT")
                    .font(.system(size: 11, weight: .semibold))
                    .widgetAccentable()
                Text(snapshot.items.first?.title ?? "Nothing up next")
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(snapshot.summary)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
