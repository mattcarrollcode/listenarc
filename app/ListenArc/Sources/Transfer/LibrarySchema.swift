import SwiftData

/// Additive sync metadata; the original library model names and relationships
/// remain unchanged so stores predating explicit versioning can also migrate.
enum LibrarySchemaV2: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(2, 0, 0) }
    static var models: [any PersistentModel.Type] {
        [Podcast.self, Episode.self, AdSegment.self, Chapter.self, Annotation.self,
         LibraryIdentity.self, LibraryTransferReceipt.self, LibrarySyncField.self,
         LibrarySyncOutbox.self, LibrarySyncAlias.self, LibrarySyncReplica.self]
    }
    static var schema: Schema { Schema(versionedSchema: Self.self) }
}

enum LibrarySchema {
    static var current: Schema { LibrarySchemaV3.schema }
}

enum LibrarySchemaV3: VersionedSchema {
    static var versionIdentifier: Schema.Version { .init(3, 0, 0) }
    static var models: [any PersistentModel.Type] {
        LibrarySchemaV2.models + [LibrarySyncProjection.self, LibrarySyncLink.self, LibrarySyncLocalState.self]
    }
    static var schema: Schema { Schema(versionedSchema: Self.self) }
}
