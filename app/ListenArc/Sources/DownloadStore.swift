import Foundation

enum DownloadFailure: LocalizedError, Equatable {
    case nonHTTPResponse
    case httpStatus(Int)
    case invalidPartialResponse
    case emptyPayload
    case invalidMedia(String)
    case disk(String)

    var errorDescription: String? {
        switch self {
        case .nonHTTPResponse: "The download did not return an HTTP response."
        case .httpStatus(let status): "The podcast host returned HTTP \(status)."
        case .invalidPartialResponse: "The podcast host returned an invalid partial response."
        case .emptyPayload: "The podcast host returned an empty audio file."
        case .invalidMedia(let type): "The podcast host returned \(type) instead of audio."
        case .disk(let message): "The audio file could not be stored: \(message)"
        }
    }
}

/// Owns validation, staging, replacement, and quarantine for downloaded audio.
/// MIME type is deliberately not an audio-only gate: many podcast CDNs serve
/// valid media as `application/octet-stream`.
enum DownloadStore {
    static func validate(
        response: URLResponse?, payloadSize: Int64, prefix: Data
    ) throws {
        guard let http = response as? HTTPURLResponse else {
            throw DownloadFailure.nonHTTPResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw DownloadFailure.httpStatus(http.statusCode)
        }
        if let contentLength = http.value(forHTTPHeaderField: "Content-Length"),
           let expected = Int64(contentLength), expected >= 0,
           expected != payloadSize {
            throw DownloadFailure.invalidPartialResponse
        }
        if http.statusCode == 206 {
            let range = http.value(forHTTPHeaderField: "Content-Range") ?? ""
            let pattern = /^bytes 0-([0-9]+)\/([0-9]+)$/
            guard let match = range.lowercased().wholeMatch(of: pattern),
                  let last = Int64(match.1), let total = Int64(match.2),
                  total > 0, last == total - 1, payloadSize == total else {
                throw DownloadFailure.invalidPartialResponse
            }
        }
        guard payloadSize > 0 else { throw DownloadFailure.emptyPayload }
        let mime = (http.mimeType ?? "").lowercased()
        if mime == "text/html" || mime == "application/json"
            || mime == "application/xml" || mime == "text/xml" {
            throw DownloadFailure.invalidMedia(mime)
        }
        let head = String(decoding: prefix.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if head.hasPrefix("<!doctype html") || head.hasPrefix("<html")
            || head.hasPrefix("<?xml") || head.hasPrefix("{")
            || head.hasPrefix("[") {
            throw DownloadFailure.invalidMedia(mime.isEmpty ? "markup" : mime)
        }
        if !mime.hasPrefix("audio/"), mime != "video/mp4",
           !hasKnownMediaSignature(prefix) {
            throw DownloadFailure.invalidMedia(mime.isEmpty ? "unknown data" : mime)
        }
    }

    static func isValidCachedFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > 0 else { return false }
        try? handle.seek(toOffset: 0)
        let prefix = (try? handle.read(upToCount: 512)) ?? Data()
        let head = String(decoding: prefix, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !head.hasPrefix("<!doctype html") && !head.hasPrefix("<html")
            && !head.hasPrefix("<?xml") && !head.hasPrefix("{")
            && !head.hasPrefix("[") && hasKnownMediaSignature(prefix)
    }

    static func hasKnownMediaSignature(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: Array("ID3".utf8))
            || bytes.starts(with: Array("RIFF".utf8))
            || bytes.starts(with: Array("OggS".utf8))
            || bytes.starts(with: Array("fLaC".utf8)) { return true }
        if bytes.count >= 2, bytes[0] == 0xff,
           bytes[1] & 0xe0 == 0xe0 { return true } // MPEG/ADTS frame sync
        if bytes.count >= 8,
           String(decoding: bytes[4..<8], as: UTF8.self) == "ftyp" { return true }
        return false
    }

    static func commit(
        temporaryURL: URL,
        response: URLResponse?,
        destinationURL: URL,
        fileManager: FileManager = .default
    ) throws {
        do {
            let values = try temporaryURL.resourceValues(forKeys: [.fileSizeKey])
            let size = Int64(values.fileSize ?? 0)
            let handle = try FileHandle(forReadingFrom: temporaryURL)
            let prefix = try handle.read(upToCount: 512) ?? Data()
            try handle.close()
            try validate(response: response, payloadSize: size, prefix: prefix)
            Diagnostics.emit("download.validate", outcome: "succeeded", fields: ["bytes": "\(size)"])

            try fileManager.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            let staging = destinationURL.deletingLastPathComponent()
                .appending(path: ".staging-\(UUID().uuidString)")
            try fileManager.moveItem(at: temporaryURL, to: staging)
            do {
                if fileManager.fileExists(atPath: destinationURL.path) {
                    if isValidCachedFile(destinationURL) {
                        try? fileManager.removeItem(at: staging)
                        return
                    }
                    let quarantine = destinationURL.deletingLastPathComponent()
                        .appending(path: ".invalid-\(UUID().uuidString)")
                    try fileManager.moveItem(at: destinationURL, to: quarantine)
                    do {
                        try fileManager.moveItem(at: staging, to: destinationURL)
                        try? fileManager.removeItem(at: quarantine)
                    } catch {
                        try? fileManager.moveItem(at: quarantine, to: destinationURL)
                        throw error
                    }
                } else {
                    try fileManager.moveItem(at: staging, to: destinationURL)
                }
            } catch {
                try? fileManager.removeItem(at: staging)
                throw error
            }
        } catch let failure as DownloadFailure {
            Diagnostics.emit("download.commit", outcome: "failed", error: failure)
            throw failure
        } catch {
            Diagnostics.emit("download.commit", outcome: "failed", error: error)
            throw DownloadFailure.disk(error.localizedDescription)
        }
    }
}
