import Foundation
import CryptoKit

/// The only producer entry point. Disabled calls do not evaluate payloads or
/// dispatch work. All filesystem state belongs to the serial writer queue.
final class DiagnosticRecorder: @unchecked Sendable {
    static let preferenceKey = "diagnosticLoggingEnabled"
    static let shared = DiagnosticRecorder()
    static let budget = 25 * 1_024 * 1_024
    typealias Payload = (String?, String?, String?, [String: String], Error?)

    let root: URL
    private let defaults: UserDefaults
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "app.listenarc.diagnostics", qos: .utility)
    private var enabled: Bool
    private var generation: UInt64 = 0
    private var pending: [DiagnosticEvent] = []
    private var pendingBytes = 0
    private var scheduled: DispatchWorkItem?
    private var samples: [String: TimeInterval] = [:]
    private var capture = ""
    private var secret = Data()
    private let launch = UUID().uuidString
    private let started = ProcessInfo.processInfo.systemUptime
    private var sequence: UInt64 = 0
    private var dropped = 0
    private var statusCache = DiagnosticStatus()
    private var segment: URL?
    private var segmentBytes = 0
    private var exportBusy = false
    private var sharedArchive: URL?
    private var pendingTraining = 0
    private var trainingHeads: [String: String] = [:]
    private var priorLaunch = "not_observed"
    var priorLaunchStatus: String { lock.withLock { priorLaunch } }
    private let writeCheck: @Sendable () throws -> Void

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Diagnostics", directoryHint: .isDirectory),
         defaults: UserDefaults = .standard,
         writeCheck: @escaping @Sendable () throws -> Void = {}) {
        self.root = root
        self.defaults = defaults
        self.writeCheck = writeCheck
        enabled = defaults.bool(forKey: Self.preferenceKey)
        if enabled { writer.sync { openCapture() } }
    }

    var isEnabled: Bool { lock.withLock { enabled } }

    func setEnabled(_ value: Bool) {
        // Serialize control operations separately from the producer lock.
        lock.withLock {
            enabled = false
            generation &+= 1
            dropped += pending.count
            pending.removeAll(keepingCapacity: false)
            pendingBytes = 0
            scheduled?.cancel()
            scheduled = nil
            samples.removeAll()
        }
        writer.sync {
            defaults.set(value, forKey: Self.preferenceKey)
            if value { openCapture() }
            else if FileManager.default.fileExists(atPath: root.path) {
                try? JSONEncoder().encode(["dropped": lock.withLock { dropped }])
                    .write(to: root.appending(path: "status.json"), options: .atomic)
            }
            statusCache.enabled = value
        }
        lock.withLock { enabled = value }
        if value {
            record("capture.enabled", outcome: "observed") { (nil, nil, nil, [:], nil) }
        }
    }

    private func openCapture() {
        do {
            try Self.privateDirectory(root)
            let lifecycle = root.appending(path: "lifecycle.json")
            if let data = try? Data(contentsOf: lifecycle),
               let previous = try? JSONDecoder().decode([String: String].self, from: data),
               previous["launch"] != launch {
                lock.withLock { priorLaunch = "previous_launch_end_not_observed" }
            }
            try JSONEncoder().encode(["launch": launch, "closure": "unknown"])
                .write(to: lifecycle, options: .atomic)
            let identity = root.appending(path: "identity.json")
            if let data = try? Data(contentsOf: identity),
               let values = try? JSONDecoder().decode([String: String].self, from: data),
               let key = values["secret"].flatMap({ Data(base64Encoded: $0) }),
               let id = values["capture"] {
                lock.withLock { secret = key; capture = id }
            } else {
                let key = Data((0..<32).map { _ in UInt8.random(in: 0...255) })
                let id = UUID().uuidString
                try JSONEncoder().encode(["secret": key.base64EncodedString(), "capture": id]).write(to: identity, options: .atomic)
                lock.withLock { secret = key; capture = id }
            }
            if let data = try? Data(contentsOf: root.appending(path: "status.json")),
               let stored = try? JSONDecoder().decode([String: Int].self, from: data) {
                lock.withLock { dropped = stored["dropped"] ?? 0 }
            }
            try prune()
            refreshStatus()
        } catch { statusCache.warning = DiagnosticRedaction.clean(error.localizedDescription) }
    }

    static func privateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutable.setResourceValues(values)
    }

    func reference(_ value: String) -> String {
        let key = lock.withLock { secret }
        guard !key.isEmpty else { return "unobserved" }
        return HMAC<SHA256>.authenticationCode(for: Data(value.utf8), using: SymmetricKey(data: key))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func record(_ name: String, outcome: String, payload: () -> Payload) {
        let ticket: (UInt64, String)? = lock.withLock { enabled ? (generation, capture) : nil }
        guard let ticket else { return }
        let (episode, operation, parent, fields, error) = payload()
        let event = DiagnosticEvent(
            schema: 1, event: name, eventVersion: 1,
            severity: error != nil || outcome == "failed" ? "error" : "info",
            subsystem: String(name.split(separator: ".").first ?? "app"), build: Diagnostics.buildIdentity,
            id: UUID().uuidString, sequence: 0,
            timestamp: Date(), elapsed: ProcessInfo.processInfo.systemUptime - started,
            launch: launch, capture: ticket.1, operation: operation, parent: parent,
            episode: episode.map(reference), outcome: outcome,
            fields: DiagnosticRedaction.fields(fields), error: error.map { DiagnosticError($0) })
        lock.withLock {
            guard enabled, generation == ticket.0 else { return }
            let important = event.error != nil || !["progress", "observed"].contains(outcome)
            guard pending.count < (important ? 1_024 : 896) else { dropped += 1; return }
            let estimatedBytes = 2_048 + event.fields.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 128 }
                + (event.error == nil ? 0 : 4_096)
            guard pendingBytes + estimatedBytes <= (important ? 1_048_576 : 917_504) else { dropped += 1; return }
            pendingBytes += estimatedBytes
            pending.append(event)
            if scheduled == nil {
                let item = DispatchWorkItem { [weak self] in self?.flushOnWriter() }
                scheduled = item
                writer.asyncAfter(deadline: .now() + 1, execute: item)
            }
            if pending.count == 64 { writer.async { [weak self] in self?.flushOnWriter() } }
        }
    }

    func shouldSample(_ key: String) -> Bool {
        lock.withLock {
            guard enabled else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            if now - (samples[key] ?? -.infinity) < 5 { return false }
            if samples.count >= 1_024 { samples.removeAll(keepingCapacity: true) }
            samples[key] = now
            return true
        }
    }

    func flush() { guard isEnabled else { return }; writer.sync { flushOnWriter() } }
    /// Best effort at runtime loss; never waits for disk on the main actor.
    func requestFlush() {
        guard isEnabled else { return }
        writer.async { [weak self] in self?.flushOnWriter() }
    }

    private func flushOnWriter() {
        let batch: [DiagnosticEvent] = lock.withLock {
            scheduled?.cancel(); scheduled = nil
            guard enabled else { pending.removeAll(); pendingBytes = 0; return [] }
            let values = pending; pending.removeAll(keepingCapacity: true)
            pendingBytes = 0
            return values
        }
        guard !batch.isEmpty else { return }
        do {
            try writeCheck()
            try Self.privateDirectory(root)
            for var event in batch {
                sequence &+= 1; event.sequence = sequence
                var bytes = try Self.encoder.encode(event)
                guard bytes.count <= 16_384 else { lock.withLock { dropped += 1 }; continue }
                bytes.append(10)
                if segment == nil || segmentBytes + bytes.count > 2 * 1_024 * 1_024 {
                    segment = root.appending(path: "events-\(UUID().uuidString).jsonl")
                    segmentBytes = 0
                    FileManager.default.createFile(atPath: segment!.path, contents: nil)
                }
                let handle = try FileHandle(forWritingTo: segment!)
                defer { try? handle.close() }
                try handle.seekToEnd(); try handle.write(contentsOf: bytes)
                segmentBytes += bytes.count
            }
            try JSONEncoder().encode(["dropped": lock.withLock { dropped }])
                .write(to: root.appending(path: "status.json"), options: .atomic)
            try prune()
            refreshStatus()
        } catch {
            lock.withLock { dropped += batch.count }
            statusCache.warning = DiagnosticRedaction.clean(error.localizedDescription)
        }
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        encoder.outputFormatting = [.sortedKeys]; return encoder
    }

    private func files() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey])
            .filter { $0.lastPathComponent.hasPrefix("events-") || $0.lastPathComponent.hasPrefix("training-") || $0.lastPathComponent.hasPrefix("context-") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func prune() throws {
        let values = try files().map { url in
            (url, try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]))
        }.sorted { ($0.1.contentModificationDate ?? .distantPast) < ($1.1.contentModificationDate ?? .distantPast) }
        var total = values.reduce(0) { $0 + ($1.1.fileSize ?? 0) }
        var remaining = values.count
        for (url, info) in values where remaining > 1_800 || total > Self.budget || (info.contentModificationDate ?? .distantPast) < Date().addingTimeInterval(-7 * 86_400) {
            try FileManager.default.removeItem(at: url)
            remaining -= 1
            total -= info.fileSize ?? 0
            if segment == url { segment = nil; segmentBytes = 0 }
            statusCache.warning = "Retention removed older records; referenced context may be incomplete."
        }
    }

    private func refreshStatus() {
        let values = (try? files()) ?? []
        statusCache.trainingRecords = values.filter { $0.lastPathComponent.hasPrefix("training-") }.count
        statusCache.bytes = 0
        statusCache.first = nil; statusCache.last = nil
        for url in values {
            let info = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey])
            statusCache.bytes += info?.fileSize ?? 0
            if let date = info?.contentModificationDate {
                let first = info?.creationDate ?? date
                statusCache.first = min(statusCache.first ?? first, first)
                statusCache.last = max(statusCache.last ?? date, date)
            }
        }
    }

    func status() -> DiagnosticStatus {
        writer.sync {
            // Explicit Settings access may inspect retained metadata while off.
            refreshStatus()
            if !isEnabled, let data = try? Data(contentsOf: root.appending(path: "status.json")),
               let values = try? JSONDecoder().decode([String: Int].self, from: data) {
                lock.withLock { dropped = max(dropped, values["dropped"] ?? 0) }
            }
            var value = statusCache
            value.enabled = isEnabled; value.dropped = lock.withLock { dropped }
            return value
        }
    }

    func deleteAll() throws {
        setEnabled(false)
        try writer.sync {
            if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
            segment = nil; segmentBytes = 0; statusCache = DiagnosticStatus()
            sharedArchive = nil; trainingHeads.removeAll()
            lock.withLock { capture = ""; secret = Data(); dropped = 0 }
        }
    }

    func storeTraining(_ record: DiagnosticTrainingRecord) {
        let ticket: UInt64? = lock.withLock {
            guard enabled else { return nil }
            guard pendingTraining < 8 else { dropped += 1; return nil }
            pendingTraining += 1
            return generation
        }
        guard let ticket else { return }
        writer.async { [weak self] in
            guard let self else { return }
            defer { self.lock.withLock { self.pendingTraining -= 1 } }
            guard self.lock.withLock({ self.enabled && self.generation == ticket }) else { return }
            do {
                var record = record
                try self.writeCheck()
                self.sequence &+= 1; record.sequence = self.sequence; record.launch = self.launch
                record.previous = self.trainingHeads[record.subject]
                let context = try Self.encoder.encode(DiagnosticTrainingContext(transcript: record.transcript, predictions: record.predictions))
                guard context.count < 256 * 1_024 else { throw DiagnosticExportError.oversized }
                let contextName = "context-\(record.episode)-\(DiagnosticRedaction.digest(context)).json"
                record.contextReference = contextName
                record.transcript = []; record.predictions = []
                let data = try Self.encoder.encode(record)
                guard data.count < 256 * 1_024 else { throw DiagnosticExportError.oversized }
                try Self.privateDirectory(self.root)
                let contextURL = self.root.appending(path: contextName)
                if !FileManager.default.fileExists(atPath: contextURL.path) {
                    try context.write(to: contextURL, options: .atomic)
                } else {
                    try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: contextURL.path)
                }
                try data.write(to: self.root.appending(path: "training-\(record.id).json"), options: .atomic)
                if self.trainingHeads.count > 1_024 { self.trainingHeads.removeAll() }
                self.trainingHeads[record.subject] = record.id
                try self.prune()
            } catch {
                self.lock.withLock { self.dropped += 1 }
                self.statusCache.warning = "Training context was not captured."
            }
        }
    }

    func eraseTraining(episode: String) {
        Diagnostics.emit("annotation.episode_deleted", episode: episode)
        // Explicit deletion of user content is allowed even while capture is off.
        writer.async { [weak self] in
            guard let self else { return }
            if self.lock.withLock({ self.secret.isEmpty }),
               let bytes = try? Data(contentsOf: self.root.appending(path: "identity.json")),
               let values = try? JSONDecoder().decode([String: String].self, from: bytes),
               let key = values["secret"].flatMap({ Data(base64Encoded: $0) }) {
                self.lock.withLock { self.secret = key }
            }
            let ref = self.reference(episode)
            for url in (try? self.files()) ?? [] where url.lastPathComponent.hasPrefix("training-") {
                if let data = try? Data(contentsOf: url),
                   let record = try? Self.decoder.decode(DiagnosticTrainingRecord.self, from: data), record.episode == ref {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            for url in (try? self.files()) ?? [] where url.lastPathComponent.hasPrefix("context-\(ref)-") {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: string) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: string) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid date")
            }
            return date
        }
        return decoder
    }

    func export(since: Date?, training: Bool, legacy: [DiagnosticTrainingRecord] = [],
                exportContext: [String: String] = [:],
                cancellation: DiagnosticCancellation) throws -> URL {
        let snapshot: (URL, [URL], DiagnosticStatus, Int) = try writer.sync {
            guard !exportBusy, sharedArchive == nil else { throw DiagnosticExportError.busy }
            flushOnWriter(); try prune()
            let exports = root.appending(path: "exports", directoryHint: .isDirectory)
            try Self.privateDirectory(exports)
            // Only an explicit export removes previously app-owned staging.
            for url in try FileManager.default.contentsOfDirectory(at: exports, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: url)
            }
            let directory = exports.appending(path: ".snapshot-\(UUID().uuidString)", directoryHint: .isDirectory)
            try Self.privateDirectory(directory)
            do {
                var copies: [URL] = []
                for source in try files() {
                    try cancellation.check()
                    let target = directory.appending(path: source.lastPathComponent)
                    try FileManager.default.copyItem(at: source, to: target)
                    copies.append(target)
                }
                exportBusy = true
                return (directory, copies, statusCache, lock.withLock { dropped })
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
        // Archive encoding/CRC runs outside the writer: capture and disable
        // never wait for the potentially expensive archive assembly.
        defer {
            try? FileManager.default.removeItem(at: snapshot.0)
            writer.sync { exportBusy = false }
        }
        let url = try DiagnosticExport.write(files: snapshot.1, directory: snapshot.0.deletingLastPathComponent(), since: since,
            includeTraining: training, legacy: legacy, status: snapshot.2,
            dropped: snapshot.3, snapshot: exportContext, cancellation: cancellation)
        writer.sync { sharedArchive = url }
        return url
    }

    func releaseExport() {
        writer.sync {
            if let sharedArchive { try? FileManager.default.removeItem(at: sharedArchive) }
            sharedArchive = nil
        }
    }

    func prepareReferencesForExport() { writer.sync { openCapture() } }
}
