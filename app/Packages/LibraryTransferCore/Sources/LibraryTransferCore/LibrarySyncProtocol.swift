import Foundation

/// One independently mergeable field. The same bytes travel over CloudKit and
/// nearby connections. A transport receipt never creates a new user revision.
public struct LibrarySyncRecord: Codable, Equatable, Sendable {
    public var version = 1
    public var entity: String
    public var field: String
    public var identities: [String]
    public var register: ReplicaRegister
    public init(entity: String, field: String, identities: [String] = [], register: ReplicaRegister) {
        self.entity = entity; self.field = field
        self.identities = Array(Set(identities + [entity])).sorted(); self.register = register
    }
    public var key: String { Self.key(entity: entity, field: field) }
    public static func key(entity: String, field: String) -> String {
        TransferFiles.digest(Data("\(entity)\u{1f}\(field)".utf8))
    }
    public var revision: String { TransferFiles.digest((try? TransferFiles.encoder().encode(self)) ?? Data()) }
    public func validate(now: Date = .now) throws {
        let kinds = ["podcast", "episode", "ad", "chapter", "annotation", "preferences", "statistics", "statistics-baseline"]
        let kind = String(entity.split(separator: ":", maxSplits: 1).first ?? "")
        guard version == 1, kinds.contains(kind), !entity.isEmpty, entity.utf8.count <= 1200,
              !field.isEmpty, field.utf8.count <= 128, identities.count <= 128,
              identities == Array(Set(identities)).sorted(), identities.contains(entity),
              identities.allSatisfy({ $0.utf8.count <= 1200 && $0.split(separator: ":", maxSplits: 1).first == entity.split(separator: ":", maxSplits: 1).first }),
              !register.heads.isEmpty, register.heads.count <= 128 else { throw TransferError.invalid("invalid sync record") }
        var verified = ReplicaRegister()
        for head in register.heads { try verified.receive(head, now: now) }
        guard verified == register else { throw TransferError.invalid("noncanonical sync register") }
    }
}

/// Membership and position are separate: a concurrent move cannot undo a
/// removal, and an explicit re-add receives a new generation.
public struct LibraryQueuePosition: Codable, Equatable, Sendable {
    public var generation: String
    public var time: Double
    public init(generation: String, time: Double) { self.generation = generation; self.time = time }
}

/// A manifest is usable only after every chunk and the assembled file verify.
/// The directory itself is the durable bitmap, shared by both transports.
public struct LibrarySyncContent: Codable, Equatable, Sendable {
    public var sha256: String
    public var byteCount: Int64
    public var chunks: [AudioChunk]
    public var fileExtension: String
    public init(sha256: String, byteCount: Int64, chunks: [AudioChunk], fileExtension: String = "data") {
        self.sha256 = sha256; self.byteCount = byteCount; self.chunks = chunks; self.fileExtension = fileExtension
    }
    public func validate() throws {
        guard LibraryManifest.validDigest(sha256), byteCount > 0, byteCount <= 100 * 1024 * 1024 * 1024,
              !chunks.isEmpty, chunks.count <= 25_600,
              ["data", "mp3", "m4a", "mp4", "aac", "wav", "ogg", "flac", "audio"].contains(fileExtension),
              chunks.allSatisfy({ LibraryManifest.validDigest($0.sha256) && (1...TransferFiles.chunkSize).contains($0.byteCount) }),
              chunks.reduce(Int64(0), { $0 + Int64($1.byteCount) }) == byteCount else {
            throw TransferError.invalid("invalid sync content manifest")
        }
        var lengths: [String: Int] = [:]
        for chunk in chunks {
            if let length = lengths[chunk.sha256], length != chunk.byteCount { throw TransferError.invalid("conflicting chunk size") }
            lengths[chunk.sha256] = chunk.byteCount
        }
    }
}

public struct LibrarySyncInventory: Codable, Equatable, Sendable {
    public var key: String
    public var revision: String
    public init(key: String, revision: String) { self.key = key; self.revision = revision }
}

/// Split a large register (for example a transcript) out of a CloudKit record
/// or a control packet without introducing a different merge representation.
public struct LibrarySyncPayload: Codable, Sendable {
    public var inline: Data?
    public var content: LibrarySyncContent?
    public init(inline: Data) { self.inline = inline }
    public init(content: LibrarySyncContent) { self.content = content }
    public func validate() throws {
        guard (inline != nil) != (content != nil), (inline?.count ?? 0) <= 256 * 1024 else { throw TransferError.invalid("invalid sync payload") }
        try content?.validate()
        guard (content?.byteCount ?? 0) <= Int64(LibraryArchive.maxManifestBytes) else { throw TransferError.invalid("sync record too large") }
    }
}

/// Each author owns its component. Merge by component maximum, never by adding
/// repeated deliveries. Positive and negative totals preserve undo operations.
public struct LibraryStatisticsComponent: Codable, Equatable, Sendable {
    public var positive: [String: Double] = [:]
    public var negative: [String: Double] = [:]
    public init() {}
    public mutating func add(_ delta: Double, day: String) {
        guard delta.isFinite else { return }
        if delta >= 0 { positive[day, default: 0] += delta }
        else { negative[day, default: 0] -= delta }
    }
    public mutating func merge(_ other: Self) throws {
        guard (Array(other.positive.keys) + Array(other.negative.keys)).allSatisfy(Self.validDay),
              (Array(other.positive.values) + Array(other.negative.values)).allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 3660 * 86_400 }),
              other.positive.count <= 3660, other.negative.count <= 3660 else { throw TransferError.invalid("invalid statistics component") }
        positive.merge(other.positive, uniquingKeysWith: max); negative.merge(other.negative, uniquingKeysWith: max)
    }
    private static func validDay(_ value: String) -> Bool {
        let parts = value.split(separator: "-")
        guard value.count == 10, parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1970...9999).contains(year), (1...12).contains(month), (1...31).contains(day) else { return false }
        let calendar = Calendar(identifier: .gregorian)
        let components = DateComponents(year: year, month: month, day: day)
        guard let date = calendar.date(from: components) else { return false }
        let normalized = calendar.dateComponents([.year, .month, .day], from: date)
        return normalized.year == year && normalized.month == month && normalized.day == day
    }
    public static func totals(_ components: [Self]) -> [String: Double] {
        var totals: [String: Double] = [:]
        for component in components {
            for (day, amount) in component.positive { totals[day, default: 0] += amount }
            for (day, amount) in component.negative { totals[day, default: 0] -= amount }
        }
        return totals.mapValues { max(0, $0) }
    }
}
