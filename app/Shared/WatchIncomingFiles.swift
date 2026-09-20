import Foundation

/// A metadata sidecar makes a delivered file recoverable after WCSession's
/// callback returns, even if the app exits before its library index commits.
struct WatchIncomingFiles: Sendable {
    let root: URL
    static let shared = WatchIncomingFiles(root: URL.documentsDirectory.appending(path: "Incoming"))
    struct Delivery: Sendable {
        var episode: WatchEpisode
        var audio: URL
        var directory: URL
    }

    func stage(_ episode: WatchEpisode, from source: URL) throws -> Delivery {
        guard episode.isValid else { throw CocoaError(.coderInvalidValue) }
        let directory = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try JSONEncoder().encode(episode).write(to: directory.appendingPathComponent("metadata.json"), options: .atomic)
            let audio = directory.appendingPathComponent(episode.fileName)
            try FileManager.default.moveItem(at: source, to: audio)
            return Delivery(episode: episode, audio: audio, directory: directory)
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }

    func recover(limit: Int = 8) -> [Delivery] {
        var result: [Delivery] = []
        let directories = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
        for directory in directories.sorted(by: { $0.path < $1.path }) {
            guard result.count < limit else { break }
            guard UUID(uuidString: directory.lastPathComponent) != nil,
                  (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else { continue }
            let metadata = directory.appendingPathComponent("metadata.json")
            guard let info = try? metadata.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? Int.max) <= 256_000,
                  let data = try? Data(contentsOf: metadata), let episode = try? JSONDecoder().decode(WatchEpisode.self, from: data), episode.isValid else { continue }
            let audio = directory.appendingPathComponent(episode.fileName)
            guard let values = try? audio.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0 else { continue }
            result.append(Delivery(episode: episode, audio: audio, directory: directory))
        }
        return result
    }
}
