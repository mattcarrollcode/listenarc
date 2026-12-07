import SwiftData
import SwiftUI

struct PodcastSettingsListView: View {
    @Query(filter: #Predicate<Podcast> { $0.isFollowed }, sort: \Podcast.title) private var podcasts: [Podcast]

    var body: some View {
        Group {
            if podcasts.isEmpty {
                ContentUnavailableView {
                    Label("No subscriptions", systemImage: "dot.radiowaves.left.and.right")
                } description: {
                    Text("Subscribe to a podcast to configure its episode automation.")
                }
            } else {
                List(podcasts) { podcast in
                    NavigationLink {
                        PodcastSettingsView(podcast: podcast)
                    } label: {
                        HStack(spacing: 12) {
                            Artwork(url: podcast.artworkURL, size: 44, corner: 8)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(podcast.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(2)
                                if !podcast.author.isEmpty {
                                    Text(podcast.author)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Show settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PodcastSettingsView: View {
    let podcast: Podcast
    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline
    @State private var episodeCount = 0

    private let preparationChoices = [0, 1, 3, 5, 10, 20]

    var body: some View {
        Form {
            Section {
                Toggle("Add new episodes to the Queue", isOn: Binding(
                    get: { podcast.queuesNewEpisodes },
                    set: { value in
                        save { podcast.autoQueueNewEpisodes = value }
                    }))
            } header: {
                Text("Queue")
            } footer: {
                Text("New episodes from this show join the Queue when its feed refreshes, at the top or bottom as set in Settings.")
            }

            Section {
                Toggle("Use the app's choices", isOn: Binding(
                    get: { !podcast.hasOwnSkipTypes },
                    set: { follows in setSkipTypes(follows ? nil : podcast.skipTypes) }))
                SkipChoiceRows(types: podcast.skipTypes, disabled: !podcast.hasOwnSkipTypes) {
                    setSkipTypes($0)
                }
            } header: {
                Text("Skip")
            } footer: {
                Text("Applies to every episode of this show unless an episode has its own choices. Change the app's choices in Settings. What is not skipped is still marked in the chapters and transcript.")
            }

            Section {
                Picker("Prepare latest episodes", selection: Binding(
                    get: { podcast.preparesLatestCount },
                    set: { value in
                        guard save({ podcast.autoPrepareEpisodeCount = value == 0 ? nil : value }) else { return }
                        EpisodeAutomation.applyPodcastRules(
                            to: podcast, newEpisodes: [], context: context,
                            app: app, pipeline: pipeline)
                    })) {
                    ForEach(preparationChoices, id: \.self) { count in
                        Text(count == 0 ? "Off" : "Latest \(count)")
                            .tag(count)
                    }
                }
            } header: {
                Text("Automatic preparation")
            } footer: {
                Text("Downloads and processes the newest episodes on this show. Preparation runs on the device and may use significant storage and battery.")
            }

            Section {
                Picker("Transcript language", selection: Binding(
                    get: {
                        TranscriptLanguagePreference.selection(
                            for: podcast.transcriptLanguageCode)
                    },
                    set: { value in
                        save { podcast.transcriptLanguageCode = TranscriptLanguagePreference.storedCode(for: value) }
                    })) {
                    ForEach(TranscriptLanguagePreference.options) { option in
                        Text(option.title).tag(option.selection)
                    }
                }
            } header: {
                Text("Transcription")
            } footer: {
                Text("Choose the spoken language when it differs from your device. If on-device speech supports that language, ListenArc can transcribe it. Chapters and ad skipping need English.")
            }

            Section("Podcast") {
                LabeledContent("Episodes", value: "\(episodeCount)")
                LabeledContent("Feed URL", value: podcast.feedURL)
                    .lineLimit(2)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Palette.ground)
        .navigationTitle("Show settings")
        .navigationBarTitleDisplayMode(.inline)
        .task { refreshEpisodeCount() }
    }

    private func setSkipTypes(_ types: SkipTypes?) {
        guard save({ podcast.setSkipTypes(types) }) else { return }
        WatchSync.shared.sync()
    }

    @discardableResult private func save(_ mutate: () -> Void) -> Bool {
        let saved: Bool
        do {
            try Persistence.transaction(context, operation: "Save podcast settings", pipeline: pipeline, mutate)
            saved = true
        } catch { saved = false }
        Diagnostics.emit("settings.podcast", outcome: saved ? "succeeded" : "failed", fields: [
            "feed_ref": DiagnosticRecorder.shared.reference(podcast.feedURL),
            "auto_queue": "\(podcast.queuesNewEpisodes)", "latest_count": "\(podcast.preparesLatestCount)",
            "skip_types": "\(podcast.skipTypes.rawValue)",
            "locale": podcast.transcriptLanguageCode ?? "device"])
        return saved
    }

    private func refreshEpisodeCount() {
        let feedURL = podcast.feedURL
        let descriptor = FetchDescriptor<Episode>(predicate: #Predicate {
            $0.podcast?.feedURL == feedURL
        })
        episodeCount = (try? context.fetchCount(descriptor)) ?? 0
    }
}
