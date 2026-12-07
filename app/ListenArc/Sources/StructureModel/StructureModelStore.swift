import AdDetectionCore
import CoreML
import CryptoKit
import Foundation

/// The encoder's raw per-word logits for the windows finished so far.
struct StructureCheckpoint: Codable, Sendable {
    /// Model, transcript text and duration: any change starts over.
    let key: String
    var windows: Int
    /// `words * kinds` type logits, then one start logit per word.
    var types: [Float]
    var starts: [Float]

    init(key: String, windows: Int, words: Int, kinds: Int) {
        self.key = key
        self.windows = windows
        types = [Float](repeating: .nan, count: words * kinds)
        starts = [Float](repeating: .nan, count: words)
    }

    mutating func set(word: Int, types slice: ArraySlice<Float>, start: Float) {
        let kinds = slice.count
        types.replaceSubrange((word * kinds)..<((word + 1) * kinds), with: slice)
        starts[word] = start
    }
}

/// One episode's checkpoint file in Caches. The system may purge it; the
/// pass then starts again from the first window.
struct StructureCheckpointStore: Sendable {
    let url: URL

    init(episodeID: String) {
        let safe = episodeID.unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) ? String($0) : "_"
        }.joined()
        url = URL.cachesDirectory.appending(path: "StructureCheckpoints", directoryHint: .isDirectory)
            .appending(path: "\(safe).plist")
    }

    func load(key: String, words: Int, kinds: Int) -> StructureCheckpoint? {
        guard let data = try? Data(contentsOf: url),
              let saved = try? PropertyListDecoder().decode(StructureCheckpoint.self, from: data),
              saved.key == key, saved.types.count == words * kinds, saved.starts.count == words else { return nil }
        return saved
    }

    func save(_ checkpoint: StructureCheckpoint) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try encoder.encode(checkpoint).write(to: url, options: .atomic)
        } catch {
            Diagnostics.emit("structure.checkpoint", outcome: "failed", error: error)
        }
    }

    func clear() { try? FileManager.default.removeItem(at: url) }
}

/// Loads the structure model bundled with the app (Resources/StructureModel).
/// The manifest's hashes are checked once per build; the package is compiled
/// once per model and OS build into Caches.
actor StructureModelStore {
    static let shared = StructureModelStore()

    private struct Manifest: Decodable {
        struct File: Decodable { let path: String; let sha256: String }
        let schemaVersion: Int
        let runtime: String
        let artifactID: String
        let files: [String: File]
    }

    private let directory: URL?
    private var cached: StructureModel?
    private static let verifiedKey = "structureModelVerified"

    init(directory: URL? = Bundle.main.url(forResource: "StructureModel", withExtension: nil)) {
        self.directory = directory
    }

    /// The bundled model's artifact ID, read from its manifest without
    /// loading the model.
    nonisolated static func bundledVersion() -> String? {
        guard let url = Bundle.main.url(forResource: "StructureModel", withExtension: nil)?
                .appending(path: "manifest.json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONDecoder().decode(Manifest.self, from: data))?.artifactID
    }

    func model() throws -> StructureModel {
        if let cached { return cached }
        guard let directory else { throw StructureModelError.invalidModel("it is missing from the app") }
        let manifestData = try Data(contentsOf: directory.appending(path: "manifest.json"))
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        guard manifest.schemaVersion == 1, manifest.runtime == "t5gemma2-structure",
              let model = manifest.files["model"], let vocabulary = manifest.files["vocabulary"],
              let merges = manifest.files["merges"], let configuration = manifest.files["configuration"] else {
            throw StructureModelError.invalidModel("unsupported manifest")
        }
        let identity = "\(manifest.artifactID)-\(ResourceDigest.hex(SHA256.hash(data: manifestData)).prefix(12))"
        // Hashing 500 MB takes a moment, and the bundle cannot change within
        // one build, so it happens on the first use after each install.
        let verification = "\(identity)|\(AppVersion.build)|\(AppVersion.commit)"
        if UserDefaults.standard.string(forKey: Self.verifiedKey) != verification {
            for file in [model, vocabulary, merges, configuration] {
                try Task.checkCancellation()
                guard try ResourceDigest.sha256(directory.appending(path: file.path)) == file.sha256 else {
                    throw StructureModelError.invalidModel("\(file.path) does not match its manifest")
                }
            }
            UserDefaults.standard.set(verification, forKey: Self.verifiedKey)
        }
        let config = try JSONDecoder().decode(StructureConfig.self,
                                              from: Data(contentsOf: directory.appending(path: configuration.path)))
        try config.validate()
        let tokenizer = try GemmaTokenizer(vocabularyURL: directory.appending(path: vocabulary.path),
                                           mergesURL: directory.appending(path: merges.path))
        let compiled = try Self.compiled(directory.appending(path: model.path), sha256: model.sha256)
        let loaded = StructureModel(version: manifest.artifactID, identity: identity, config: config,
                                    tokenizer: tokenizer, compiledURL: compiled)
        cached = loaded
        return loaded
    }

    /// Compiling writes a new temporary copy each time, so keep one compiled
    /// model per package hash and OS build (the system may purge it).
    private static func compiled(_ package: URL, sha256: String) throws -> URL {
        let fileManager = FileManager.default
        let root = URL.cachesDirectory.appending(path: "StructureModelCompiled", directoryHint: .isDirectory)
        let os = ProcessInfo.processInfo.operatingSystemVersionString
            .unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
        let name = "\(sha256.prefix(20))-\(os).mlmodelc"
        let target = root.appending(path: name, directoryHint: .isDirectory)
        if fileManager.fileExists(atPath: target.path) { return target }
        let compiled = try MLModel.compileModel(at: package)
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        for stale in (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where stale.lastPathComponent != name {
            try? fileManager.removeItem(at: stale)
        }
        do {
            try fileManager.moveItem(at: compiled, to: target)
        } catch where fileManager.fileExists(atPath: target.path) {
            try? fileManager.removeItem(at: compiled)
        }
        return target
    }
}

/// `text_ads.package.swift_resource_sha256`: a file's SHA-256, or for a
/// directory, every regular file in path order as "/relative" NUL bytes NUL.
enum ResourceDigest {
    static func sha256(_ url: URL, fileManager: FileManager = .default) throws -> String {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw StructureModelError.invalidModel("\(url.lastPathComponent) is missing")
        }
        var digest = SHA256()
        func hashFile(_ file: URL) throws {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            // A pool per chunk keeps a 500 MB file from staying resident.
            while try autoreleasepool(invoking: {
                guard let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty else { return false }
                digest.update(data: chunk)
                return true
            }) {}
        }
        if isDirectory.boolValue {
            let root = url.standardizedFileURL.path
            var files: [URL] = []
            let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey])
            while let child = enumerator?.nextObject() as? URL {
                if try child.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                    files.append(child.standardizedFileURL)
                }
            }
            for file in files.sorted(by: { $0.path < $1.path }) {
                digest.update(data: Data(file.path.dropFirst(root.count).utf8))
                digest.update(data: Data([0]))
                try hashFile(file)
                digest.update(data: Data([0]))
            }
        } else {
            try hashFile(url)
        }
        return hex(digest.finalize())
    }

    static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
