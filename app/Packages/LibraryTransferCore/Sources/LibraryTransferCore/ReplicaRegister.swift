import Foundation

/// Transport-independent causal register. Concurrent candidates remain durable;
/// selecting a winner never discards a correction or a deletion witness.
public struct ReplicaRevision: Codable, Equatable, Sendable {
    public var author: String
    public var counter: UInt64
    public var observed: [String: UInt64]
    public var logicalMilliseconds: Int64
    public var value: Data?
    public var id: String { "\(author):\(counter)" }
    public init(author: String, counter: UInt64, observed: [String: UInt64], logicalMilliseconds: Int64, value: Data?) {
        self.author = author; self.counter = counter; self.observed = observed
        self.logicalMilliseconds = logicalMilliseconds; self.value = value
    }
    public func validate(now: Date = .now) throws {
        guard !author.isEmpty, author.utf8.count <= 128, counter > 0, counter < UInt64.max,
              observed.count <= 128, observed.allSatisfy({ !$0.key.isEmpty && $0.key.utf8.count <= 128 && $0.value < UInt64.max }),
              (observed[author] ?? 0) < counter,
              logicalMilliseconds >= 0,
              logicalMilliseconds <= Int64(now.timeIntervalSince1970 * 1000) + 86_400_000,
              (value?.count ?? 0) <= LibraryArchive.maxManifestBytes else {
            throw TransferError.invalid("invalid replication revision")
        }
    }
    fileprivate func covers(_ other: Self) -> Bool { (observed[other.author] ?? 0) >= other.counter }
}

public struct ReplicaRegister: Codable, Equatable, Sendable {
    public private(set) var heads: [ReplicaRevision] = []
    /// Concurrent removal beats a move/upsert. A later explicit write that has
    /// observed the removal can restore the value; absence alone never does.
    public var selected: ReplicaRevision? {
        heads.max {
            if ($0.value == nil) != ($1.value == nil) { return $0.value != nil }
            if $0.logicalMilliseconds != $1.logicalMilliseconds { return $0.logicalMilliseconds < $1.logicalMilliseconds }
            if $0.author != $1.author { return $0.author < $1.author }
            return $0.counter < $1.counter
        }
    }
    public var observed: [String: UInt64] {
        var result: [String: UInt64] = [:]
        for head in heads {
            result[head.author] = max(result[head.author] ?? 0, head.counter)
            for (author, counter) in head.observed { result[author] = max(result[author] ?? 0, counter) }
        }
        return result
    }
    public init() {}
    public mutating func receive(_ revision: ReplicaRevision, now: Date = .now) throws {
        try revision.validate(now: now)
        if let duplicate = heads.first(where: { $0.id == revision.id }) {
            guard duplicate == revision else { throw TransferError.invalid("conflicting revision identity") }
            return
        }
        guard !heads.contains(where: { revision.covers($0) && $0.covers(revision) }) else {
            throw TransferError.invalid("cyclic revision ancestry")
        }
        guard !heads.contains(where: { $0.covers(revision) }) else { return }
        var staged = self
        staged.heads.removeAll { revision.covers($0) }
        staged.heads.append(revision)
        staged.heads.sort { $0.id < $1.id }
        guard staged.heads.count <= 128, staged.observed.count <= 128 else { throw TransferError.invalid("too many replica authors") }
        self = staged
    }
    public mutating func merge(_ other: Self, now: Date = .now) throws {
        var staged = self
        for head in other.heads { try staged.receive(head, now: now) }
        self = staged
    }
    @discardableResult
    public mutating func write(_ value: Data?, author: String, counter: UInt64, now: Date = .now) throws -> ReplicaRevision {
        let clock = max(Int64(now.timeIntervalSince1970 * 1000), (heads.map(\.logicalMilliseconds).max() ?? 0) + 1)
        let revision = ReplicaRevision(author: author, counter: counter, observed: observed,
                                       logicalMilliseconds: clock, value: value)
        try receive(revision, now: now)
        return revision
    }
}
