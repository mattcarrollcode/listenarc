import Foundation
import XCTest
@testable import LibraryTransferCore

final class LibrarySyncProtocolTests: XCTestCase {
    func testChunkResumeAndCorruptionRepairSurviveNewStore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = Data(repeating: 31, count: TransferFiles.chunkSize) + Data(repeating: 7, count: 123)
        let file = root.appendingPathComponent("original.mp3"); try original.write(to: file)
        let sender = LibrarySyncFiles(root: root.appendingPathComponent("sender"))
        let content = try await sender.prepare(file, fileExtension: "mp3")
        let receiverRoot = root.appendingPathComponent("receiver")
        var receiver = LibrarySyncFiles(root: receiverRoot)
        try await receiver.accept(sender.read(content.chunks[0]), chunk: content.chunks[0])
        receiver = LibrarySyncFiles(root: receiverRoot)
        let missing = try await receiver.missing(content)
        XCTAssertEqual(missing, [content.chunks[1]])
        try Data("corrupt".utf8).write(to: receiver.chunkURL(content.chunks[0].sha256), options: .atomic)
        let damaged = try await receiver.missing(content)
        XCTAssertEqual(damaged.count, 2)
        for chunk in damaged { try await receiver.accept(sender.read(chunk), chunk: chunk) }
        let result = root.appendingPathComponent("restored.mp3")
        try await receiver.assemble(content, to: result)
        XCTAssertEqual(try Data(contentsOf: result), original)
    }

    func testStatisticsMergeIsIdempotentAndPreservesUndo() throws {
        var a = LibraryStatisticsComponent(), b = LibraryStatisticsComponent()
        a.add(40, day: "2026-09-20"); a.add(-10, day: "2026-09-20")
        b.add(15, day: "2026-09-20")
        var replay = LibraryStatisticsComponent()
        try replay.merge(a); try replay.merge(a)
        XCTAssertEqual(LibraryStatisticsComponent.totals([replay, b])["2026-09-20"], 45)
        let stale = replay
        a.add(5, day: "2026-09-20")
        try replay.merge(a); try replay.merge(stale)
        XCTAssertEqual(LibraryStatisticsComponent.totals([replay, b])["2026-09-20"], 50)
    }
}
