import Foundation
import CryptoKit

struct DiagnosticEvent: Codable, Sendable {
    let schema: Int
    let event: String
    let eventVersion: Int
    let severity: String
    let subsystem: String
    let build: [String: String]
    let id: String
    var sequence: UInt64
    let timestamp: Date
    let elapsed: Double
    let launch: String
    let capture: String
    let operation: String?
    let parent: String?
    let episode: String?
    let outcome: String
    let fields: [String: String]
    let error: DiagnosticError?
}

struct DiagnosticError: Codable, Sendable {
    let domain: String
    let code: Int
    let description: String
    let underlying: [DiagnosticError]

    init(_ error: Error, depth: Int = 0) {
        let ns = error as NSError
        domain = DiagnosticRedaction.clean(ns.domain)
        code = ns.code
        description = DiagnosticRedaction.clean(ns.localizedDescription)
        if depth < 3, let child = ns.userInfo[NSUnderlyingErrorKey] as? Error {
            underlying = [DiagnosticError(child, depth: depth + 1)]
        } else { underlying = [] }
    }
}

enum DiagnosticRedaction {
    private static let patterns = [
        #"(?i)\b(?:https?|file)://[^\s<>\"']+"#,
        #"(?i)\b(?:bearer|basic)\s+[^\s,;]+"#,
        #"(?i)\b(?:token|password|secret|authorization|cookie|api[_-]?key)\s*[:=]\s*[^\s,;]+"#,
        #"(?:/[A-Za-z0-9_.%~+@-]+){2,}[^\s\"']*"#,
        #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#
    ].compactMap { try? NSRegularExpression(pattern: $0) }
    // Messages are bounded BEFORE regex matching. Never serialize userInfo.
    static func clean(_ text: String) -> String {
        var value = String(text.prefix(1_024))
        for pattern in patterns {
            value = pattern.stringByReplacingMatches(in: value,
                range: NSRange(value.startIndex..., in: value), withTemplate: "[redacted]")
        }
        return value
    }

    static func fields(_ values: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for key in values.keys.sorted().prefix(32) {
            let lower = key.lowercased()
            if ["url", "path", "guid", "cookie", "authorization", "query", "text", "title", "token", "password"].contains(where: { lower.contains($0) }) {
                result[key] = "[redacted]"
            } else { result[String(key.prefix(64))] = clean(values[key] ?? "") }
        }
        return result
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct DiagnosticStatus: Sendable {
    var enabled = false
    var bytes = 0
    var records = 0
    var trainingRecords = 0
    var dropped = 0
    var first: Date?
    var last: Date?
    var warning: String?
}

enum Diagnostics {
    @TaskLocal static var recorderOverride: DiagnosticRecorder?
    static var recorder: DiagnosticRecorder { recorderOverride ?? DiagnosticRecorder.shared }
    @TaskLocal static var episode: String?
    @TaskLocal static var operation: String?

    static let buildIdentity: [String: String] = [
        "version": AppVersion.marketing, "build": AppVersion.build,
        "commit": AppVersion.commit, "source": AppVersion.sourceHash
    ]

    static func withAsyncOperation<T: Sendable>(
        _ name: String, body: () async throws -> T
    ) async rethrows -> T {
        guard recorder.isEnabled else { return try await body() }
        let id = UUID().uuidString, parent = operation
        let start = ProcessInfo.processInfo.systemUptime
        return try await $operation.withValue(id) {
            recorder.record(name, outcome: "started") { (episode, id, parent, [:], nil) }
            do {
                let value = try await body()
                emit(name, outcome: "succeeded", fields: ["seconds": "\(ProcessInfo.processInfo.systemUptime - start)"])
                return value
            } catch {
                emit(name, outcome: error is CancellationError ? "canceled" : "failed", error: error)
                throw error
            }
        }
    }

    static func emit(
        _ name: String, outcome: String = "observed",
        episode suppliedEpisode: @autoclosure () -> String? = nil,
        fields: @autoclosure () -> [String: String] = [:],
        error: @autoclosure () -> Error? = nil
    ) {
        recorder.record(name, outcome: outcome) {
            (suppliedEpisode() ?? episode, operation, nil, fields(), error())
        }
    }

    static func sampled(_ name: String, key: String,
                        fields: @autoclosure () -> [String: String]) {
        let recorder = Self.recorder
        guard recorder.shouldSample(name + key) else { return }
        emit(name, fields: fields())
    }

    static func withOperation<T: Sendable>(
        _ name: @autoclosure () -> String, body: @MainActor () async throws -> T
    ) async rethrows -> T {
        guard recorder.isEnabled else { return try await body() }
        let name = name()
        let id = UUID().uuidString
        let parent = operation
        let start = ProcessInfo.processInfo.systemUptime
        return try await $operation.withValue(id) {
            recorder.record(name, outcome: "started") {
                (episode, id, parent, [:], nil)
            }
            do {
                let value = try await body()
                emit(name, outcome: "succeeded", fields: ["seconds": "\(ProcessInfo.processInfo.systemUptime - start)"])
                return value
            } catch {
                emit(name, outcome: error is CancellationError ? "canceled" : "failed", error: error)
                throw error
            }
        }
    }
}

/// Synchronous owner spans also work across async suspension. An unclassified
/// return is deliberately `ended`, never automatically `succeeded`.
final class DiagnosticSpan {
    let name: String
    let id = UUID().uuidString
    let began = ProcessInfo.processInfo.systemUptime
    private init(_ name: String) {
        self.name = name
        Diagnostics.recorder.record(name, outcome: "started") { (Diagnostics.episode, id, Diagnostics.operation, [:], nil) }
    }
    static func begin(_ name: String) -> DiagnosticSpan? {
        guard Diagnostics.recorder.isEnabled else { return nil }
        return DiagnosticSpan(name)
    }
    func end() {
        Diagnostics.recorder.record(name, outcome: "ended") {
            (Diagnostics.episode, id, Diagnostics.operation, ["seconds": "\(ProcessInfo.processInfo.systemUptime - began)"], nil)
        }
    }
}
