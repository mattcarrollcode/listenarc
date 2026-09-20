import SwiftUI
import CoreImage.CIFilterBuiltins

struct LibrarySyncView: View {
    var initialPairingCode: String?
    @State private var sync = LibrarySyncCoordinator.shared
    @State private var invitation: LibraryPeer?
    @State private var code = ""
    @State private var changingMode = false
    @State private var selectedMode: LibrarySyncMode?
    @State private var reconnecting = false
    var body: some View {
        Form {
            Section {
                Picker("Sync using", selection: Binding(get: { sync.mode }, set: { selectedMode = $0 })) {
                    ForEach(LibrarySyncMode.allCases) { Text($0.title).tag($0) }
                }
                .disabled(changingMode)
                Toggle("Include downloads", isOn: $sync.includesDownloads)
                Toggle("Wi-Fi only", isOn: $sync.wifiOnly)
            } footer: {
                Text("Sync merges shows, episode progress, the queue, prepared transcripts, detected ads, chapters, corrections, and shared preferences. Downloads copy the exact prepared audio. Playback and ongoing work may delay applying received changes.")
            }
            Section("Status") {
                HStack { if sync.busy { ProgressView() }; Text(sync.status) }
                if let error = sync.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                LabeledContent("Pending changes", value: "\(sync.pendingChanges)")
                if sync.pendingBytes > 0 { LabeledContent("Files remaining", value: bytes(sync.pendingBytes)) }
                if sync.transferredBytes > 0 { LabeledContent("Transferred this pass", value: bytes(sync.transferredBytes)) }
                if let date = sync.lastMetadataSync { LabeledContent("Library last exchanged", value: date.formatted(date: .abbreviated, time: .shortened)) }
                if let date = sync.lastCompleteSync { LabeledContent("Local library caught up", value: date.formatted(date: .abbreviated, time: .shortened)) }
                if sync.mode != .off {
                    Button("Sync now") { sync.syncNow() }.disabled(sync.busy)
                    Button("Pause sync") { Task { await sync.pause() } }
                }
            }
            if sync.mode == .cloud {
                Section {
                    Text("Uses your private iCloud library on devices signed into the same Apple Account. No ListenArc account is needed. Downloads count toward iCloud storage.")
                    Text("iOS schedules background delivery. Opening ListenArc catches up immediately when an allowed network is available.")
                    Button("Reconnect iCloud") { reconnecting = true }
                }
            }
            if sync.mode == .nearby {
                Section("Pair a device") {
                    Button("Create pairing code") { invitation = sync.invite() }
                    if let invitation {
                        if let qr = qr(invitation.invitation) {
                            Image(uiImage: qr).interpolation(.none).resizable().scaledToFit().frame(maxWidth: 240).accessibilityLabel("Pairing code")
                        }
                        Text(invitation.invitation).font(.caption.monospaced()).textSelection(.enabled)
                        ShareLink("Share pairing code", item: invitation.invitation)
                        Text("This code grants access to the whole library. Share it only with your other device. It expires after 10 minutes and can pair one device.").font(.caption)
                    }
                    TextField("Paste the other device’s pairing code", text: $code, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Pair and merge libraries") { sync.join(code); code = "" }.disabled(code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section {
                    ForEach(sync.peers) { peer in
                        VStack(alignment: .leading) {
                            Text(peer.name)
                            if let date = peer.lastSync { Text("Last exchange \(date.formatted())").font(.caption).foregroundStyle(.secondary) }
                            Button("Remove device", role: .destructive) { sync.forget(peer.id); if invitation?.id == peer.id { invitation = nil } }
                        }
                    }
                    if sync.peers.isEmpty { Text("No paired devices") }
                } header: { Text("Trusted devices") } footer: {
                    Text("Keep ListenArc open on both devices, with Wi-Fi enabled and Local Network access allowed. Pairing is encrypted and needs no account or internet connection. Removing a device stops future transfers; its existing copy remains there.")
                }
            }
            if !sync.conflicts.isEmpty {
                Section {
                    ForEach(sync.conflicts) { conflict in
                        VStack(alignment: .leading) {
                            Text(conflict.title)
                            Menu("Choose version") {
                                ForEach(conflict.choices) { choice in Button(choice.title) { sync.resolve(conflict, choice: choice.id) } }
                            }
                        }
                    }
                } header: { Text("Concurrent changes") } footer: {
                    Text("Changes made while devices were apart are retained. A deterministic version is used until you choose; choosing a version shares that decision with every device.")
                }
            }
            Section {
                LabeledContent("Transfer cache", value: bytes(sync.cacheBytes))
                Button("Clear transfer cache", role: .destructive) { Task { await sync.clearCache() } }
                    .disabled(sync.mode != .off || sync.busy)
            } footer: {
                Text("Pause sync to clear cached chunks. Library data and playable downloads stay on this device. An unfinished transfer will need to download its missing chunks again.")
            }
            Section { NavigationLink("Transfer & backup") { LibraryTransferView() } }
        }
        .navigationTitle("Device sync")
        .task { if let initialPairingCode { code = initialPairingCode }; try? await sync.refreshStatus() }
        .confirmationDialog("Merge this library?", isPresented: Binding(get: { selectedMode != nil && selectedMode != .off }, set: { if !$0 { selectedMode = nil } })) {
            if let selectedMode {
                Button("Enable \(selectedMode.title)") {
                    self.selectedMode = nil; changingMode = true
                    Task { await sync.setMode(selectedMode); changingMode = false }
                }
            }
            Button("Cancel", role: .cancel) { selectedMode = nil }
        } message: {
            Text("iCloud merges with the current Apple Account’s ListenArc library. Nearby sync merges only after you pair a device. Changes and removals then travel in both directions. You can save an encrypted backup first in Transfer & backup.")
        }
        .onChange(of: selectedMode) { _, value in
            if value == .off { selectedMode = nil; Task { await sync.setMode(.off) } }
        }
        .confirmationDialog("Reconnect iCloud?", isPresented: $reconnecting) {
            Button("Reconnect and merge") { Task { await sync.reconnectCloud() } }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Checks the entire iCloud library again. If it was removed from iCloud, this uploads the library on this device again. Local data is kept.")
        }
    }
    private func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }
    private func qr(_ value: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator(); filter.message = Data(value.utf8)
        guard let output = filter.outputImage?.transformed(by: .init(scaleX: 8, y: 8)), let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}
