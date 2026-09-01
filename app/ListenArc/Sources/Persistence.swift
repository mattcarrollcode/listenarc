import Foundation
import os
import SwiftData

/// One observable failure boundary for SwiftData writes. Callers may supply
/// the pipeline so a save error is both logged and surfaced in existing UI.
@MainActor
enum Persistence {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "ListenArc",
        category: "Persistence")

    @discardableResult
    static func save(_ context: ModelContext,
                     operation: String,
                     pipeline: Pipeline? = nil) -> Bool {
        do {
            try context.save()
            return true
        } catch {
            let message = "\(operation): \(error.localizedDescription)"
            logger.error("\(message, privacy: .public)")
            pipeline?.reportPersistenceFailure(message)
            return false
        }
    }
}
