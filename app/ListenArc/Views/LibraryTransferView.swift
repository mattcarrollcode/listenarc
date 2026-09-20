import SwiftUI
import SwiftData
import UniformTypeIdentifiers

extension UTType {
    static let listenArcBackup = UTType(exportedAs: "app.listenarc.backup", conformingTo: .data)
}

struct LibraryTransferView: View {
    @Environment(\.modelContext) private var context
    @Environment(PlayerService.self) private var player
    @Environment(Pipeline.self) private var pipeline
    @Environment(AppModel.self) private var app
    @State private var transfer = LibraryTransferController()
    @State private var pickingFile = false
    @State private var savedBackups: [LibraryTransferStore.SavedBackup] = []
    var sourceURL: URL?

    var body: some View {
        Form {
            Section {
                Button("Create full backup") { transfer.export(context: context, player: player) }
                    .disabled(transfer.busy)
                if let url = transfer.exportURL {
                    ShareLink("Save or share backup", item: url)
                }
            } header: { Text("Back up everything") } footer: {
                Text("Includes shows, episodes, exact downloads, transcripts, ads, corrections, chapters, preparation requests, queue, playback progress, and settings. Save to Files, iCloud Drive, an external drive, or send with AirDrop.")
            }
            Section {
                TextField("Recovery key", text: $transfer.recoveryKey, axis: .vertical)
                    .font(.system(.footnote, design: .monospaced))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .privacySensitive().disabled(transfer.busy || transfer.preview != nil || transfer.exportURL != nil)
                if !transfer.recoveryKey.isEmpty {
                    Button("Copy recovery key") { UIPasteboard.general.setItems([[UIPasteboard.typeAutomatic: transfer.recoveryKey]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(300)]) }
                }
            } header: { Text("Recovery key") } footer: {
                Text("Keep this key separately in a password manager. The encrypted backup cannot be opened without it. Creating another backup generates a new key.")
            }
            Section {
                Button("Choose backup to import") { pickingFile = true }.disabled(transfer.busy)
                if let file = transfer.sourceURL {
                    Text(file.lastPathComponent).font(.footnote)
                    Button("Verify backup") { transfer.inspect(context: context) }
                        .disabled(transfer.busy || transfer.recoveryKey.isEmpty)
                }
                if let preview = transfer.preview {
                    LabeledContent("Shows", value: "\(preview.manifest.podcasts.count)")
                    LabeledContent("Episodes", value: "\(preview.manifest.episodes.count)")
                    LabeledContent("Downloads", value: ByteCountFormatter.string(fromByteCount: preview.manifest.audioBytes, countStyle: .file))
                    LabeledContent("Existing episodes", value: "\(transfer.conflictCount)")
                    Picker("When an episode already exists", selection: $transfer.policy) {
                        ForEach(LibraryTransferStore.ConflictPolicy.allCases) { policy in Text(policy.title).tag(policy) }
                    }
                    Toggle("Restore settings and listening statistics", isOn: $transfer.restorePreferences)
                    Button("Import verified library") { transfer.apply(context: context, player: player, pipeline: pipeline, app: app) }
                        .disabled(transfer.busy)
                    Text("Other episodes on this device are kept. Before importing, ListenArc saves a recovery copy and pauses playback and preparation.").font(.footnote)
                    if !preview.manifest.watchReconciled {
                        Text("Watch changes that had not reached the source phone are not included.").font(.footnote)
                    }
                }
            } header: { Text("Move or merge a library") }
            if transfer.busy {
                Section {
                    ProgressView(transfer.status)
                    if transfer.bytes > 0 { Text(ByteCountFormatter.string(fromByteCount: transfer.bytes, countStyle: .file)) }
                    Button("Cancel", role: .cancel) { transfer.cancel() }
                }
            }
            if let message = transfer.message { Section { Text(message) } }
            if let error = transfer.error { Section { Text(error).foregroundStyle(Palette.problem) } }
            if let recovery = transfer.recoveryURL {
                Section("Before-import recovery copy") {
                    ShareLink("Save recovery copy", item: recovery)
                    Text("Uses the recovery key from the backup you imported.").font(.footnote)
                }
            }
            Section {
                LabeledContent("Saved copies", value: ByteCountFormatter.string(fromByteCount: transfer.storageUsage.backupBytes, countStyle: .file))
                LabeledContent("Unfinished transfers", value: ByteCountFormatter.string(fromByteCount: transfer.storageUsage.temporaryBytes, countStyle: .file))
                Button("Remove unfinished transfer data", role: .destructive) { transfer.clearTemporaryStorage() }
                    .disabled(transfer.busy || transfer.storageUsage.temporarySessions == 0)
            } header: { Text("Backup storage") } footer: {
                Text("Removing unfinished data cancels a verified import preview. You can verify its backup again later. Saved backups and recovery copies are kept until you delete them below.")
            }
            if !savedBackups.isEmpty {
                Section {
                    ForEach(savedBackups) { backup in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(backup.isRecovery ? "Before-import recovery" : "Full backup")
                            Text(backup.createdAt.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                            Text(ByteCountFormatter.string(fromByteCount: backup.bytes, countStyle: .file)).font(.caption)
                            ShareLink("Save or share", item: backup.url)
                            Button("Open for restore") {
                                transfer.sourceURL = backup.url
                                transfer.preview = nil
                                transfer.exportURL = nil
                                transfer.recoveryURL = nil
                                transfer.recoveryKey = ""
                            }
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets {
                            let url = savedBackups[index].url
                            do {
                                try FileManager.default.removeItem(at: url.deletingLastPathComponent())
                                if transfer.exportURL == url { transfer.exportURL = nil }
                                if transfer.recoveryURL == url { transfer.recoveryURL = nil }
                            } catch { transfer.error = error.localizedDescription }
                        }
                        savedBackups = LibraryTransferStore.savedBackups()
                        Task { await transfer.refreshStorage() }
                    }
                } header: { Text("Saved on this phone") } footer: {
                    Text("Keep a copy outside this phone for recovery if it is lost. Each file needs its original recovery key. Swipe a saved copy to delete it.")
                }
                .disabled(transfer.busy)
            }
        }
        .navigationTitle("Transfer & backup")
        .navigationBarTitleDisplayMode(.inline)
        .interactiveDismissDisabled(transfer.busy)
        .onDisappear { if transfer.busy { transfer.cancel() } }
        .task {
            if let sourceURL { transfer.sourceURL = sourceURL }
            savedBackups = LibraryTransferStore.savedBackups()
            await transfer.refreshStorage()
        }
        .onChange(of: transfer.busy) { _, busy in
            if !busy { Task { await transfer.refreshStorage() } }
        }
        .onChange(of: transfer.exportURL) { _, _ in savedBackups = LibraryTransferStore.savedBackups() }
        .onChange(of: transfer.recoveryURL) { _, _ in savedBackups = LibraryTransferStore.savedBackups() }
        .fileImporter(isPresented: $pickingFile, allowedContentTypes: [.listenArcBackup, .data]) { result in
            switch result {
            case .success(let url):
                transfer.sourceURL = url; transfer.preview = nil
                transfer.exportURL = nil; transfer.recoveryURL = nil; transfer.recoveryKey = ""
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { transfer.error = error.localizedDescription }
            }
        }
    }
}
