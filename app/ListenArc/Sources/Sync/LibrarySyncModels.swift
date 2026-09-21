import Foundation
import SwiftData

/// One causal register per independently mergeable field. Related provenance
/// and artifact bytes share a register so they cannot form a mixed revision.
@Model final class LibrarySyncField {
    #Index<LibrarySyncField>([\.entityKey], [\.field])
    @Attribute(.unique) var key: String
    var entityKey: String
    var field: String
    var registerJSON: Data
    init(key: String, entityKey: String, field: String, registerJSON: Data) {
        self.key = key; self.entityKey = entityKey; self.field = field; self.registerJSON = registerJSON
    }
}

/// Coalesces pending delivery by register, with an exact generation receipt.
/// Acknowledging an earlier upload cannot erase an intervening local edit.
@Model final class LibrarySyncOutbox {
    @Attribute(.unique) var key: String
    var revision: String
    var changedAt: Date
    init(key: String, revision: String) { self.key = key; self.revision = revision; changedAt = .now }
}

/// Historical publisher identifiers can be reused. Retain every association;
/// a future resolver must distinguish current matches from ambiguous history.
@Model final class LibrarySyncAlias {
    #Index<LibrarySyncAlias>([\.alias], [\.entityKey])
    @Attribute(.unique) var key: String
    var alias: String
    var entityKey: String
    init(key: String, alias: String, entityKey: String) { self.key = key; self.alias = alias; self.entityKey = entityKey }
}

@Model final class LibrarySyncReplica {
    @Attribute(.unique) var key: String
    var counter: Int64
    var bootstrapped: Bool
    init(key: String) { self.key = key; counter = 0; bootstrapped = false }
}

/// Last projected *local* values, independent of pending remote registers.
/// This prevents an unrelated playback save from reasserting an old transcript
/// while the newer remote transcript's audio is still downloading.
@Model final class LibrarySyncProjection {
    @Attribute(.unique) var key: String
    var valuesJSON: Data
    init(key: String, valuesJSON: Data) { self.key = key; self.valuesJSON = valuesJSON }
}

/// Local UUIDs remain stable for workers and Watch. Proven equivalent wire
/// identities point to one deterministic canonical record family.
@Model final class LibrarySyncLink {
    #Index<LibrarySyncLink>([\.canonical])
    @Attribute(.unique) var key: String
    var canonical: String
    init(key: String, canonical: String) { self.key = key; self.canonical = canonical }
}

/// Durable local transport state, including verified audio manifests and
/// pending materialization. Never exported as a user setting.
@Model final class LibrarySyncLocalState {
    @Attribute(.unique) var key: String
    var data: Data
    init(key: String, data: Data) { self.key = key; self.data = data }
}
