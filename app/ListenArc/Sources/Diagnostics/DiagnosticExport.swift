import Foundation

enum DiagnosticExportError: LocalizedError {
    case empty, busy, oversized, canceled
    var errorDescription: String? {
        switch self {
        case .empty: "No logs recorded in this range. Enable logging before reproducing the problem."
        case .busy: "An export is already running."
        case .oversized: "Diagnostic data exceeded its safety limit."
        case .canceled: "Export canceled."
        }
    }
}

final class DiagnosticCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var canceled = false
    private var fraction = 0.0
    func cancel() { lock.withLock { canceled = true } }
    func check() throws { if lock.withLock({ canceled }) { throw DiagnosticExportError.canceled } }
    func update(_ value: Double) { lock.withLock { fraction = value } }
    var progress: Double { lock.withLock { fraction } }
}

enum DiagnosticExport {
    struct Manifest: Codable {
        let schema: Int
        let created: Date
        let since: Date?
        let build: String
        let source: String
        let exportContext: [String: String]
        let trainingIncluded: Bool
        let eventCount: Int
        let trainingCount: Int
        let capturedActionCount: Int
        let legacySnapshotCount: Int
        let missingContextCount: Int
        let dropped: Int
        let incompleteRecords: Int
        let files: [String: String]
        let limitations: [String]
    }

    static func write(files: [URL], directory: URL, since: Date?, includeTraining: Bool,
                      legacy: [DiagnosticTrainingRecord], status: DiagnosticStatus,
                      dropped: Int, snapshot: [String: String], cancellation: DiagnosticCancellation) throws -> URL {
        let id = UUID().uuidString
        let staging = directory.appending(path: ".\(id).tmp")
        let result = directory.appending(path: "listenarc-diagnostics-\(Int(Date().timeIntervalSince1970))-\(id).zip")
        defer { try? FileManager.default.removeItem(at: staging) }
        let free = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? 0
        guard free > Int64(DiagnosticRecorder.budget + 2_000_000) else { throw DiagnosticExportError.oversized }
        let zip = try DiagnosticZIP(url: staging)
        defer { zip.close() }
        var hashes: [String: String] = [:]
        var count = 0, trainingCount = 0, incomplete = 0, total = 0
        var capturedActions = 0, legacySnapshots = 0, missingContexts = 0
        let inputs = Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, $0) })
        func add(_ name: String, _ data: Data) throws {
            try cancellation.check()
            guard hashes.count < 2_000 else { throw DiagnosticExportError.oversized }
            total += data.count
            guard total <= DiagnosticRecorder.budget + 2_000_000 else { throw DiagnosticExportError.oversized }
            try zip.add(name, data: data)
            hashes[name] = DiagnosticRedaction.digest(data)
        }
        for (index, file) in files.enumerated() {
            try cancellation.check()
            cancellation.update(Double(index) / Double(max(1, files.count)))
            if file.lastPathComponent.hasPrefix("context-") { continue }
            if !includeTraining && file.lastPathComponent.hasPrefix("training-") { continue }
            let data = try Data(contentsOf: file)
            guard data.count <= 2 * 1_024 * 1_024 else { throw DiagnosticExportError.oversized }
            if file.pathExtension == "jsonl" {
                var output = Data()
                for line in data.split(separator: 10) {
                    if let event = try? DiagnosticRecorder.decoder.decode(DiagnosticEvent.self, from: Data(line)) {
                        if let since, event.timestamp < since { continue }
                        output.append(contentsOf: line); output.append(10); count += 1
                    } else { incomplete += 1 }
                }
                if !output.isEmpty { try add("events/\(file.lastPathComponent)", output) }
                if incomplete > 0 && since == nil {
                    // Preserve interrupted original bytes without presenting them
                    // as validated events. These contain only sanitized events.
                    try add("recovery/\(file.lastPathComponent).raw", data)
                }
            } else if includeTraining, file.lastPathComponent.hasPrefix("training-"),
                      let record = try? DiagnosticRecorder.decoder.decode(DiagnosticTrainingRecord.self, from: data),
                      since == nil || record.timestamp >= since! {
                try add("training/context/\(record.id).json", data); trainingCount += 1
                if record.action == "legacy_snapshot" { legacySnapshots += 1 } else { capturedActions += 1 }
                if record.contextMissing { missingContexts += 1 }
                if let reference = record.contextReference, hashes["training/payload/\(reference)"] == nil,
                   let input = inputs[reference] {
                    try add("training/payload/\(reference)", Data(contentsOf: input))
                }
            }
        }
        if includeTraining {
            for record in legacy {
                try add("training/context/\(record.id).json", DiagnosticRecorder.encoder.encode(record))
                trainingCount += 1
                legacySnapshots += 1
                if record.contextMissing { missingContexts += 1 }
            }
        }
        guard count > 0 || trainingCount > 0 else { throw DiagnosticExportError.empty }
        try add("README.txt", Data("""
        ListenArc diagnostics schema 1. Local capture, explicitly exported by the user.
        Event timestamps are UTC, elapsed/durations are seconds, audio offsets are seconds.
        Opaque references join episodes across this capture, not across deleted captures.
        Training context files contain revisioned manual labels and nearby transcript excerpts.
        Do not treat untouched predictions, legacy snapshots, or incomplete context as confirmed labels.
        A missing operation end is an observation gap, not proof of a crash.
        No audio, authentication data, or full database is included. User notes and training excerpts
        are deliberately included content. Review before sharing.
        Offline: python3 scripts/diagnostics/read_logs.py FILE.zip summary
        Commands: validate, summary, timeline, labels. No network or training is performed.
        """.utf8))
        let manifest = Manifest(schema: 1, created: Date(), since: since,
            build: AppVersion.display, source: AppVersion.sourceHash,
            exportContext: DiagnosticRedaction.fields(snapshot),
            trainingIncluded: includeTraining, eventCount: count, trainingCount: trainingCount,
            capturedActionCount: capturedActions, legacySnapshotCount: legacySnapshots, missingContextCount: missingContexts,
            dropped: dropped, incompleteRecords: incomplete, files: hashes,
            limitations: [status.warning, "Abrupt termination may lose buffered events; no OS-internal scheduler trace.",
                          "Unobserved starts/ends and retained context gaps are not proof of success or failure.",
                          "Annotations describe captured actions only. Changes made while logging was off are unknown; verify labels before training."].compactMap { $0 })
        try zip.add("manifest.json", data: DiagnosticRecorder.encoder.encode(manifest))
        try cancellation.check(); try zip.finish(); zip.close()
        try FileManager.default.moveItem(at: staging, to: result)
        cancellation.update(1)
        return result
    }
}

/// Minimal ZIP32 stored-entry writer: no compression, dependencies, extraction,
/// arbitrary entry names, or network. Bounded diagnostic archives never need ZIP64.
/// Python zipfile interoperability/CRC validation is part of the test suite.
final class DiagnosticZIP {
    private let handle: FileHandle
    private var offset: UInt32 = 0
    private var central = Data()
    private var count: UInt16 = 0
    private var closed = false
    init(url: URL) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        handle = try FileHandle(forWritingTo: url)
    }
    func close() { if !closed { try? handle.close(); closed = true } }
    private func write(_ data: Data) throws { try handle.write(contentsOf: data); offset += UInt32(data.count) }
    func add(_ name: String, data: Data) throws {
        let filename = Data(name.utf8), size = UInt32(data.count), crc = Self.crc(data)
        let start = offset
        var local = Data()
        local.le(UInt32(0x04034b50)); local.le(UInt16(20)); local.le(UInt16(0x800))
        local.le(UInt16(0)); local.le(UInt16(0)); local.le(UInt16(0x21))
        local.le(crc); local.le(size); local.le(size); local.le(UInt16(filename.count)); local.le(UInt16(0))
        local.append(filename); try write(local); try write(data)
        central.le(UInt32(0x02014b50)); central.le(UInt16(20)); central.le(UInt16(20)); central.le(UInt16(0x800))
        central.le(UInt16(0)); central.le(UInt16(0)); central.le(UInt16(0x21))
        central.le(crc); central.le(size); central.le(size); central.le(UInt16(filename.count))
        central.le(UInt16(0)); central.le(UInt16(0)); central.le(UInt16(0)); central.le(UInt16(0)); central.le(UInt32(0)); central.le(start)
        central.append(filename); count += 1
    }
    func finish() throws {
        let start = offset
        try write(central)
        var end = Data(); end.le(UInt32(0x06054b50)); end.le(UInt16(0)); end.le(UInt16(0))
        end.le(count); end.le(count); end.le(UInt32(central.count)); end.le(start); end.le(UInt16(0))
        try write(end); try handle.synchronize()
    }
    static func crc(_ data: Data) -> UInt32 {
        var crc = UInt32.max
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 1 ? 0xedb88320 : 0) }
        }
        return ~crc
    }
}

private extension Data {
    mutating func le<T: FixedWidthInteger>(_ value: T) {
        var value = value.littleEndian
        Swift.withUnsafeBytes(of: &value) { append(contentsOf: $0) }
    }
}
