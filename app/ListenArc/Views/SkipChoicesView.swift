import AdDetectionCore
import SwiftUI

extension SkipTypes {
    /// "Intros": a type's name in a list of choices.
    static func pluralName(_ raw: Int) -> String {
        switch raw {
        case 0: "Teasers"
        case 1: "Intros"
        case 3: "Promos"
        case 4: "Housekeeping"
        case 5: "Outros"
        default: "Ads"
        }
    }

    /// One line on what the model calls each type.
    static func explanation(_ raw: Int) -> String {
        switch raw {
        case 0: "Clips from later in the episode, played before it starts."
        case 1: "The opening, before the conversation gets going."
        case 3: "Plugs for other shows, memberships and merch."
        case 4: "Schedule changes, corrections and other show business."
        case 5: "Sign-offs and credits at the end."
        default: "Sponsor reads and ad breaks."
        }
    }
}

/// A toggle per skippable type, in `SkipTypes.choices` order.
struct SkipChoiceRows: View {
    let types: SkipTypes
    var disabled = false
    let set: (SkipTypes) -> Void

    var body: some View {
        ForEach(SkipTypes.choices, id: \.raw) { choice in
            Toggle(isOn: Binding(
                get: { types.contains(choice.type) },
                set: { on in
                    var next = types
                    if on { next.insert(choice.type) } else { next.remove(choice.type) }
                    set(next)
                })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SkipTypes.pluralName(choice.raw))
                    Text(SkipTypes.explanation(choice.raw))
                        .font(.footnote)
                        .foregroundStyle(Palette.secondary)
                }
            }
            .disabled(disabled)
        }
    }
}

/// "Skip in this episode…": the show's choices, or this episode's own.
struct EpisodeSkipSheet: View {
    let episode: Episode
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Environment(Pipeline.self) private var pipeline
    @Environment(PlayerService.self) private var player

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Use the show's choices", isOn: Binding(
                        get: { !episode.hasOwnSkipTypes },
                        set: { follows in save(follows ? nil : episode.skipTypes) }))
                } footer: {
                    if let title = episode.podcast?.title {
                        Text("Change them for every episode in \(title)'s settings.")
                    }
                }
                Section {
                    SkipChoiceRows(types: episode.skipTypes, disabled: !episode.hasOwnSkipTypes) { save($0) }
                } header: {
                    Text("Skip in this episode")
                } footer: {
                    if !player.skipAdsEnabled {
                        Text("Skip ads is off in Settings, so ads play everywhere.")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Palette.ground)
            .navigationTitle("Skip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .tint(Palette.tint)
        .presentationDetents([.medium, .large])
    }

    private func save(_ types: SkipTypes?) {
        let previous = (episode.skipTypesRaw, episode.skipsAds)
        episode.setSkipTypes(types)
        Diagnostics.emit("settings.episode_skip", episode: episode.episodeID,
                         fields: ["types": types.map { "\($0.rawValue)" } ?? "show"])
        if Persistence.save(context, operation: "Skip types for episode", pipeline: pipeline) {
            WatchSync.shared.sync()
        } else {
            (episode.skipTypesRaw, episode.skipsAds) = previous
        }
    }
}

/// A chapter's type, beside its title. Content needs none.
struct ChapterKindBadge: View {
    let kind: ChapterKind

    var body: some View {
        Text(kind.displayName)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Palette.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Palette.field, in: Capsule())
            .fixedSize()
    }
}
