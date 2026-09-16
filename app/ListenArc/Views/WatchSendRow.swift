import SwiftUI

/// Send to Apple Watch: the audio and its ads, so the watch plays it offline
/// and skips the same ads. Shown only when a watch with the app is paired.
struct WatchSendRow: View {
    let episode: Episode

    private var sync: WatchSync { .shared }

    var body: some View {
        if sync.isAvailable && episode.addedToQueueAt != nil {
            // Transfer progress is not observable; a one-second tick keeps
            // the percentage current while this row is on screen.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let state = sync.state(for: episode)
                HStack(spacing: 14) {
                    Image(systemName: "applewatch")
                        .font(.title3)
                        .foregroundStyle(Palette.tint)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(state))
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Palette.text)
                        Text(detail(state))
                            .font(.footnote)
                            .foregroundStyle(Palette.secondary)
                    }
                    Spacer(minLength: 0)
                    switch state {
                    case .notSent, .failed:
                        Button(state == .failed ? "Retry" : "Send") { sync.request(episode) }
                            .buttonStyle(.brandFilledSmall)
                            .accessibilityLabel("Send to Apple Watch")
                    case .onWatch:
                        Button("Remove") { sync.remove(episode) }
                            .font(.footnote.weight(.semibold))
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove from Apple Watch")
                    case .waiting, .sending:
                        Button("Cancel") { sync.remove(episode) }
                            .buttonStyle(.borderless)
                    case .unavailable:
                        EmptyView()
                    }
                }
                .padding(16)
                .background(Palette.surface,
                            in: RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
                    .strokeBorder(Palette.rule.opacity(0.7)))
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func title(_ state: WatchSync.State) -> String {
        switch state {
        case .notSent, .unavailable: "Send to Apple Watch"
        case .waiting: "Sends to Apple Watch when ready"
        case .sending(let fraction) where fraction >= 1: "Waiting for Apple Watch"
        case .sending(let fraction): "Sending to Apple Watch · \(Int((fraction * 100).rounded()))%"
        case .onWatch: "On Apple Watch"
        case .failed: "Couldn’t send to Apple Watch"
        }
    }

    private func detail(_ state: WatchSync.State) -> String {
        let ads = episode.activeAdCount
        let adText = ads == 0 ? "no ads" : "its \(ads) ad\(ads == 1 ? "" : "s")"
        switch state {
        case .notSent, .unavailable:
            return episode.processing == .ready
                ? "Plays offline with \(adText) skipped"
                : "Prepares first, then sends"
        case .failed:
            return "Keep your watch nearby, then try again"
        case .waiting:
            return "Preparing on iPhone"
        case .sending:
            return "Keep your watch nearby and charging"
        case .onWatch:
            return ads == 0 ? "Plays offline" : "Skips \(adText) on the watch too"
        }
    }
}
