#!/bin/zsh
# Runs actual model/importer/deletion sources with macOS SwiftData when no iOS
# simulator is installed. Host shims replace media probing and
# player/download/diagnostic cancellation boundaries. Hosted iOS tests remain
# the authority for app lifecycle behavior.
set -euo pipefail
transfer_repo="$(cd "$(dirname "$0")/.." && pwd)"
transfer_harness="$(mktemp -d /private/tmp/listenarc-transfer-harness.XXXXXX)"
trap 'rm -rf "$transfer_harness"' EXIT
mkdir -p "$transfer_harness/Sources/ListenArcTransferHarness" "$transfer_harness/Tests/ListenArcTransferHarnessTests"
python3 - "$transfer_repo" "$transfer_harness" <<'PY'
from pathlib import Path
import sys, shutil
root, harness = map(Path, sys.argv[1:])
(harness/'Package.swift').write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "ListenArcTransferHarness", platforms: [.macOS(.v15)],
    dependencies: [.package(path: "'''+str(root/'app/Packages/LibraryTransferCore')+'''"),
                   .package(path: "'''+str(root/'app/Packages/AdDetectionCore')+'''")],
    targets: [.target(name: "ListenArcTransferHarness", dependencies: ["LibraryTransferCore", "AdDetectionCore"]),
              .testTarget(name: "ListenArcTransferHarnessTests", dependencies: ["ListenArcTransferHarness", "LibraryTransferCore"])])
''')
for source in ['Models.swift','AppPreferences.swift','Automation.swift','Feeds/AddPodcast.swift','Feeds/FeedRefresh.swift','Feeds/FeedService.swift','Feeds/RSSFeedParser.swift','PublisherChapters.swift','PlaybackStats.swift','LibraryDeletion.swift','LibraryRetention.swift','Persistence.swift','PlaybackPersistence.swift','PlaybackPolicy.swift','Transfer/LibrarySchema.swift','Transfer/LibrarySchemaV1.swift','Sync/LibrarySyncModels.swift','Sync/LibrarySyncJournal.swift','Sync/LibrarySyncStore.swift','Sync/LibrarySyncProjection.swift','Sync/LibrarySyncSession.swift','Sync/NearbyLibrarySync.swift','Transfer/LibraryTransferStore.swift','Transfer/PortableModelMapping.swift','StructureModel/StructureRecord.swift','StructureModel/ChapterKinds.swift']:
    shutil.copy(root/'app/ListenArc/Sources'/source, harness/'Sources/ListenArcTransferHarness'/Path(source).name)
shutil.copy(root/'app/Tests/LibraryTransferTests.swift', harness/'Tests/ListenArcTransferHarnessTests')
shutil.copy(root/'app/Shared/SkipPolicy.swift', harness/'Sources/ListenArcTransferHarness')
for name in ['LibraryDeletionTests.swift', 'LibraryMutationTests.swift', 'LibrarySyncTests.swift', 'NearbyLibrarySyncTests.swift']:
    shutil.copy(root/'app/Tests'/name, harness/'Tests/ListenArcTransferHarnessTests')
shutil.copy(root/'app/Tests/Fixtures/PreTransferLibrarySchema.swift', harness/'Tests/ListenArcTransferHarnessTests')
shutil.copy(root/'app/Tests/Fixtures/UnindexedSyncSchema.swift', harness/'Tests/ListenArcTransferHarnessTests')
PY
cat > "$transfer_harness/Sources/ListenArcTransferHarness/HostShims.swift" <<'SWIFT'
import Foundation
import SwiftData
// These tests exercise models/transactions, not AVFoundation media validation.
enum DownloadStore { static func isValidCachedFile(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) } }
@MainActor struct EpisodeRepository {
    let context: ModelContext
    var pipeline: Pipeline? = nil
    func saveRequired(_ operation: String) throws { try Persistence.saveRequired(context, operation: operation) }
}
// Cancellation and diagnostic boundaries have no side effects in this host.
@MainActor final class Pipeline { func forget(_ ids: Set<String>) {}
    func reportPersistenceFailure(_ message: String) {}
    func withdrawQueuedPreparation(_ id: String) {}
    func isRunning(_ id: String) -> Bool { false }
    func requestChapters(_ episode: Episode, retry: Bool) {}
    let chapterWork = ChapterWork()
}
@MainActor enum BackgroundWork { static func prepareNow(_ episode: Episode, pipeline: Pipeline) {} }
@MainActor final class ChapterWork { func cancel(_ ids: Set<String>) {} }
@MainActor enum PreparationScheduler {
    static func reconcile(context: ModelContext, pipeline: Pipeline, reason: String) {}
}
@MainActor final class WatchSync { static let shared = WatchSync(); func sync() {} }
@MainActor final class PlayerService { var current: Episode?; func stop() { current = nil } }
@MainActor struct BackgroundDownloader {
    static let shared = BackgroundDownloader()
    func cancelTransfers(for ids: Set<String>) {}
}
enum Diagnostics {
    static func emit(_ event: String, outcome: String? = nil, episode: String? = nil,
                     fields: [String: String] = [:], error: Error? = nil) {}
    static func withAsyncOperation<T>(_ name: String, body: () async throws -> T) async rethrows -> T { try await body() }
}
struct DiagnosticSpan { static func begin(_ name: String) -> DiagnosticSpan? { nil }; func end() {} }
struct DiagnosticRecorder: Sendable {
    static let shared = DiagnosticRecorder()
    func eraseTraining(episode: String) {}
    func reference(_ value: String) -> String { "fixture" }
}

SWIFT
CLANG_MODULE_CACHE_PATH=/private/tmp/listenarc-swift-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/private/tmp/listenarc-swift-module-cache \
swift test --disable-sandbox --package-path "$transfer_harness" --scratch-path /private/tmp/listenarc-transfer-harness-build "$@"
