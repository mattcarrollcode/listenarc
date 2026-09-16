import SwiftUI

/// Output information and connection stay in the app; this never presents a
/// second player. watchOS owns device discovery and the connection prompt.
struct WatchAudioOutputView: View {
    @Environment(WatchPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Current output") {
                    Label(player.outputName, systemImage: "airplay.audio")
                        .font(.headline)
                    Button {
                        player.connectAudio()
                    } label: {
                        HStack {
                            Text("Connect audio")
                            if player.isConnectingOutput { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(player.isConnectingOutput || player.isStarting)
                }
                Section {
                    Text("To switch devices, press the side button, tap AirPlay in Control Center, then choose your headphones or Watch speaker.")
                        .font(.footnote)
                        .foregroundStyle(Palette.secondary)
                    if let notice = player.outputNotice {
                        Text(notice).font(.footnote).foregroundStyle(Palette.attention)
                    }
                }
            }
            .navigationTitle("AirPlay")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close audio output")
                }
            }
        }
        .onAppear { player.refreshOutput() }
        .onDisappear { player.cancelOutputRequest() }
    }
}
