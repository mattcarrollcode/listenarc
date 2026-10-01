import SwiftData
import SwiftUI
import UniformTypeIdentifiers

enum SearchScope: String, CaseIterable, Hashable {
    case library, directory

    var title: String {
        switch self {
        case .library: "Your shows"
        case .directory: "Find new shows"
        }
    }
}

/// Search, in a sheet over Home: your shows and episodes, or new shows to
/// follow from the directory.
struct SearchView: View {
    @State private var query = ""
    @State private var scope: SearchScope

    init(scope: SearchScope = .library) {
        _scope = State(initialValue: scope)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Search", selection: $scope) {
                    ForEach(SearchScope.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                switch scope {
                case .library: LibrarySearchResults(query: query)
                case .directory: PodcastSearchList(query: query)
                }
            }
            .background(Palette.ground)
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: scope == .library ? "Shows and episodes" : "New shows")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { OPMLImportButton(compact: true) }
            }
        }
    }
}

/// Followed shows and their episodes whose titles match.
private struct LibrarySearchResults: View {
    let query: String

    @Environment(\.modelContext) private var context
    @State private var shows: [Podcast] = []
    @State private var episodes: [Episode] = []

    private var trimmed: String { query.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        List {
            if trimmed.isEmpty {
                Text("Search the titles of your shows and their episodes.")
                    .font(.subheadline)
                    .foregroundStyle(Palette.secondary)
                    .listRowBackground(Color.clear)
            } else if shows.isEmpty && episodes.isEmpty {
                ContentUnavailableView.search(text: trimmed)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            }
            if !shows.isEmpty {
                Section {
                    ForEach(shows) { podcast in
                        NavigationLink { ShowDetailView(podcast: podcast) } label: {
                            HStack(spacing: 12) {
                                Artwork(url: podcast.artworkURL, size: 40, corner: 9)
                                Text(podcast.title).font(.body.weight(.semibold))
                                    .foregroundStyle(Palette.text)
                            }
                        }
                        .listRowBackground(Color.clear)
                    }
                } header: { Text("Shows").eyebrow() }
            }
            if !episodes.isEmpty {
                Section {
                    ForEach(episodes) { episode in
                        NavigationLink { EpisodeDetailView(episode: episode) } label: {
                            EpisodeRow(episode: episode, artworkSize: 40)
                        }
                        .listRowBackground(Color.clear)
                    }
                } header: { Text("Episodes").eyebrow() }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .task(id: trimmed) {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            search()
        }
    }

    private func search() {
        let text = trimmed
        guard !text.isEmpty else {
            shows = []
            episodes = []
            return
        }
        shows = (try? context.fetch(FetchDescriptor<Podcast>(predicate: #Predicate {
            $0.isFollowed && $0.title.localizedStandardContains(text)
        }, sortBy: [SortDescriptor(\Podcast.title)]))) ?? []
        var descriptor = FetchDescriptor<Episode>(predicate: #Predicate {
            $0.podcast?.isFollowed == true && $0.title.localizedStandardContains(text)
        }, sortBy: [SortDescriptor(\Episode.pubDate, order: .reverse)])
        descriptor.fetchLimit = 50
        episodes = (try? context.fetch(descriptor)) ?? []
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
