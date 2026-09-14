import SwiftUI
import SwiftData
import UIKit

struct DiagnosticSettingsSection: View {
    @Environment(\.modelContext) private var context
    @State private var enabled = DiagnosticRecorder.shared.isEnabled
    @State private var status = DiagnosticStatus()
    @State private var consent = false
    @State private var deleting = false
    @State private var marker = false
    @State private var note = ""
    @State private var preview = false
    @State private var exportAfterPreviewDismisses = false
    @State private var training = true
    @State private var existing = false
    @State private var hours = 0
    @State private var exporting = false
    @State private var progress = 0.0
    @State private var cancellation: DiagnosticCancellation?
    @State private var archive: DiagnosticArchive?
    @State private var message: String?
    @State private var existingAnnotationCount = 0

    var body: some View {
        Section {
            Toggle("Enable diagnostic logging", isOn: Binding(
                get: { enabled }, set: { value in
                    if value { consent = true }
                    else { setEnabled(false) }
                }))
            LabeledContent("Capture", value: enabled ? "On" : "Off")
            LabeledContent("Retained", value: ByteCountFormatter.string(fromByteCount: Int64(status.bytes), countStyle: .file) + " / 25 MB")
            if let first = status.first, let last = status.last {
                Text("\(first.formatted()) – \(last.formatted())").font(.caption)
            }
            if status.dropped > 0 { Text("\(status.dropped) events were dropped").foregroundStyle(Palette.attention) }
            if let warning = status.warning { Text(warning).font(.caption).foregroundStyle(Palette.attention) }
            Button("Mark a problem…") { note = ""; marker = true }.disabled(!enabled)
            Button("Export diagnostic logs…") { preview = true }.disabled(exporting)
            if exporting {
                ProgressView(value: progress)
                Button("Cancel export") { cancellation?.cancel() }
            }
            Button("Delete diagnostic data…", role: .destructive) { deleting = true }.disabled(exporting)
        } header: {
            Text("Diagnostic logging")
        } footer: {
            Text("Off by default. When enabled, records app activity and ad corrections with nearby transcript excerpts locally. Nothing is uploaded. Turning it off stops collection but keeps existing logs. Export and share only if you choose to; shared copies cannot be recalled.")
        }
        .task { refresh() }
        .confirmationDialog("Enable local diagnostic logging?", isPresented: $consent, titleVisibility: .visible) {
            Button("Enable logging") { setEnabled(true) }
        } message: {
            Text("May add overhead while on. Captures up to 25 MB / seven days, including ad corrections and nearby podcast text. Nothing leaves this app unless you explicitly export and choose Save or Share.")
        }
        .confirmationDialog("Delete diagnostic data?", isPresented: $deleting, titleVisibility: .visible) {
            Button("Disable and delete", role: .destructive) {
                do {
                    try DiagnosticRecorder.shared.deleteAll(); enabled = false
                    DiagnosticContext.updateObservers(); refresh()
                }
                catch { message = error.localizedDescription }
            }
        } message: { Text("Deletes app-owned logs and export staging, not your annotations, episodes, or already-shared copies.") }
        .alert("Mark a problem", isPresented: $marker) {
            TextField("Optional note (do not include secrets)", text: $note)
            Button("Record marker") {
                DiagnosticContext.snapshot(reason: "problem_marker")
                Diagnostics.emit("user.problem_marker", fields: ["note": String(note.prefix(512))])
                refresh()
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $preview, onDismiss: {
            if exportAfterPreviewDismisses {
                exportAfterPreviewDismisses = false
                export()
            }
        }) {
            NavigationStack {
                Form {
                    Picker("Time range", selection: $hours) {
                        Text("All retained").tag(0)
                        Text("Last hour").tag(1)
                        Text("Last 24 hours").tag(24)
                    }
                    Toggle("Include annotations and transcript excerpts", isOn: $training)
                    LabeledContent("Captured actions (all retained)", value: "\(status.trainingRecords)")
                    LabeledContent("Existing annotations (legacy)", value: "\(existingAnnotationCount)")
                    Toggle("Include existing saved annotations", isOn: $existing).disabled(!training)
                    Text("The archive contains sanitized diagnostic events, build/context metadata, and—if selected—manual labels and nearby transcript text. Existing saved annotations are marked legacy snapshots, not recorded action history. Approximate retained size: \(ByteCountFormatter.string(fromByteCount: Int64(status.bytes), countStyle: .file)).")
                    Text("Preparing the archive sends nothing. Review it before choosing a destination. Cloud Files locations and share extensions are controlled by your chosen provider.")
                    Button("Prepare local archive") {
                        exportAfterPreviewDismisses = true
                        preview = false
                    }
                }.navigationTitle("Export contents")
                    .task { existingAnnotationCount = (try? context.fetchCount(FetchDescriptor<Annotation>())) ?? 0 }
                    .toolbar { Button("Cancel") { preview = false } }
            }
        }
        .sheet(item: $archive, onDismiss: { DiagnosticRecorder.shared.releaseExport(); archive = nil }) { item in
            DiagnosticShare(url: item.url) { archive = nil }
        }
        .alert("Diagnostics", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
    }

    private func setEnabled(_ value: Bool) {
        DiagnosticRecorder.shared.setEnabled(value)
        DiagnosticContext.updateObservers()
        enabled = value
        if value { DiagnosticContext.snapshot(reason: "enabled") }
        refresh()
    }

    private func refresh() { status = DiagnosticRecorder.shared.status() }

    private func export() {
        archive = nil
        let token = DiagnosticCancellation(); cancellation = token
        exporting = true; progress = 0
        let since = hours == 0 ? nil : Date().addingTimeInterval(-Double(hours) * 3_600)
        let include = training
        var legacy: [DiagnosticTrainingRecord] = []
        if include && existing {
            DiagnosticRecorder.shared.prepareReferencesForExport()
            var request = FetchDescriptor<Annotation>()
            request.fetchLimit = 1_001
            do {
                let annotations = try context.fetch(request)
                guard annotations.count <= 1_000 else { throw DiagnosticExportError.oversized }
                legacy = annotations.compactMap { annotation in
                    guard let episode = annotation.episode else { return nil }
                    return DiagnosticTraining.snapshot(episode: episode, subject: annotation.diagnosticID,
                        action: "legacy_snapshot", start: annotation.start, end: annotation.end, review: "needs_review")
                }
            } catch { message = error.localizedDescription; exporting = false; return }
        }
        DiagnosticContext.snapshot(reason: "export_time")
        let exportContext = DiagnosticContext.exportSnapshot()
        let records = legacy
        Task {
            let worker = Task.detached(priority: .utility) {
                try DiagnosticRecorder.shared.export(since: since, training: include, legacy: records,
                    exportContext: exportContext, cancellation: token)
            }
            let monitor = Task { @MainActor in
                while !Task.isCancelled {
                    progress = token.progress
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            defer { monitor.cancel(); exporting = false; cancellation = nil; refresh() }
            do {
                let url = try await worker.value
                archive = DiagnosticArchive(url: url)
            } catch { archive = nil; message = error.localizedDescription }
        }
    }
}

private struct DiagnosticArchive: Identifiable { let id = UUID(); let url: URL }

private struct DiagnosticShare: UIViewControllerRepresentable {
    let url: URL
    let completed: () -> Void
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, didComplete, _, error in
            Diagnostics.emit("export.share_ui", outcome: didComplete ? "succeeded" : "canceled", error: error)
            // The extension has finished with this app-owned staging file.
            DiagnosticRecorder.shared.releaseExport()
            completed()
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
