#!/bin/zsh
# Run actual Watch storage/playback contracts and feed sources without an iOS
# runtime. Diagnostic recording, audio output, and WatchConnectivity are stubbed;
# network requests are intercepted by URLProtocol.
set -euo pipefail
shared_repo="$(cd "$(dirname "$0")/.." && pwd)"
shared_harness="$(mktemp -d /private/tmp/listenarc-shared-harness.XXXXXX)"
trap 'rm -rf "$shared_harness"' EXIT
mkdir -p "$shared_harness/Sources/ListenArcSharedHarness" "$shared_harness/Tests/ListenArcSharedHarnessTests"
python3 - "$shared_repo" "$shared_harness" <<'PY'
from pathlib import Path
import shutil, sys
root, harness = map(Path, sys.argv[1:])
(harness/'Package.swift').write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "ListenArcSharedHarness", platforms: [.macOS(.v14)],
    targets: [.target(name: "ListenArcSharedHarness"),
              .testTarget(name: "ListenArcSharedHarnessTests", dependencies: ["ListenArcSharedHarness"])])
''')
for source in ['Shared/WatchTransfer.swift', 'Shared/WatchPlaybackSpeed.swift', 'Shared/PlaybackHandoff.swift',
               'Shared/WatchReconciliation.swift', 'Shared/WatchIncomingFiles.swift', 'Shared/WatchTransferFiles.swift',
               'Watch/WatchLibrary.swift',
               'ListenArc/Sources/Feeds/FeedService.swift', 'ListenArc/Sources/Feeds/RSSFeedParser.swift',
               'ListenArc/Sources/PublisherChapters.swift']:
    shutil.copy(root/'app'/source, harness/'Sources/ListenArcSharedHarness'/Path(source).name)
for test in ['WatchSyncTests.swift', 'PlaybackHandoffTests.swift', 'FeedRetrievalTests.swift', 'WatchLibraryStorageTests.swift', 'WatchReconciliationTests.swift']:
    shutil.copy(root/'app/Tests'/test, harness/'Tests/ListenArcSharedHarnessTests'/test)
PY
cat > "$shared_harness/Sources/ListenArcSharedHarness/DiagnosticShims.swift" <<'SWIFT'
import Foundation
enum Diagnostics {
    static func emit(_ event: String, outcome: String? = nil, fields: [String: String] = [:], error: Error? = nil) {}
    static func withAsyncOperation<T>(_ name: String, body: () async throws -> T) async rethrows -> T { try await body() }
}
struct DiagnosticSpan {
    static func begin(_ name: String) -> DiagnosticSpan? { nil }
    func end() {}
}
struct DiagnosticRecorder: Sendable {
    static let shared = DiagnosticRecorder()
    func reference(_ value: String) -> String { "fixture" }
}
// The actual WatchLibrary persistence code runs here. Audio output and
// WatchConnectivity are replaced at their boundary, not exercised by this host.
@MainActor final class WatchPlayer {
    static let shared = WatchPlayer()
    var current: WatchEpisode?
    var isPlaying = false
    func stop() { current = nil; isPlaying = false }
    func updateAds(_ ads: [WatchEpisode.Ad], for id: String) {}
    func updateArtwork(_ data: Data, for id: String) {}
    func applyRemotePlayback(_ update: PlaybackHandoff) {}
}
@MainActor final class WatchSession {
    static let shared = WatchSession()
    var publications = 0
    var deletions = 0
    func publish(ids: [String], managed: [String]) { publications += 1 }
    func reportDeleted(_ ids: [String]) { deletions += 1 }
}
SWIFT
CLANG_MODULE_CACHE_PATH=/private/tmp/listenarc-swift-module-cache \
SWIFTPM_MODULECACHE_OVERRIDE=/private/tmp/listenarc-swift-module-cache \
swift test --disable-sandbox --package-path "$shared_harness" --scratch-path /private/tmp/listenarc-shared-harness-build
