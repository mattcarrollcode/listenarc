import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// The search tab: find a show to follow, see what's popular, or bring your
/// subscriptions from another app.
struct SearchView: View {
    @State private var query = ""

    var body: some View {
        NavigationStack {
            PodcastSearchList(query: query)
                .background(Palette.ground)
                .navigationTitle("Search")
                .searchable(text: $query, prompt: "Shows")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        OPMLImportButton(compact: true)
                    }
                }
        }
    }
}

/// Imports an OPML export from another podcast app, with progress and a
/// result that says what happened.
struct OPMLImportButton: View {
    var title = "Import from another app"
    var compact = false
    var onFinished: (() -> Void)?

    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @State private var showingImporter = false
    @State private var importing = false
    @State private var importedCount = 0
    @State private var importTotal = 0
    @State private var message = ""
    @State private var showingResult = false

    var body: some View {
        Button {
            showingImporter = true
        } label: {
            if importing {
                HStack(spacing: 8) {
                    ProgressView()
                    if !compact {
                        Text(importTotal > 0 ? "Importing \(importedCount) of \(importTotal)…"
                                             : "Reading file…")
                    }
                }
            } else if compact {
                Image(systemName: "square.and.arrow.down")
            } else {
                Label(title, systemImage: "square.and.arrow.down")
            }
        }
        .disabled(importing)
        .accessibilityLabel(importing ? "Importing subscriptions" : title)
        .fileImporter(
            isPresented: $showingImporter,
            // A file that reached the device before the app declared
            // `org.opml.opml` can still resolve as plain XML or public.data.
            allowedContentTypes: [.opml, .xml, .data]
        ) { result in
            importOPML(result)
        }
        .alert("Import subscriptions", isPresented: $showingResult) {
            Button("OK", role: .cancel) { onFinished?() }
        } message: {
            Text(message)
        }
    }

    private func importOPML(_ result: Result<URL, Error>) {
        let url: URL
        switch result {
        case .success(let picked):
            url = picked
        case .failure(let error):
            if (error as? CocoaError)?.code != .userCancelled {
                message = error.localizedDescription
                showingResult = true
            }
            return
        }
        importing = true
        importedCount = 0
        importTotal = 0
        Task { @MainActor in
            defer {
                importing = false
                importedCount = 0
                importTotal = 0
            }
            do {
                let summary = try await OPMLImport.run(
                    OPMLImport.read(url), context: context, app: app, pipeline: pipeline
                ) { completed, total in
                    importedCount = completed
                    importTotal = total
                }
                message = summary.message
            } catch {
                message = error.localizedDescription
            }
            showingResult = true
        }
    }
}
