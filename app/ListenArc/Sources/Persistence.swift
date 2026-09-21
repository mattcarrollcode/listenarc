import Foundation
import SwiftData

/// One observable failure boundary for SwiftData writes. Callers may supply
/// the pipeline so a save error is both logged and surfaced in existing UI.
@MainActor
enum Persistence {

    static var requiredSaveOverride:
        (@MainActor (ModelContext) throws -> Void)?

    /// A synchronous mutation with an explicit rollback boundary. Checkpoint
    /// unrelated pending edits first; never roll them back with this operation.
    /// `playbackOnly` is reserved for the position writer: its closure may only
    /// change that episode's position, completion, and queue timestamp.
    static func transaction<Value>(_ context: ModelContext, operation: String,
                                   pipeline: Pipeline? = nil,
                                   playbackOnly: Episode? = nil,
                                   _ mutate: () throws -> Value) throws -> Value {
        if context.hasChanges {
            try saveRequired(context, operation: "Save library before \(operation)", pipeline: pipeline)
        }
        do {
            let value = try mutate()
            try saveRequired(context, operation: operation, pipeline: pipeline, playbackOnly: playbackOnly)
            return value
        } catch {
            context.rollback()
            throw error
        }
    }

    static func saveRequired(
        _ context: ModelContext,
        operation: String,
        pipeline: Pipeline? = nil,
        journalModels: [any PersistentModel] = [],
        playbackOnly: Episode? = nil
    ) throws {
        Diagnostics.emit("persistence.save", outcome: "started", fields: ["operation_name": operation])
        var journal: LibrarySyncJournal.Staged?
        do {
            journal = try LibrarySyncJournal.stage(context, seeding: journalModels, playbackOnly: playbackOnly)
            if let requiredSaveOverride {
                try requiredSaveOverride(context)
            } else {
                try context.save()
            }
            Diagnostics.emit("persistence.save", outcome: "succeeded", fields: ["operation_name": operation])
            if !LibrarySyncJournal.applyingRemote, journal?.portableChanges == true { LibrarySyncJournal.didCommit?() }
        } catch {
            journal?.rollback()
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
        do {
            try saveRequired(context, operation: operation, pipeline: pipeline)
            return true
        } catch {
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
