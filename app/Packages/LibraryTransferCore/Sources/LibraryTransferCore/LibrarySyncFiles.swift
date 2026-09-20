import Foundation
import CryptoKit

public actor LibrarySyncFiles {
    private struct VerifiedStamp: Equatable { var size: Int; var modified: Date? }
    private var verified: [String: VerifiedStamp] = [:]
    public nonisolated let root: URL
    public init(root: URL) { self.root = root }
    public nonisolated func chunkURL(_ hash: String) throws -> URL {
        guard LibraryManifest.validDigest(hash) else { throw TransferError.invalid("invalid chunk identity") }
        return root.appendingPathComponent("chunks").appendingPathComponent(hash)
    }
    public func missing(_ content: LibrarySyncContent) throws -> [AudioChunk] {
        try content.validate()
        return try content.chunks.filter { !(try contains($0)) }
    }
    public func contains(_ chunk: AudioChunk) throws -> Bool {
        let url = try chunkURL(chunk.sha256)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, values.fileSize == chunk.byteCount else { return false }
        let stamp = VerifiedStamp(size: chunk.byteCount, modified: values.contentModificationDate)
        if verified[chunk.sha256] == stamp { return true }
        guard let data = try? TransferFiles.readChunk(at: url, expectedSize: chunk.byteCount),
              TransferFiles.digest(data) == chunk.sha256 else { return false }
        verified[chunk.sha256] = stamp
        return true
    }
    public func read(_ chunk: AudioChunk) throws -> Data {
        let data = try TransferFiles.readChunk(at: chunkURL(chunk.sha256), expectedSize: chunk.byteCount)
        guard TransferFiles.digest(data) == chunk.sha256 else {
            verified[chunk.sha256] = nil
            try? FileManager.default.removeItem(at: chunkURL(chunk.sha256))
            throw TransferError.invalid("damaged sync chunk")
        }
        return data
    }
    public func accept(_ data: Data, chunk: AudioChunk) throws {
        guard data.count == chunk.byteCount, data.count <= TransferFiles.chunkSize,
              TransferFiles.digest(data) == chunk.sha256 else { throw TransferError.invalid("sync chunk verification failed") }
        let url = try chunkURL(chunk.sha256)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var directory = root
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        if try contains(chunk) { return }
        try TransferFiles.checkSpace(at: url.deletingLastPathComponent(), required: Int64(data.count))
        try data.write(to: url, options: .atomic)
        let stamp = try url.resourceValues(forKeys: [.contentModificationDateKey])
        verified[chunk.sha256] = VerifiedStamp(size: chunk.byteCount, modified: stamp.contentModificationDate)
    }
    public func prepare(_ file: URL, fileExtension: String = "data") throws -> LibrarySyncContent {
        try TransferFiles.regularFile(file)
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var chunks: [AudioChunk] = [], digest = SHA256(), count: Int64 = 0
        while let data = try handle.read(upToCount: TransferFiles.chunkSize), !data.isEmpty {
            try Task.checkCancellation()
            let chunk = AudioChunk(sha256: TransferFiles.digest(data), byteCount: data.count)
            try accept(data, chunk: chunk); chunks.append(chunk); count += Int64(data.count); digest.update(data: data)
        }
        let content = LibrarySyncContent(sha256: digest.finalize().map { String(format: "%02x", $0) }.joined(), byteCount: count, chunks: chunks, fileExtension: fileExtension)
        try content.validate(); return content
    }
    public func payload(_ data: Data) throws -> LibrarySyncPayload {
        guard data.count <= LibraryArchive.maxManifestBytes else { throw TransferError.invalid("sync record too large") }
        if data.count <= 256 * 1024 { return LibrarySyncPayload(inline: data) }
        var chunks: [AudioChunk] = []
        for offset in stride(from: 0, to: data.count, by: TransferFiles.chunkSize) {
            let part = data.subdata(in: offset..<min(data.count, offset + TransferFiles.chunkSize))
            let chunk = AudioChunk(sha256: TransferFiles.digest(part), byteCount: part.count)
            try accept(part, chunk: chunk); chunks.append(chunk)
        }
        return LibrarySyncPayload(content: LibrarySyncContent(sha256: TransferFiles.digest(data), byteCount: Int64(data.count), chunks: chunks))
    }
    public func resolve(_ payload: LibrarySyncPayload) throws -> Data {
        try payload.validate()
        if let data = payload.inline { return data }
        guard let content = payload.content else { throw TransferError.invalid("missing payload") }
        var data = Data()
        for chunk in content.chunks { data.append(try read(chunk)) }
        guard Int64(data.count) == content.byteCount, TransferFiles.digest(data) == content.sha256 else { throw TransferError.invalid("damaged sync payload") }
        return data
    }
    public func assemble(_ content: LibrarySyncContent, to destination: URL) throws {
        try content.validate()
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw TransferError.invalid("destination already exists") }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TransferFiles.checkSpace(at: destination.deletingLastPathComponent(), required: content.byteCount)
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".partial")
        FileManager.default.createFile(atPath: temporary.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let output = try FileHandle(forWritingTo: temporary)
        do {
            var digest = SHA256()
            for chunk in content.chunks { try Task.checkCancellation(); let data = try read(chunk); digest.update(data: data); try output.write(contentsOf: data) }
            try output.synchronize(); try output.close()
            guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == content.sha256 else { throw TransferError.invalid("assembled content digest differs") }
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch { try? output.close(); throw error }
    }
    public func diskUsage() throws -> Int64 {
        guard let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey], options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in iterator {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values.isRegularFile == true { total += Int64(values.fileSize ?? 0) }
        }
        return total
    }
    public func clear() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        verified = [:]
    }
    public func cleanWorkspaces() throws {
        for name in ["pins", "assembled"] {
            let url = root.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
    }
}
