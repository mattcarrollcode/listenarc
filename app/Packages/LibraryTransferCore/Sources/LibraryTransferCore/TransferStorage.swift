import Foundation

/// Owns only transfer workspaces. Saved backups are never aged out, and links
/// are never followed while accounting for or removing temporary sessions.
public struct TransferStorage: Sendable {
    public let root: URL
    public init(root: URL) { self.root = root }

    public struct Usage: Equatable, Sendable {
        public var backupBytes: Int64 = 0
        public var temporaryBytes: Int64 = 0
        public var temporarySessions = 0
        public init() {}
    }

    private static let temporaryKinds = ["Export", "ImportAudio", "Imports/Staging"]

    public func usage() throws -> Usage {
        var result = Usage()
        for kind in ["Backups", "Recovery"] {
            for session in try sessions(kind) {
                if isSavedBackup(session, kind: kind) { result.backupBytes += try bytes(in: session) }
                else { result.temporaryBytes += try bytes(in: session); result.temporarySessions += 1 }
            }
        }
        for kind in Self.temporaryKinds {
            for session in try sessions(kind) {
                result.temporaryBytes += try bytes(in: session)
                result.temporarySessions += 1
            }
        }
        return result
    }

    /// Call only while no transfer is active. The age protects resumable work;
    /// the session limit bounds a launch sweep. Explicit cleanup can use .now.
    @discardableResult public func removeTemporary(olderThan cutoff: Date, limit: Int = 32) throws -> Int {
        guard limit > 0 else { return 0 }
        var removed = 0
        for kind in Self.temporaryKinds + ["Backups", "Recovery"] {
            for session in try sessions(kind) {
                guard removed < limit else { return removed }
                guard !isSavedBackup(session, kind: kind) else { continue }
                let values = try session.resourceValues(forKeys: [.contentModificationDateKey])
                guard let date = values.contentModificationDate, date < cutoff else { continue }
                try FileManager.default.removeItem(at: session)
                removed += 1
            }
        }
        return removed
    }

    private func isSavedBackup(_ session: URL, kind: String) -> Bool {
        let name: String
        switch kind {
        case "Backups": name = "ListenArc.listenarcbackup"
        case "Recovery": name = "Before-import.listenarcbackup"
        default: return false
        }
        return FileManager.default.fileExists(atPath: session.appendingPathComponent(name).path)
    }

    private func sessions(_ kind: String) throws -> [URL] {
        // Check every ancestor under root, including Imports, before listing.
        var directory = root
        for component in [""] + kind.split(separator: "/").map(String.init) {
            if !component.isEmpty { directory.appendPathComponent(component) }
            guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
            let values = try directory.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true, values.isDirectory == true else { return [] }
        }
        return try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]).filter {
            let values = try $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return values.isDirectory == true && values.isSymbolicLink != true
        }.sorted { $0.path < $1.path }
    }

    private func bytes(in directory: URL) throws -> Int64 {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        var failure: Error?
        guard let iterator = FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: Array(keys), errorHandler: { _, error in failure = error; return false }) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in iterator {
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true { iterator.skipDescendants(); continue }
            if values.isRegularFile == true { total += Int64(values.fileSize ?? 0) }
        }
        if let failure { throw failure }
        return total
    }
}
