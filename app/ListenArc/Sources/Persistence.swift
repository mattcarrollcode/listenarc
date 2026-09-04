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
    static var requiredSaveOverride:
        (@MainActor (ModelContext) throws -> Void)?

    static func saveRequired(
        _ context: ModelContext,
        operation: String,
        pipeline: Pipeline? = nil
    ) throws {
        do {
            if let requiredSaveOverride {
                try requiredSaveOverride(context)
            } else {
                try context.save()
            }
        } catch {
            let message = "\(operation): \(error.localizedDescription)"
            logger.error("\(message, privacy: .public)")
            pipeline?.reportPersistenceFailure(message)
            throw PersistenceError.requiredWriteFailed(
                operation: operation, underlying: error)
        }
    }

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

enum PersistenceError: LocalizedError {
    case requiredWriteFailed(operation: String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .requiredWriteFailed(let operation, let underlying):
            return "\(operation) could not be saved: \(underlying.localizedDescription)"
        }
    }
}
