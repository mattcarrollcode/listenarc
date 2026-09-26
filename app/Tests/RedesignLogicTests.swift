import XCTest
@testable import ListenArc

/// New logic behind the redesign (docs/plans/archive/UI-OVERHAUL-AND-BRAND.md): the
/// readiness summary, the time-saved stat, and the tab migration.
@MainActor
final class RedesignLogicTests: XCTestCase {
    private func episode(_ state: ProcessingState) -> Episode {
        let episode = Episode(guid: UUID().uuidString, title: "Episode", pubDate: .now,
                              duration: 600, enclosureURL: "https://example.com/e.mp3")
        episode.processing = state
        if state == .ready {
            episode.transcriptJSON = Data("[]".utf8)
            episode.chapterAttemptRevision = ChapterService.attemptKey(transcriptRevision: nil)
            episode.chapterOutcome = ChapterOutcome.empty.rawValue
        }
        return episode
    }

    /// A failure is "needs a retry", never "preparing": the old Queue header
    /// said "Preparing 5 episodes" when three had failed for good.
    func testReadinessCountsFailuresSeparatelyFromPreparation() {
        let states = [
            Readiness.of(episode(.ready), progress: nil),
            Readiness.of(episode(.failed), progress: nil),
            Readiness.of(episode(.queued), progress: nil),
            Readiness.of(episode(.none), progress: nil, requested: true),
            Readiness.of(episode(.none), progress: nil),
        ]
        XCTAssertEqual(states, [.ready, .needsRetry, .queued, .queued, .notPrepared])
        XCTAssertEqual(ReadinessSummary(states).text,
                       "1 of 5 ready · 2 preparing · 1 needs a retry · 1 not prepared")
        XCTAssertEqual(ReadinessSummary([.ready, .ready]).text, "All 2 ready")
        XCTAssertEqual(ReadinessSummary([.needsRetry, .needsRetry, .ready]).text,
                       "1 of 3 ready · 2 need a retry")
    }

    func testAnEpisodePausedMidwayReadsAsPausedPreparation() {
        guard case .preparing(_, let paused) = Readiness.of(episode(.paused), progress: nil) else {
            return XCTFail("a paused episode is partway through preparation")
        }
        XCTAssertTrue(paused)
    }

    func testSkippedTimeCountsOnceAndAnUndoGivesItBack() throws {
        let suite = "RedesignLogicTests.stats.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date.now
        PlaybackStats.record(skipped: 92, at: now, defaults: defaults)
        PlaybackStats.record(skipped: 48, at: now.addingTimeInterval(-3 * 86_400), defaults: defaults)
        PlaybackStats.record(skipped: 300, at: now.addingTimeInterval(-9 * 86_400), defaults: defaults)
        XCTAssertEqual(PlaybackStats.savedThisWeek(now: now, defaults: defaults), 140, accuracy: 0.001)

        PlaybackStats.revert(skipped: 92, at: now, defaults: defaults)
        XCTAssertEqual(PlaybackStats.savedThisWeek(now: now, defaults: defaults), 48, accuracy: 0.001)
    }

    func testLatestDayLabelsUseTheSuppliedDate() {
        let calendar = Calendar(identifier: .gregorian)
        let now = calendar.date(from: DateComponents(year: 2020, month: 2, day: 10))!
        XCTAssertEqual(LatestView.title(for: now, now: now, calendar: calendar), "Today")
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)!
        XCTAssertEqual(LatestView.title(for: yesterday, now: now, calendar: calendar), "Yesterday")
    }

    func testTheStoredTabMigratesToTheTabThatReplacedIt() throws {
        let cases: [(Int, AppTab)] = [(0, .library), (1, .latest), (2, .upNext),
                                      (3, .library), (4, .settings)]
        for (legacy, expected) in cases {
            let suite = "RedesignLogicTests.tabs.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(legacy, forKey: AppTabMigration.legacyKey)

            AppTabMigration.migrate(defaults: defaults)

            XCTAssertEqual(defaults.string(forKey: AppDefaults.selectedTabKey),
                           expected.rawValue, "startTab \(legacy)")
            XCTAssertNil(defaults.object(forKey: AppTabMigration.legacyKey))
        }
    }
}
