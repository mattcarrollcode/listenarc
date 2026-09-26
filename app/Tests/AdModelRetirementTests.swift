import Foundation
import XCTest
@testable import ListenArc

final class AdModelRetirementTests: XCTestCase {
    func testInvalidArtifactFallsBackToLexicalWithoutDeletingUserFiles() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "invalid-modernbert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        // Even an invalid declared release must not prevent lexical analysis.
        let manifest = directory.appending(path: "manifest.json")
        let contents = Data("retired artifact".utf8)
        try contents.write(to: manifest)
        let store = AdModelStore(modelsDirectory: directory, bundledRelease: nil)
        let snapshot = try await store.detectionReleaseSnapshot()
        XCTAssertNil(snapshot.adapter)
        XCTAssertNil(snapshot.nextGenAdapter)
        XCTAssertTrue(snapshot.identity.hasPrefix("lexical-only-"))
        XCTAssertEqual(try Data(contentsOf: manifest), contents)
        guard case .failed = await store.availability() else {
            return XCTFail("An invalid declared model must report a loading failure")
        }
    }

    func testImportRejectsLegacyFilesAndKeepsThemUntouched() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "legacy-model-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appending(path: "legacy-marker")
        try Data("older model".utf8).write(to: marker)
        let store = AdModelStore(modelsDirectory: directory.appending(path: "active"), bundledRelease: nil)
        do {
            try await store.activateRelease(from: directory)
            XCTFail("Import must reject older formats")
        } catch {
            XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "active").path))
    }
}
