import SwiftUI
import SwiftData

/// Discovery results hosted by the search screen opened from Library.
/// Rows let listeners browse episodes independently of following a show.
struct PodcastSearchList: View {
    let query: String

    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @Query(filter: #Predicate<Podcast> { $0.isFollowed }) private var podcasts: [Podcast]
    @State private var results: [SearchResult] = []
    @State private var top: [SearchResult] = []
    @State private var busy = false
    @State private var adding: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var subscribed = Set<String>()
    /// Nothing has been searched yet, so "no results" would be a lie.
    @State private var hasSearched = false
    @State private var errorMessage: String?

    private var trimmed: String { query.trimmingCharacters(in: .whitespaces) }
    private var showingTop: Bool { trimmed.isEmpty }
    private var shown: [SearchResult] { showingTop ? top : results }

    var body: some View {
        List {
            if showingTop {
                if !top.isEmpty {
                    Section {
                        rows
                    } header: {
                        Text("Popular").eyebrow().textCase(nil)
                    }
                }
            } else if !shown.isEmpty {
                rows
            } else if hasSearched && !busy {
                ContentUnavailableView.search(text: trimmed)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .onChange(of: query) { _, newValue in scheduleSearch(newValue) }
        .onSubmit(of: .search) { runNow() }
        .overlay {
            if busy && shown.isEmpty { ProgressView() }
        }
        .task {
            subscribed = Set(podcasts.map(\.feedURL))
            // The list is torn down and rebuilt every time search is
            // dismissed and re-entered, so an uncached chart fetch would be a
            // network round trip per visit.
            await loadTop()
            // Search is entered with text already typed when the field is
            // reactivated, and `onChange` does not fire for that.
            scheduleSearch(query)
        }
        .onChange(of: podcasts.map(\.feedURL)) { _, feeds in
            subscribed = Set(feeds)
        }
        .alert("Search unavailable", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "Please try again.")
        }
    }

    private var rows: some View {
        ForEach(shown) { result in
            HStack(spacing: 12) {
                NavigationLink { PodcastBrowseView(result: result) } label: {
                    HStack(spacing: 12) {
                        Artwork(url: result.artworkURL, size: 56, corner: 12)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(result.title)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Palette.text)
                                .lineLimit(2)
                            Text(result.author)
                                .font(.caption)
                                .foregroundStyle(Palette.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 8)
                if subscribed.contains(result.feedURL) {
                    Label("Following", systemImage: "checkmark")
                        .labelStyle(.titleAndIcon)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.secondary)
                } else if adding == result.feedURL {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Follow") { Task { await subscribe(result) } }
                        .buttonStyle(.brandFilledSmall)
                        .accessibilityLabel("Follow \(result.title)")
                }
            }
            .padding(.vertical, 4)
            .listRowBackground(Color.clear)
        }
    }

    private func loadTop() async {
        guard top.isEmpty else { return }
        if let cached = Self.cachedTop {
            top = cached
            return
        }
        do {
            let loaded = try await PodcastSearch.top()
            Self.cachedTop = loaded
            top = loaded
        } catch {
            errorMessage = "Popular podcasts couldn't be loaded. \(error.localizedDescription)"
        }
    }

    /// The chart is the same for everyone and changes daily. Holding it for
    /// the life of the process keeps re-entering search instant.
    @MainActor private static var cachedTop: [SearchResult]?

    /// Type-ahead with a debounce. Cancelling the in-flight task on every
    /// keystroke keeps us from racing responses out of order — the last query
    /// typed is always the one whose results land.
    private func scheduleSearch(_ text: String) {
        searchTask?.cancel()
        let term = text.trimmingCharacters(in: .whitespaces)
        guard term.count >= 2 else {
            results = []
            hasSearched = false
            busy = false
            return
        }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await perform(term)
        }
    }

    private func runNow() {
        searchTask?.cancel()
        let term = trimmed
        guard !term.isEmpty else { return }
        searchTask = Task { await perform(term) }
    }

    private func perform(_ term: String) async {
        busy = true
        defer { busy = false }
        do {
            let found = try await PodcastSearch.search(term)
            guard !Task.isCancelled else { return }
            results = found
            hasSearched = true
        } catch {
            guard !Task.isCancelled else { return }
            results = []
            hasSearched = true
            errorMessage = "The search failed. \(error.localizedDescription)"
        }
    }

    private func subscribe(_ result: SearchResult) async {
        adding = result.feedURL
        defer { adding = nil }
        let parsed: ParsedFeed
        do {
            guard let fetched = try await FeedService.fetch(result.feedURL),
                  !fetched.items.isEmpty else {
                errorMessage = "This podcast feed has no playable episodes."
                return
            }
            parsed = fetched
        } catch {
            errorMessage = "The podcast couldn't be added. \(error.localizedDescription)"
            return
        }
        var feed = parsed
        if feed.title.isEmpty { feed.title = result.title }
        if feed.author.isEmpty { feed.author = result.author }
        do {
            try addPodcast(feed: result.feedURL, parsed: feed, context: context,
                           artworkFallback: result.artworkURL, app: app,
                           pipeline: pipeline)
        } catch {
            errorMessage = "The podcast couldn't be saved. \(error.localizedDescription)"
        }
    }
}
