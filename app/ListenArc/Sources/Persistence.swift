import Foundation
import SwiftData

/// One observable failure boundary for SwiftData writes. Callers may supply
/// the pipeline so a save error is both logged and surfaced in existing UI.
@MainActor
enum Persistence {

    static var requiredSaveOverride:
        (@MainActor (ModelContext) throws -> Void)?

    static func saveRequired(
        _ context: ModelContext,
        operation: String,
        pipeline: Pipeline? = nil
    ) throws {
        Diagnostics.emit("persistence.save", outcome: "started", fields: ["operation_name": operation])
        do {
            if let requiredSaveOverride {
                try requiredSaveOverride(context)
            } else {
                try context.save()
            }
            Diagnostics.emit("persistence.save", outcome: "succeeded", fields: ["operation_name": operation])
        } catch {
            Diagnostics.emit("persistence.save", outcome: "failed", fields: ["operation_name": operation], error: error)
            let message = "\(operation): \(error.localizedDescription)"
            pipeline?.reportPersistenceFailure(message)
            throw PersistenceError.requiredWriteFailed(
                operation: operation, underlying: error)
        }
    }

    @discardableResult
    static func save(_ context: ModelContext,
                     operation: String,
                     pipeline: Pipeline? = nil) -> Bool {
        Diagnostics.emit("persistence.save", outcome: "started", fields: ["operation_name": operation])
        do {
            try context.save()
            Diagnostics.emit("persistence.save", outcome: "succeeded", fields: ["operation_name": operation])
            return true
        } catch {
            let message = "\(operation): \(error.localizedDescription)"
            Diagnostics.emit("persistence.save", outcome: "failed", fields: ["operation_name": operation], error: error)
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
