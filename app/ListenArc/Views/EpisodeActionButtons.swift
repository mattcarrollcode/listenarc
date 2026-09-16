import SwiftUI
import SwiftData

/// The single preparation affordance used across episode surfaces. Keeping
/// eligibility here prevents one screen from starting duplicate work while
/// another correctly hides its button.
struct PrepareEpisodeButton<Label: View>: View {
    let episode: Episode
    private let label: () -> Label

    @Environment(Pipeline.self) private var pipeline

    init(episode: Episode, @ViewBuilder label: @escaping () -> Label) {
        self.episode = episode
        self.label = label
    }

    var body: some View {
        let live = pipeline.progress(for: episode.episodeID)
        // An episode waiting its turn can still be moved ahead of the queue;
        // one already moved, or working, cannot.
        let movable = episode.processing != .queued || episode.explicitPreparationAt == nil
        if movable && !(live?.value.isWorking ?? false) {
            Button {
                if episode.processing == .ready { pipeline.requestChapters(episode, retry: true) }
                else { BackgroundWork.prepareNow(episode, pipeline: pipeline) }
            } label: {
                label()
            }
        }
    }
}

/// A queue button with caller-owned presentation and shared mutation logic.
struct EpisodeQueueButton<Label: View>: View {
    let episode: Episode
    private let label: (_ isQueued: Bool) -> Label

    @Environment(\.modelContext) private var context
    @Environment(AppModel.self) private var app
    @Environment(Pipeline.self) private var pipeline

    private var isQueued: Bool { episode.addedToQueueAt != nil }

    init(episode: Episode,
         @ViewBuilder label: @escaping (_ isQueued: Bool) -> Label) {
        self.episode = episode
        self.label = label
    }

    var body: some View {
        Button {
            EpisodeAutomation.toggleQueue(
                episode, context: context, app: app, pipeline: pipeline)
        } label: {
            label(isQueued)
        }
    }
}
