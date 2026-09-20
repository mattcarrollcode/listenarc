import AppleArchive
import CryptoKit
import Foundation
import System

/// Apple Encrypted Archive supplies authenticated, bounded streaming encryption.
/// The plaintext is a length-delimited JSON manifest followed by content-addressed
/// chunks in manifest order. It contains no filesystem paths to extract.
public enum LibraryArchive {
    public static let maxManifestBytes = 128 * 1_024 * 1_024
    private static let magic = Data("LISTENARC-BACKUP-1\n".utf8)

    public static func recoveryKey() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
    }
    private static func key(_ value: String) throws -> SymmetricKey {
        guard let data = Data(base64Encoded: value.trimmingCharacters(in: .whitespacesAndNewlines)), data.count == 32 else {
            throw TransferError.invalid("recovery key must be the original 44-character key")
        }
        return SymmetricKey(data: data)
    }

    /// Sources are already pinned immutable copies, keyed by episode ID. Only
    /// the main-actor snapshot owner knows where the original app files live.
    public static func prepare(_ snapshot: LibraryManifest, sources: [String: URL], chunksAt directory: URL,
                               progress: @Sendable (Int64) -> Void = { _ in }) throws -> LibraryManifest {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var manifest = snapshot
        manifest.audio = []
        var transferred: Int64 = 0
        for index in manifest.episodes.indices {
            try Task.checkCancellation()
            guard let oldName = manifest.episodes[index].localFileName else { continue }
            guard let id = manifest.episodes[index].internalID, let url = sources[id] else { throw TransferError.missingAudio }
            try TransferFiles.regularFile(url)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            var chunks: [AudioChunk] = []
            var size: Int64 = 0
            while let data = try handle.read(upToCount: TransferFiles.chunkSize), !data.isEmpty {
                try Task.checkCancellation()
                hash.update(data: data)
                let digest = TransferFiles.digest(data)
                let destination = directory.appendingPathComponent(digest)
                if !FileManager.default.fileExists(atPath: destination.path) {
                    try data.write(to: destination, options: .atomic)
                } else if try TransferFiles.digest(file: destination) != digest {
                    throw TransferError.invalid("staged chunk changed")
                }
                chunks.append(AudioChunk(sha256: digest, byteCount: data.count))
                size += Int64(data.count); transferred += Int64(data.count); progress(transferred)
            }
            guard size > 0 else { throw TransferError.missingAudio }
            let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
            if let previous = manifest.episodes[index].audioSHA256, previous != digest { throw TransferError.missingAudio }
            let ext = URL(fileURLWithPath: oldName).pathExtension.lowercased()
            let safeExtension = ["mp3", "m4a", "mp4", "aac", "wav", "ogg", "flac"].contains(ext) ? ext : "audio"
            manifest.audio.append(PortableAudio(episodeID: id, sha256: digest, byteCount: size, fileExtension: safeExtension, chunks: chunks))
            let oldIdentity = "file:\(oldName):\(manifest.episodes[index].downloadedEnclosureURL ?? manifest.episodes[index].enclosureURL)"
            // Rebind only provenance known to describe these exact pinned bytes.
            try manifest.episodes[index].bindAudioDigest(digest, previousIdentity: oldIdentity)
            manifest.episodes[index].localFileName = manifest.audio.last!.fileName
        }
        try manifest.validate()
        return manifest
    }

    public static func write(_ manifest: LibraryManifest, chunksAt directory: URL, to destination: URL,
                             recoveryKey: String, progress: @Sendable (Int64) -> Void = { _ in }) throws {
        try manifest.validate()
        let encoded = try TransferFiles.encoder().encode(manifest)
        guard encoded.count <= maxManifestBytes else { throw TransferError.invalid("metadata is too large") }
        let encryptionKey = try key(recoveryKey)
        let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".partial")
        defer { try? FileManager.default.removeItem(at: staging) }
        guard let file = ArchiveByteStream.fileStream(path: FilePath(staging.path), mode: .writeOnly,
                                                      options: [.create, .exclusiveCreate], permissions: [.ownerRead, .ownerWrite]) else {
            throw TransferError.invalid("cannot create backup")
        }
        defer { try? file.close() }
        let context = ArchiveEncryptionContext(profile: .hkdf_sha256_aesctr_hmac__symmetric__none,
                                               compressionAlgorithm: .none, compressionBlockSize: TransferFiles.chunkSize)
        try context.setSymmetricKey(encryptionKey)
        guard let stream = ArchiveByteStream.encryptionStream(writingTo: file, encryptionContext: context, threadCount: 1) else {
            throw TransferError.invalid("cannot encrypt backup")
        }
        var closed = false
        defer { if !closed { try? stream.close() } }
        try write(magic, to: stream)
        var length = UInt32(encoded.count).bigEndian
        try withUnsafeBytes(of: &length) { try write(Data($0), to: stream) }
        try write(encoded, to: stream)
        var sent: Int64 = 0
        for chunk in manifest.uniqueChunks {
            try Task.checkCancellation()
            let url = directory.appendingPathComponent(chunk.sha256)
            try TransferFiles.regularFile(url)
            let data = try TransferFiles.readChunk(at: url, expectedSize: chunk.byteCount)
            guard data.count == chunk.byteCount, TransferFiles.digest(data) == chunk.sha256 else {
                throw TransferError.invalid("staged audio failed verification")
            }
            try write(data, to: stream)
            sent += Int64(data.count); progress(sent)
        }
        try stream.close(); closed = true
        try file.close()
        // Rename only the finished, authenticated archive. Never replace another backup.
        try FileManager.default.moveItem(at: staging, to: destination)
    }

    public struct ReadResult: Sendable {
        public let manifest: LibraryManifest
        public let manifestSHA256: String
        public let chunksDirectory: URL
    }

    /// A cancelled import can be retried using the same staging root. Every
    /// retained chunk is reverified; completion requires reading/authenticating
    /// the entire encrypted stream, including its end, even when all files exist.
    public static func read(from source: URL, recoveryKey: String, stagingRoot: URL,
                            progress: @Sendable (Int64) -> Void = { _ in }) throws -> ReadResult {
        let decryptionKey = try key(recoveryKey)
        try TransferFiles.regularFile(source)
        guard let file = ArchiveByteStream.fileStream(path: FilePath(source.path), mode: .readOnly, options: [], permissions: []) else {
            throw TransferError.invalid("cannot read backup")
        }
        defer { try? file.close() }
        guard let context = ArchiveEncryptionContext(from: file),
              context.profile == .hkdf_sha256_aesctr_hmac__symmetric__none else {
            throw TransferError.invalid("unsupported encrypted container")
        }
        try context.setSymmetricKey(decryptionKey)
        guard context.decryptAttributes() else { throw TransferError.wrongKeyOrDamagedArchive }
        guard context.compressionAlgorithm == .none,
              context.compressionBlockSize > 0, context.compressionBlockSize <= TransferFiles.chunkSize else {
            throw TransferError.invalid("unsupported encrypted container")
        }
        guard let stream = ArchiveByteStream.decryptionStream(readingFrom: file, encryptionContext: context, threadCount: 1) else {
            throw TransferError.wrongKeyOrDamagedArchive
        }
        var closed = false
        defer { if !closed { try? stream.close() } }
        do {
            guard try read(magic.count, from: stream) == magic else { throw TransferError.invalid("incorrect format") }
            let lengthBytes = try read(4, from: stream)
            let length = lengthBytes.reduce(0) { ($0 << 8) | Int($1) }
            guard length > 0, length <= maxManifestBytes else { throw TransferError.invalid("metadata exceeds size limit") }
            let encoded = try read(length, from: stream)
            struct Version: Decodable { let version: Int }
            let version = try JSONDecoder().decode(Version.self, from: encoded).version
            guard version == LibraryManifest.currentVersion else { throw TransferError.unsupportedVersion(version) }
            let manifest = try JSONDecoder().decode(LibraryManifest.self, from: encoded)
            try manifest.validate()
            let directory = stagingRoot.appendingPathComponent(manifest.snapshotID.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try TransferFiles.checkSpace(at: directory, required: manifest.audioBytes * 2)
            var received: Int64 = 0
            for chunk in manifest.uniqueChunks {
                try Task.checkCancellation()
                let data = try read(chunk.byteCount, from: stream)
                guard TransferFiles.digest(data) == chunk.sha256 else { throw TransferError.invalid("audio checksum mismatch") }
                let destination = directory.appendingPathComponent(chunk.sha256)
                if FileManager.default.fileExists(atPath: destination.path) {
                    try TransferFiles.regularFile(destination)
                }
                if try !FileManager.default.fileExists(atPath: destination.path) || TransferFiles.digest(file: destination) != chunk.sha256 {
                    try data.write(to: destination, options: .atomic)
                }
                received += Int64(chunk.byteCount); progress(received)
            }
            var byte = [UInt8](repeating: 0, count: 1)
            guard try byte.withUnsafeMutableBytes({ try stream.read(into: $0) }) == 0 else {
                throw TransferError.invalid("unexpected trailing content")
            }
            try stream.close(); closed = true
            return ReadResult(manifest: manifest, manifestSHA256: TransferFiles.digest(encoded), chunksDirectory: directory)
        } catch is CancellationError { throw CancellationError() }
        catch let error as TransferError { throw error }
        catch { throw TransferError.wrongKeyOrDamagedArchive }
    }

    public static func assemble(_ asset: PortableAudio, chunksAt directory: URL, to destination: URL) throws {
        let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".partial")
        guard FileManager.default.createFile(atPath: staging.path, contents: nil) else { throw TransferError.invalid("cannot stage audio") }
        defer { try? FileManager.default.removeItem(at: staging) }
        let file = try FileHandle(forWritingTo: staging)
        defer { try? file.close() }
        var hash = SHA256()
        var length: Int64 = 0
        for chunk in asset.chunks {
            try Task.checkCancellation()
            let path = directory.appendingPathComponent(chunk.sha256)
            try TransferFiles.regularFile(path)
            let data = try TransferFiles.readChunk(at: path, expectedSize: chunk.byteCount)
            guard data.count == chunk.byteCount, TransferFiles.digest(data) == chunk.sha256 else { throw TransferError.invalid("damaged staged chunk") }
            try file.write(contentsOf: data); hash.update(data: data); length += Int64(data.count)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == asset.sha256, length == asset.byteCount else { throw TransferError.invalid("audio checksum mismatch") }
        try file.synchronize(); try file.close()
        try FileManager.default.moveItem(at: staging, to: destination)
    }

    private static func write(_ data: Data, to stream: ArchiveByteStream) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = try stream.write(from: UnsafeRawBufferPointer(rebasing: bytes[offset...]))
                guard count > 0 else { throw TransferError.invalid("short write") }
                offset += count
            }
        }
    }
    private static func read(_ count: Int, from stream: ArchiveByteStream) throws -> Data {
        var result = Data(count: count)
        try result.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < count {
                let size = try stream.read(into: UnsafeMutableRawBufferPointer(rebasing: bytes[offset...]))
                guard size > 0 else { throw TransferError.invalid("truncated backup") }
                offset += size
            }
        }
        return result
    }
}
