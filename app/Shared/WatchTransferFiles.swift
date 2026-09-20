import Foundation

/// WCSession may read a file long after enqueueing it. Pin the inode so a
/// redownload or retention cannot replace the bytes described by its metadata.
struct WatchTransferFiles: Sendable {
    let root: URL
    static let shared = WatchTransferFiles(root: URL.applicationSupportDirectory.appending(path: "WatchOutgoing"))

    func pin(_ source: URL) throws -> URL {
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
        let directory = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("audio").appendingPathExtension(source.pathExtension)
        do { try FileManager.default.linkItem(at: source, to: target); return target }
        catch { try? FileManager.default.removeItem(at: directory); throw error }
    }

    func release(_ file: URL) {
        let directory = file.deletingLastPathComponent()
        guard directory.deletingLastPathComponent().standardizedFileURL == root.standardizedFileURL,
              UUID(uuidString: directory.lastPathComponent) != nil else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    func cleanup(keeping files: Set<URL>, now: Date = .now, limit: Int = 32) {
        let active = Set(files.map { $0.deletingLastPathComponent().standardizedFileURL })
        let directories = (try? FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .contentModificationDateKey])) ?? []
        var removed = 0
        for directory in directories {
            guard removed < limit else { return }
            guard !active.contains(directory.standardizedFileURL), UUID(uuidString: directory.lastPathComponent) != nil,
                  let values = try? directory.resourceValues(forKeys: [.isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isSymbolicLink != true, let date = values.contentModificationDate,
                  now.timeIntervalSince(date) > 86_400 else { continue }
            if (try? FileManager.default.removeItem(at: directory)) != nil { removed += 1 }
        }
    }
}
