import SwiftData
import SwiftUI

/// Creates or edits a playlist: by rules (with a live preview of what it
/// holds) or by hand.
struct PlaylistEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @State private var draft: Playlist
    @State private var pinned: Bool
    @State private var preview: [Episode] = []
    @State private var previewCount = 0
    @State private var confirmingDelete = false
    private let isNew: Bool

    private var store: PlaylistStore { PlaylistStore.shared }

    init(playlist: Playlist? = nil) {
        isNew = playlist == nil
        let initial = playlist ?? .newRules()
        _draft = State(initialValue: initial)
        _pinned = State(initialValue: PlaylistStore.shared.pinnedID == initial.id)
    }

    var body: some View {
        NavigationStack {
            Form {
                if isNew {
                    Section {
                        Picker("Kind", selection: $draft.kind) {
                            Text("By rules").tag(Playlist.Kind.rules)
                            Text("By hand").tag(Playlist.Kind.manual)
                        }
                        .pickerStyle(.segmented)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    } footer: {
                        Text(draft.kind == .rules
                             ? "Fills itself from the shows and filters you choose."
                             : "You add episodes (long-press any episode › Add to Playlist) and set the order.")
                    }
                    if draft.kind == .rules { templates }
                }
                Section {
                    TextField("Name", text: $draft.name)
                        .font(.brandTitle(18))
                }
                if draft.kind == .rules { ruleSections }
                behaviorSections
                if draft.kind == .rules { previewSection }
                if !isNew && !draft.isBuiltIn {
                    Section {
                        Button("Delete playlist", role: .destructive) { confirmingDelete = true }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Palette.ground)
            .navigationTitle(isNew ? "New playlist" : draft.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isNew ? "Create" : "Done") { save() }
                        .disabled(draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .task(id: draft.rules) {
                guard draft.kind == .rules else { return }
                let all = PlaylistContents.episodes(draft, in: context)
                previewCount = all.count
                preview = Array(all.prefix(5))
            }
            .confirmationDialog("Delete \(draft.name)?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    store.delete(draft.id)
                    dismiss()
                }
            }
        }
    }

    @ViewBuilder private var ruleSections: some View {
        Section("Include") {
            Picker("Episodes", selection: $draft.rules.include) {
                ForEach(Playlist.Include.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            NavigationLink {
                ShowPicker(title: "From", selection: $draft.rules.shows, allowsAll: true)
            } label: {
                LabeledContent("From", value: draft.rules.shows.isEmpty
                               ? "All shows" : "\(draft.rules.shows.count) shows")
            }
            Picker("Released", selection: $draft.rules.releasedWithinDays) {
                Text("Any time").tag(Int?.none)
                ForEach([1, 2, 7, 30, 90], id: \.self) { days in
                    Text(days == 1 ? "Last day" : "Last \(days) days").tag(Int?.some(days))
                }
            }
            Picker("Shorter than", selection: $draft.rules.maximumMinutes) {
                Text("Any length").tag(Int?.none)
                ForEach([15, 30, 45, 60], id: \.self) { Text("\($0) min").tag(Int?.some($0)) }
            }
            Picker("Longer than", selection: $draft.rules.minimumMinutes) {
                Text("Any length").tag(Int?.none)
                ForEach([15, 30, 45, 60], id: \.self) { Text("\($0) min").tag(Int?.some($0)) }
            }
            Toggle("Downloaded only", isOn: $draft.rules.downloadedOnly)
        }
        Section {
            NavigationLink {
                ShowPicker(title: "Priority shows", selection: $draft.rules.priorityShows, allowsAll: false)
            } label: {
                LabeledContent("Priority shows", value: draft.rules.priorityShows.isEmpty
                               ? "None" : "\(draft.rules.priorityShows.count)")
            }
        } footer: {
            Text("Episodes from priority shows always sit at the top.")
        }
        Section("Order") {
            Picker("Order", selection: $draft.rules.order) {
                ForEach(Playlist.Order.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }

    @ViewBuilder private var behaviorSections: some View {
        Section {
            Picker("After an episode", selection: $draft.continuesAfterEpisode) {
                Text("Play the next one").tag(true)
                Text("Stop").tag(false)
            }
            Stepper(value: $draft.prepareAhead, in: 0...10) {
                LabeledContent("Prepare ahead", value: draft.prepareAhead == 0 ? "Off" : "Top \(draft.prepareAhead)")
            }
        } header: {
            Text("Playback")
        } footer: {
            Text("Prepared means downloaded, transcribed and with its ads found, before you press play.")
        }
        Section {
            Toggle("Pin to Home", isOn: $pinned)
        } footer: {
            if let current = store.pinned, current.id != draft.id {
                Text("One playlist is pinned at a time. Pinning this one replaces \(current.name).")
            }
        }
        Section {
            Toggle("In CarPlay", isOn: $draft.inCarPlay)
            Picker("On Apple Watch", selection: $draft.watchCount) {
                Text("Off").tag(0)
                ForEach([1, 2, 3, 5], id: \.self) { Text("First \($0)").tag($0) }
            }
        } header: {
            Text("Devices")
        } footer: {
            Text("Episodes kept on Apple Watch are prepared first, then sent with their ads, like a Queue episode you send.")
        }
    }

    @ViewBuilder private var previewSection: some View {
        Section {
            if preview.isEmpty {
                Text("No episodes match yet.").foregroundStyle(Palette.secondary)
            }
            ForEach(preview, id: \.persistentModelID) { EpisodeRow(episode: $0, artworkSize: 36) }
        } header: {
            Text("Preview · \(previewCount) episode\(previewCount == 1 ? "" : "s")")
        }
    }

    private var templates: some View {
        Section("Start from") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(PlaylistTemplate.allCases) { template in
                        Button {
                            let made = template.playlist()
                            draft.name = made.name
                            draft.rules = made.rules
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(template.title).font(.footnote.weight(.semibold))
                                    .foregroundStyle(Palette.text)
                                Text(template.subtitle).font(.caption2)
                                    .foregroundStyle(Palette.secondary)
                            }
                            .padding(10)
                            .frame(width: 130, alignment: .leading)
                            .background(Palette.field, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        }
    }

    private func save() {
        draft.name = draft.name.trimmingCharacters(in: .whitespaces)
        store.save(draft)
        if pinned { store.setPinned(draft.id) }
        else if store.pinnedID == draft.id { store.setPinned(nil) }
        dismiss()
    }
}

/// Chooses followed shows by feed URL.
private struct ShowPicker: View {
    let title: String
    @Binding var selection: [String]
    let allowsAll: Bool

    @Query(filter: #Predicate<Podcast> { $0.isFollowed }, sort: \Podcast.title) private var podcasts: [Podcast]

    var body: some View {
        List {
            if allowsAll {
                Button {
                    selection = []
                } label: {
                    HStack {
                        Text("All shows").foregroundStyle(Palette.text)
                        Spacer()
                        if selection.isEmpty { Image(systemName: "checkmark").foregroundStyle(Palette.tint) }
                    }
                }
            }
            ForEach(podcasts) { podcast in
                Button {
                    if let index = selection.firstIndex(of: podcast.feedURL) {
                        selection.remove(at: index)
                    } else {
                        selection.append(podcast.feedURL)
                    }
                } label: {
                    HStack(spacing: 12) {
                        Artwork(url: podcast.artworkURL, size: 32, corner: 7)
                        Text(podcast.title).foregroundStyle(Palette.text).lineLimit(1)
                        Spacer()
                        if selection.contains(podcast.feedURL) {
                            Image(systemName: "checkmark").foregroundStyle(Palette.tint)
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
