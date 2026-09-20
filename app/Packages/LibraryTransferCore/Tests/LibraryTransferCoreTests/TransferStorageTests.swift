import Foundation
import XCTest
@testable import LibraryTransferCore

final class TransferStorageTests: XCTestCase {
    func testAccountingAndBoundedCleanupPreserveBackupsAndRecentSessions() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for kind in ["Backups/saved", "Recovery/saved", "Export/old", "ImportAudio/old", "Imports/Staging/recent"] {
            let directory = root.appendingPathComponent(kind)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let name = kind.hasPrefix("Backups") ? "ListenArc.listenarcbackup" : kind.hasPrefix("Recovery") ? "Before-import.listenarcbackup" : "file"
            try Data(repeating: 42, count: 100).write(to: directory.appendingPathComponent(name))
            if kind.hasSuffix("old") {
                try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: directory.path)
            }
        }
        let storage = TransferStorage(root: root)
        var usage = try storage.usage()
        XCTAssertEqual(usage.backupBytes, 200)
        XCTAssertEqual(usage.temporaryBytes, 300)
        XCTAssertEqual(try storage.removeTemporary(olderThan: Date(timeIntervalSinceNow: -3600), limit: 1), 1)
        XCTAssertEqual(try storage.removeTemporary(olderThan: Date(timeIntervalSinceNow: -3600)), 1)
        usage = try storage.usage()
        XCTAssertEqual(usage.backupBytes, 200)
        XCTAssertEqual(usage.temporaryBytes, 100)
        XCTAssertEqual(usage.temporarySessions, 1)
    }

    func testLinkedWorkspaceCannotCountOrRemoveExternalFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("Staging/session"), withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: outside.appendingPathComponent("Staging/session/keep"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Imports"), withDestinationURL: outside)
        let storage = TransferStorage(root: root)
        XCTAssertEqual(try storage.usage().temporaryBytes, 0)
        XCTAssertEqual(try storage.removeTemporary(olderThan: .distantFuture), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent("Staging/session/keep").path))
    }

    func testInterruptedArchiveIsTemporaryAndCanBeRemoved() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = root.appendingPathComponent("Backups/interrupted")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 300).write(to: session.appendingPathComponent("archive.partial"))
        let storage = TransferStorage(root: root)
        XCTAssertEqual(try storage.usage().backupBytes, 0)
        XCTAssertEqual(try storage.usage().temporaryBytes, 300)
        XCTAssertEqual(try storage.removeTemporary(olderThan: .distantFuture), 1)
    }
}
