import AdDetectionCore
import Foundation
import SwiftData
import UIKit

enum ChapterWorkStatus: Equatable, Sendable {
    case queued
    case running(completed: Int, total: Int)
    /// Waiting for a window that admits chapter work.
    case paused
}

enum ChapterWork: Equatable, Sendable {
    case none
    /// Inline or linked publisher chapters that have not been applied.
    case publisher(inputKey: String)
    /// The chapter input is final but the ad spans it excludes changed.
    case reapply
    /// Write the structure model's chapters, then their titles (or resume).
    case generate
}

/// Decides what chapter work an episode needs from its durable state alone.
@MainActor
enum ChapterPlanner {
    static let maximumTransientFailures = 3

    static func work(
        for episode: Episode, now: Date = .now, retry: Bool = false,
        blockedPublisherKeys: Set<String> = []
    ) -> ChapterWork {
        let ledger = episode.chapterLedgerSummary
        if let key = episode.publisherChapterInputKey,
           !blockedPublisherKeys.contains(key),
           !(ledger?.origin == .publisher && ledger?.inputKey == key) {
            return .publisher(inputKey: key)
        }

        let state = episode.artifactState
        let analysisReady = episode.processing == .ready && state.analysisIsCurrent
        let adsChanged = analysisReady && !state.chaptersAreCurrent
        if episode.chapters.contains(where: { $0.source != .generated }) {
            // Exact chapters are never regenerated; only their ad exclusion
            // can go stale.
            let reapplicable = ledger.map { $0.origin != .generated && $0.isFinished } ?? false
            return adsChanged && reapplicable ? .reapply : .none
        }

        guard analysisReady else { return .none }
        if retry { return .generate }
        // Generated chapters come from the analysis itself, so a finished
        // ledger for this analysis is current.
        if let ledger, ledger.origin == .generated,
           ledger.generatorVersion == StructureTitles.generatorVersion,
           ledger.inputKey == episode.analysisRevision,
           ledger.isFinished {
            return .none
        }
        if episode.chapterAttemptRevision
            == StructureTitles.attemptKey(analysisRevision: episode.analysisRevision) {
            switch episode.chapterOutcomeValue {
            case .unavailable?:
                // No English analysis: a new analysis is a new attempt.
                return .none
            case .retryLater?:
                if (episode.chapterRetryAfter ?? .distantPast) > now { return .none }
                if (episode.chapterFailureCount ?? 0) >= maximumTransientFailures {
                    return .none
                }
            default:
                break
            }
        }
        return .generate
    }
}

/// The single owner of chapter work. It applies publisher and embedded
/// chapters, or the structure model's typed chapters and then their titles,
/// one episode at a time, checkpointing after every title, and starts only in
/// a window that admits chapters: the foreground or a processing task.
/// Callers request work and observe status; nothing awaits a run, so leaving
/// a screen cannot cancel it.
@MainActor
@Observable
final class ChapterWorker {
    @ObservationIgnored private(set) var statuses: [String: ChapterWorkStatus] = [:]
    @Observable final class StatusValue { var value: ChapterWorkStatus? }
    @ObservationIgnored private var statusValues: [String: StatusValue] = [:]

    func status(for id: String) -> ChapterWorkStatus? {
        if let value = statusValues[id] { return value.value }
        let value = StatusValue(); value.value = statuses[id]
        statusValues[id] = value
        return value.value
    }
    private func setStatus(_ value: ChapterWorkStatus?, for id: String) {
        statuses[id] = value
        if let observed = statusValues[id], observed.value != value { observed.value = value }
    }
    /// Why the most recent run for an episode could not continue.
    private(set) var notices: [String: String] = [:]

    @ObservationIgnored weak var pipeline: Pipeline?
    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let fetchPublisherChapters:
        @Sendable (URL) async throws -> [ExternalChapter]
    @ObservationIgnored private let readEmbeddedChapters:
        @MainActor (URL) async -> [ExternalChapter]
    /// Whether the current window admits chapter work for an episode (G5).
    @ObservationIgnored private let mayStart: @MainActor (String) -> Bool
    /// Most urgent first; see `PreparationScheduler`.
    @ObservationIgnored private var queue: [String] = []
    @ObservationIgnored private var priorities: [String: Int] = [:]
    @ObservationIgnored private var retryRequested: Set<String> = []
    @ObservationIgnored private var running: (id: String, task: Task<Void, Never>)?
    @ObservationIgnored private var paused = false
    /// Episodes whose running task was cancelled on purpose rather than paused.
    @ObservationIgnored private var dropped: Set<String> = []
    /// Episodes being deleted. Their delayed results are discarded unread.
    @ObservationIgnored private var forgotten: Set<String> = []
    @ObservationIgnored private var publisherBlockedUntil: [String: Date] = [:]

    /// A missing or unusable publisher list is asked for again after this.
    static let publisherRetryInterval: TimeInterval = 6 * 60 * 60

    init(
        context: ModelContext,
        fetchPublisherChapters: @escaping @Sendable (URL) async throws -> [ExternalChapter]
            = { try await PublisherChapters.fetch($0) },
        readEmbeddedChapters: @escaping @MainActor (URL) async -> [ExternalChapter]
            = { await PublisherChapters.embedded(in: $0) },
        mayStart: @escaping @MainActor (String) -> Bool
            = { BackgroundRuntime.admitsNew(.chapters, episode: $0) }
    ) {
        self.context = context
        self.fetchPublisherChapters = fetchPublisherChapters
        self.readEmbeddedChapters = readEmbeddedChapters
        self.mayStart = mayStart
    }

    // MARK: Requests

    /// Somebody is looking at this episode: its work goes to the front.
    func request(_ episode: Episode, retry: Bool = false) {
        enqueue(episode, priority: .min, retry: retry)
    }

    /// Detection finished or changed: re-apply exclusions or generate, in
    /// the scheduler's order.
    /// New ad spans only change which finished chapter candidates are
    /// excluded. Re-apply that immediately so a rescan never leaves chapters
    /// looking unfinished while the reapply waits for a chapter-work window.
    func detectionDidComplete(_ episode: Episode) {
        let id = episode.episodeID
        if running?.id != id, !forgotten.contains(id),
           ChapterPlanner.work(for: episode, blockedPublisherKeys: blockedKeys()) == .reapply,
           let ledger = episode.chapterLedger, ledger.isFinished {
            queue.removeAll { $0 == id }
            _ = commit(episode, id: id, ledger: ledger)
            clear(id)
            return
        }
        enqueue(episode, priority: PreparationScheduler.priority(of: episode), retry: false)
    }

    /// Chapter work planned by `PreparationScheduler`.
    func enqueue(_ episode: Episode, priority: Int) {
        enqueue(episode, priority: priority, retry: false)
    }

    func pause() {
        paused = true
        for id in queue { setStatus(.paused, for: id) }
        running?.task.cancel()
    }

    func suspendForLibraryTransfer() async {
        pause()
        let task = running?.task
        await task?.value
    }

    /// The system is taking a window back: stop at the last checkpoint and
    /// start nothing more until `resume`.
    func yieldWindow() {
        Diagnostics.emit("chapters.window", outcome: "paused", fields: ["queued": "\(queue.count)"])
        pause()
    }

    func resume() {
        paused = false
        for id in queue { setStatus(.queued, for: id) }
        startIfNeeded()
    }

    /// Pipeline work finished. Outside the foreground, chapters wait for it.
    func pipelineDidAdvance() {
        startIfNeeded()
    }

    var hasPendingWork: Bool { running != nil || !queue.isEmpty }

    /// Drops queued and running work, for example before re-transcription.
    func cancel(_ ids: Set<String>) {
        queue.removeAll { ids.contains($0) }
        for id in ids {
            clear(id)
            notices[id] = nil
            retryRequested.remove(id)
        }
        if let running, ids.contains(running.id) {
            dropped.insert(running.id)
            running.task.cancel()
        }
    }

    /// For episodes about to be deleted. Nothing already in flight for them
    /// reads their models again.
    func forget(_ ids: Set<String>) {
        forgotten.formUnion(ids)
        cancel(ids)
    }

    func waitUntilIdle() async {
        while let running { await running.task.value }
    }

    // MARK: Scheduling

    private func enqueue(_ episode: Episode, priority: Int, retry: Bool) {
        let id = episode.episodeID
        guard !forgotten.contains(id), running?.id != id else { return }
        guard ChapterPlanner.work(
            for: episode, retry: retry, blockedPublisherKeys: blockedKeys()) != .none
        else { return }
        if retry { retryRequested.insert(id) }
        notices[id] = nil
        if let index = queue.firstIndex(of: id) {
            // Already waiting: only a more urgent request moves it.
            guard priority == .min || priority < (priorities[id] ?? .max) else { return }
            queue.remove(at: index)
        }
        priorities[id] = priority
        // Equal priorities stay first come, first served; someone looking at
        // the episode goes in front of everything.
        let index = priority == .min
            ? 0 : queue.firstIndex { (priorities[$0] ?? .max) > priority } ?? queue.count
        queue.insert(id, at: index)
        setStatus(paused ? .paused : .queued, for: id)
        startIfNeeded()
    }

    private func startIfNeeded() {
        guard pipeline?.libraryTransferSuspended != true else { return }
        guard running == nil, !paused, !queue.isEmpty else { return }
        // Outside the foreground, ads come first: chapters wait for the
        // pipeline, which calls `pipelineDidAdvance` as it finishes.
        if BackgroundRuntime.currentWindow() != .foreground,
           pipeline?.hasActivePreparation == true { return }
        guard let index = queue.firstIndex(where: { mayStart($0) }) else { return }
        let id = queue.remove(at: index)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await Diagnostics.$episode.withValue(id) { await self.run(id) }
            if self.running?.id == id { self.running = nil }
            self.startIfNeeded()
        }
        running = (id, task)
    }

    private func run(_ id: String) async {
        dropped.remove(id)
        guard let episode = resolve(id) else {
            clear(id)
            return
        }
        await perform(episode, id: id, retry: retryRequested.remove(id) != nil)
    }

    private func perform(_ episode: Episode, id: String, retry: Bool) async {
        switch ChapterPlanner.work(
            for: episode, retry: retry, blockedPublisherKeys: blockedKeys()) {
        case .none:
            clear(id)
        case .publisher(let key):
            await applyPublisher(episode, id: id, key: key, retry: retry)
        case .reapply:
            if let ledger = episode.chapterLedger, ledger.isFinished {
                commit(episode, id: id, ledger: ledger)
            }
            clear(id)
        case .generate:
            await generate(episode, id: id, fresh: retry)
        }
    }

    /// Cancellation from `pause`, backgrounding, `cancel`, or `forget`.
    /// Finished titles are already checkpointed.
    private func interrupted(_ id: String) {
        Diagnostics.emit("chapters.run", outcome: "canceled", episode: id)
        if dropped.remove(id) != nil || forgotten.contains(id) {
            clear(id)
            return
        }
        if !queue.contains(id) { queue.insert(id, at: 0) }
        setStatus(.paused, for: id)
    }

    private func clear(_ id: String) {
        setStatus(nil, for: id)
        priorities[id] = nil
    }

    private func blockedKeys(now: Date = .now) -> Set<String> {
        Set(publisherBlockedUntil.filter { $0.value > now }.keys)
    }

    // MARK: Sources

    private func applyPublisher(
        _ episode: Episode, id: String, key: String, retry: Bool
    ) async {
        setStatus(.running(completed: 0, total: 0), for: id)
        var chapters = PublisherChapters.decode(episode.publisherChaptersJSON)
        if !key.hasPrefix("psc:"), let raw = episode.publisherChaptersURL,
           let url = URL(string: raw) {
            do {
                chapters = try await fetchPublisherChapters(url)
            } catch {
                if error is CancellationError || Task.isCancelled {
                    interrupted(id)
                    return
                }
                Diagnostics.emit("chapters.publisher", outcome: "failed", episode: id, error: error)
                chapters = []
            }
            guard let current = resolve(id), current === episode else {
                clear(id)
                return
            }
        }
        guard chapters.count >= 2 else {
            // Nothing to navigate by. Use the other sources, and do not ask
            // the publisher again for a while.
            publisherBlockedUntil[key] = Date(timeIntervalSinceNow: Self.publisherRetryInterval)
            Diagnostics.emit("chapters.publisher", outcome: "skipped", episode: id,
                             fields: ["chapters": "\(chapters.count)"])
            await perform(episode, id: id, retry: retry)
            return
        }
        commit(episode, id: id,
               ledger: .external(.publisher, inputKey: key, chapters: chapters),
               outcome: .complete)
        clear(id)
        Diagnostics.emit("chapters.publisher", outcome: "succeeded", episode: id,
                         fields: ["chapters": "\(chapters.count)"])
    }

    /// Embedded chapters if the audio has them; otherwise the structure
    /// model's chapters, committed at once with their types, then a title
    /// for each, checkpointed one at a time.
    private func generate(_ episode: Episode, id: String, fresh: Bool) async {
        guard let analysisKey = episode.analysisRevision else { clear(id); return }
        let attemptKey = StructureTitles.attemptKey(analysisRevision: analysisKey)
        var ledger: ChapterLedger
        if !fresh, let saved = episode.chapterLedger, saved.origin == .generated,
           saved.generatorVersion == StructureTitles.generatorVersion,
           saved.inputKey == analysisKey, !saved.isFinished {
            ledger = saved
        } else {
            // Chapters muxed into the audio beat inference and cost nothing.
            if let url = episode.verifiedLocalURL {
                let embedded = await readEmbeddedChapters(url)
                guard isCurrent(episode, id: id, analysisKey: analysisKey) else {
                    clear(id)
                    return
                }
                if embedded.count >= 2 {
                    commit(episode, id: id,
                           ledger: .external(.embedded, inputKey: episode.currentAssetIdentity,
                                             chapters: embedded),
                           outcome: .complete)
                    clear(id)
                    Diagnostics.emit("chapters.embedded", outcome: "succeeded", episode: id,
                                     fields: ["chapters": "\(embedded.count)"])
                    return
                }
            }
            guard let record = episode.structureRecord else {
                // The model only reads English transcripts.
                stop(episode, id: id, attemptKey: attemptKey, outcome: .unavailable,
                     notice: "Chapters need an English transcript.")
                return
            }
            ledger = ChapterLedger(
                origin: .generated, generatorVersion: StructureTitles.generatorVersion,
                inputKey: analysisKey, chunkCount: record.chapters.count, nextChunk: 0,
                candidates: record.chapters.enumerated().map {
                    ChapterCandidate(start: $0.element.start, title: "", sourceChunk: $0.offset,
                                     kind: $0.element.kind.rawValue)
                },
                stats: ChapterRunStats())
            // Typed chapters are useful before their titles: show them now.
            guard commit(episode, id: id, ledger: ledger) else {
                stop(episode, id: id, attemptKey: attemptKey, outcome: .retryLater, notice: nil)
                return
            }
            if ledger.isFinished { clear(id); return }
        }
        guard let record = episode.structureRecord, record.chapters.count == ledger.chunkCount else {
            clear(id)
            return
        }
        let pending = ledger.candidates.indices.filter { ledger.candidates[$0].title.isEmpty }
        let data = episode.transcriptJSON
        let duration = episode.transcriptTimingDuration
        setStatus(.running(completed: ledger.nextChunk, total: ledger.chunkCount), for: id)
        Diagnostics.emit("chapters.run", outcome: "started", episode: id, fields: [
            "chapters": "\(ledger.chunkCount)", "pending": "\(pending.count)"])
        do {
            guard mayStart(id) else { throw CancellationError() }
            let model = try await StructureModelStore.shared.model()
            let transcript = try await PreparationStageServices.decodeTranscript(data ?? Data())
            // One UIKit assertion for the run; each title is checkpointed, so
            // the next window resumes after the last one saved (G1).
            try await withBackgroundStage("chapters", episodeID: id) { [self] in
                try await model.titles(transcript: transcript, duration: duration, record: record,
                                       pending: pending) { index, title in
                    try await self.recordTitle(title, index: index, id: id, analysisKey: analysisKey)
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled {
                interrupted(id)
                return
            }
            guard isCurrent(episode, id: id, analysisKey: analysisKey) else {
                clear(id)
                return
            }
            Diagnostics.emit("chapters.titles", outcome: "failed", episode: id, error: error)
            stop(episode, id: id, attemptKey: attemptKey, outcome: .retryLater, notice: nil)
            return
        }
        guard isCurrent(episode, id: id, analysisKey: analysisKey),
              let finished = episode.chapterLedger, finished.inputKey == analysisKey else {
            clear(id)
            return
        }
        commit(episode, id: id, ledger: finished)
        clear(id)
        Diagnostics.emit("chapters.run", outcome: "succeeded", episode: id, fields: [
            "chapters": "\(finished.chunkCount)", "outcome": episode.chapterOutcome ?? "none"])
    }

    /// Saves one title into the ledger and the chapter it names. An empty
    /// title falls back to the chapter's type.
    private func recordTitle(_ title: String, index: Int, id: String, analysisKey: String) throws {
        guard let episode = resolve(id), episode.analysisRevision == analysisKey,
              var ledger = episode.chapterLedger, ledger.inputKey == analysisKey,
              ledger.candidates.indices.contains(index), ledger.candidates[index].title.isEmpty else {
            throw CancellationError()
        }
        let kind = ledger.candidates[index].kind.flatMap(ChapterKind.init(rawValue:)) ?? .content
        let text = title.isEmpty ? kind.displayName : title
        ledger.candidates[index].title = text
        ledger.nextChunk += 1
        episode.chapterLedgerJSON = ledger.encoded()
        episode.chapterAttemptRevision = StructureTitles.attemptKey(analysisRevision: analysisKey)
        let start = ledger.candidates[index].start
        if let chapter = episode.chapters.first(where: { $0.source == .generated && $0.start == start }) {
            chapter.title = text
        }
        Persistence.save(context, operation: "Checkpoint chapter title", pipeline: pipeline)
        setStatus(.running(completed: ledger.nextChunk, total: ledger.chunkCount), for: id)
        NotificationCenter.default.post(name: .listenArcEpisodeChaptersDidChange, object: id)
    }

    // MARK: Durable state

    /// Applies ad exclusions to the ledger and replaces the episode's chapters
    /// of that source. A nil outcome is derived from the result.
    @discardableResult
    private func commit(
        _ episode: Episode, id: String, ledger: ChapterLedger,
        outcome: ChapterOutcome? = nil
    ) -> Bool {
        let chapters: [ChapterCandidate]
        if ledger.origin == .generated {
            chapters = ledger.candidates
        } else {
            // Exact chapters keep their starts and titles and take the type
            // covering most of their time in the model's chapters.
            let reduced = ExternalChapterReducer.reduce(ledger.candidates, excluding: adSpans(episode))
            let record = episode.structureRecord
            let duration = chapterDuration(episode) ?? (reduced.last?.start ?? 0)
            chapters = reduced.enumerated().map { index, chapter in
                var chapter = chapter
                let end = index + 1 < reduced.count ? reduced[index + 1].start : duration
                chapter.kind = record?.kind(covering: chapter.start, to: max(end, chapter.start), duration: duration)?.rawValue
                return chapter
            }
        }
        let resolved = outcome ?? (chapters.isEmpty ? .empty : .complete)
        do {
            try EpisodeRepository(context: context, pipeline: pipeline).replaceChapters(
                episode, with: chapters, source: ledger.origin.source, ledger: ledger,
                outcome: resolved,
                attemptRevision: ledger.origin == .generated
                    ? StructureTitles.attemptKey(analysisRevision: episode.analysisRevision)
                    : episode.chapterAttemptRevision)
        } catch {
            Diagnostics.emit("chapters.commit", outcome: "failed", episode: id, error: error)
            return false
        }
        WatchSync.shared.sync()
        UpNextSnapshot.publish(from: context)
        BackgroundRuntime.recordChapterCompletion()
        NotificationCenter.default.post(name: .listenArcEpisodeChaptersDidChange, object: id)
        return true
    }

    /// Records why a run stopped early. The checkpoint stays, so the next run
    /// resumes where this one ended.
    private func stop(
        _ episode: Episode, id: String, attemptKey: String,
        outcome: ChapterOutcome, notice: String?
    ) {
        let sameAttempt = episode.chapterAttemptRevision == attemptKey
        episode.chapterAttemptRevision = attemptKey
        episode.chapterOutcome = outcome.rawValue
        if outcome == .retryLater {
            let failures = (sameAttempt ? (episode.chapterFailureCount ?? 0) : 0) + 1
            episode.chapterFailureCount = failures
            // 10, 30, then 90 minutes; after that only a manual retry.
            episode.chapterRetryAfter = Date(
                timeIntervalSinceNow: 600 * pow(3, Double(failures - 1)))
        } else {
            episode.chapterRetryAfter = Date(timeIntervalSinceNow: 3600)
        }
        Persistence.save(context, operation: "Record chapter outcome", pipeline: pipeline)
        WatchSync.shared.sync()
        UpNextSnapshot.publish(from: context)
        notices[id] = notice
        clear(id)
        Diagnostics.emit("chapters.run", outcome: "failed", episode: id,
                         fields: ["category": outcome.rawValue])
    }

    /// The run's inputs are still the episode's: not deleted, not forgotten,
    /// same analysis.
    private func isCurrent(_ episode: Episode, id: String, analysisKey: String) -> Bool {
        guard let current = resolve(id), current === episode else { return false }
        return episode.analysisRevision == analysisKey
    }

    private func resolve(_ id: String) -> Episode? {
        guard !forgotten.contains(id) else { return nil }
        var descriptor = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.internalID == id })
        descriptor.fetchLimit = 1
        if let found = (try? context.fetch(descriptor))?.first {
            return found.isDeleted ? nil : found
        }
        // Rows created before feed-scoped identity use the publisher GUID.
        var legacy = FetchDescriptor<Episode>(
            predicate: #Predicate { $0.internalID == nil && $0.guid == id })
        legacy.fetchLimit = 2
        let matches = (try? context.fetch(legacy)) ?? []
        guard matches.count == 1, !matches[0].isDeleted else { return nil }
        return matches[0]
    }

    private func chapterDuration(_ episode: Episode) -> Double? {
        let duration = episode.transcriptAssetDuration ?? episode.duration
        return duration > 0 ? duration : nil
    }

    private func adSpans(_ episode: Episode) -> [(start: Double, end: Double)] {
        episode.activeAdSegments.map { (start: $0.start, end: $0.end) }
    }
}

/// Versions of the structure model's chapter titles.
enum StructureTitles {
    /// Bumped when titles change meaning; 1 and 2 were Foundation Models.
    static let generatorVersion = 3

    /// One attempt per analysis: a new analysis brings new chapters.
    static func attemptKey(analysisRevision: String?) -> String {
        "structure-\(generatorVersion):\(analysisRevision ?? "none")"
    }
}
