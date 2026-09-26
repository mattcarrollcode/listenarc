import Foundation
import Darwin
import AdDetectionCore

private struct ManifestEpisode: Decodable {
    let slug: String
    let show: String
    let transcript: String
    let durationSec: Double
    let source: String?
    let split: String?
    let tier: String?
}

private struct TranscriptContainer: Decodable {
    let segments: [TranscriptRow]
}

private struct TranscriptRow: Decodable {
    let start: Double
    let end: Double
    let text: String
}

private struct LexicalEpisode: Decodable {
    let slug: String?
    let ads: [LexicalRow]
}

private struct LexicalRow: Decodable {
    let startLine: Int?
    let endLine: Int?
    let startSec: Double
    let endSec: Double
    let openerHits: Int?
    let ctaHits: Int?
    let commercialHits: Int?
    let evidence: [String]?
}

private struct BlockOutput: Encodable {
    let startSec: Double
    let endSec: Double
    let confidence: Int
    let source: String
    let score: Double
    let lineStart: Int?
    let lineEnd: Int?
    let evidence: [String]
}

private struct RejectionOutput: Encodable {
    let startSec: Double
    let endSec: Double
    let reason: String
}

private struct TraceOutput: Encodable {
    let startSec: Double
    let endSec: Double
    let source: String
    let includesLexical: Bool
    let score: Double
    let modelLogOdds: Double
    let priorLogOdds: Double
    let phraseCount: Int
    let accepted: Bool
    let reasons: [String]
    let lineEvidenceCount: Int
    let modelProbabilityCount: Int
}

private struct EpisodeOutput: Encodable {
    let slug: String
    let show: String
    let source: String
    let split: String?
    let tier: String?
    let durationSec: Double
    let transcriptLineCount: Int
    let lexicalCandidateCount: Int
    let blocks: [BlockOutput]
    let rejected: [RejectionOutput]
    let trace: [TraceOutput]
}

private struct ReplayOutput: Encodable {
    let schemaVersion: Int
    let runner: String
    let engineSources: [String]
    let policyVersion: String
    let modelProbabilities: String
    let modelIsCalibrated: Bool
    let emitModelOnly: Bool
    let split: String?
    let episodes: [EpisodeOutput]
}

private enum RunnerError: Error, CustomStringConvertible {
    case usage(String)
    case missing(String)
    case malformed(String)

    var description: String {
        switch self {
        case .usage(let value), .missing(let value), .malformed(let value): return value
        }
    }
}

private struct Arguments {
    let root: URL
    let manifest: URL
    let top100Lexical: URL
    let goldLexical: URL
    let policy: URL
    let output: URL?
    let probabilities: URL?
    let split: String?
    let modelIsCalibrated: Bool
    let emitModelOnly: Bool

    init(arguments: [String]) throws {
        var values: [String: String] = [:]
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            guard argument.hasPrefix("--"), index + 1 < arguments.count else {
                throw RunnerError.usage("expected --key value arguments; got \(argument)")
            }
            values[String(argument.dropFirst(2))] = arguments[index + 1]
            index += 2
        }

        let root = URL(fileURLWithPath: values["root"] ?? FileManager.default.currentDirectoryPath,
                       isDirectory: true).standardizedFileURL
        func resolve(_ key: String, _ fallback: String? = nil) throws -> URL {
            guard let value = values[key] ?? fallback else {
                throw RunnerError.usage("missing --\(key)")
            }
            let path = URL(fileURLWithPath: value)
            return path.isFileURL && path.path.hasPrefix("/")
                ? path.standardizedFileURL
                : root.appendingPathComponent(value).standardizedFileURL
        }
        self.root = root
        // The benchmark corpus these once defaulted to is retired
        // (tag archive/benchmarks); callers pass their own inputs.
        self.manifest = try resolve("manifest")
        self.top100Lexical = try resolve("top100-lexical")
        self.goldLexical = try resolve("gold-lexical")
        self.policy = try resolve("policy", "app/ListenArc/Resources/AdModel/engine-policy.json")
        self.output = try values["output"].map { try resolve("output", $0) }
        self.probabilities = try values["probabilities"].map { try resolve("probabilities", $0) }
        self.split = values["split"]
        let hasProbabilities = self.probabilities != nil
        self.modelIsCalibrated = values["model-calibrated"] == "true" || hasProbabilities
        self.emitModelOnly = values["emit-model-only"] == "true" || hasProbabilities
    }
}

@main
private struct AdEngineW7Main {
    static func main() {
        do {
            let arguments = try Arguments(arguments: Array(CommandLine.arguments.dropFirst()))
            let output = try run(arguments)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(output)
            if let outputURL = arguments.output {
                try FileManager.default.createDirectory(
                    at: outputURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try data.write(to: outputURL)
                print(outputURL.path)
            } else {
                print(String(decoding: data, as: UTF8.self))
            }
        } catch {
            fputs("ad_engine_w7: \(error)\n", stderr)
            Foundation.exit(EXIT_FAILURE)
        }
    }

    private static func run(_ arguments: Arguments) throws -> ReplayOutput {
        let decoder = JSONDecoder()
        let manifestData = try read(arguments.manifest)
        let manifest = try decoder.decode([ManifestEpisode].self, from: manifestData)
        guard !manifest.isEmpty else {
            throw RunnerError.malformed("manifest has no episodes: \(arguments.manifest.path)")
        }
        let top100 = try decoder.decode(
            [String: LexicalEpisode].self, from: read(arguments.top100Lexical))
        let gold = try decoder.decode(
            [String: LexicalEpisode].self, from: read(arguments.goldLexical))
        let policy = try AdEnginePolicy.load(from: arguments.policy)
        let probabilityMap = try arguments.probabilities.map(loadProbabilityMap)

        let modelRoot = arguments.manifest
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        var episodes = [EpisodeOutput]()
        episodes.reserveCapacity(manifest.count)
        let selectedEpisodes = manifest
            .filter { arguments.split == nil || $0.split == arguments.split }
            .sorted(by: { $0.slug < $1.slug })
        guard !selectedEpisodes.isEmpty else {
            throw RunnerError.malformed("no episodes selected for split \(arguments.split ?? "(all)")")
        }
        for episode in selectedEpisodes {
            let transcriptURL = modelRoot
                .appendingPathComponent(episode.transcript)
                .standardizedFileURL
            let transcript = try loadTranscript(from: transcriptURL, slug: episode.slug)
            let lexicalSource = episode.source == "gold" ? gold : top100
            guard let lexicalEpisode = lexicalSource[episode.slug] else {
                throw RunnerError.missing("lexical output for \(episode.slug)")
            }
            let lexicalBlocks = lexicalEpisode.ads.map(makeLexicalBlock)
            let modelProbabilities = try probabilityMap.map { values in
                guard let probabilities = values[episode.slug] else {
                    throw RunnerError.missing("model probabilities for \(episode.slug)")
                }
                return probabilities
            }
            // Production v2 has no calibrated probability release. The
            // default invocation passes nil and false/false; W5's explicit
            // experimental invocation may provide probabilities and opt into
            // model-only emission for scoring the semiCRF path.
            let result = AdEngine.detect(
                transcript: transcript,
                episodeDuration: episode.durationSec,
                lexical: lexicalBlocks,
                modelProbabilities: modelProbabilities,
                policy: policy,
                modelIsCalibrated: arguments.modelIsCalibrated,
                emitModelOnly: arguments.emitModelOnly,
                showTitle: episode.show,
                collectTrace: true)
            episodes.append(EpisodeOutput(
                slug: episode.slug,
                show: episode.show,
                source: episode.source ?? "unknown",
                split: episode.split,
                tier: episode.tier,
                durationSec: episode.durationSec,
                transcriptLineCount: transcript.count,
                lexicalCandidateCount: lexicalBlocks.count,
                blocks: result.blocks.map(makeBlockOutput),
                rejected: result.rejected.map {
                    RejectionOutput(
                        startSec: $0.start,
                        endSec: $0.end,
                        reason: $0.reason.rawValue)
                },
                trace: result.trace.map(makeTraceOutput)))
        }
        return ReplayOutput(
            schemaVersion: 1,
            runner: "Shared production Swift AdEngine replay",
            engineSources: [
                "app/Packages/AdDetectionCore/Sources/AdDetectionCore/DetectionTypes.swift",
                "app/Packages/AdDetectionCore/Sources/AdDetectionCore/AdDetector.swift",
                "app/Packages/AdDetectionCore/Sources/AdDetectionCore/AdRules.swift",
                "app/Packages/AdDetectionCore/Sources/AdDetectionCore/AdEnginePolicy.swift",
                "app/Packages/AdDetectionCore/Sources/AdDetectionCore/AdEngine.swift",
            ],
            policyVersion: policy.policyVersion,
            modelProbabilities: probabilityMap == nil ? "nil" : "provided",
            modelIsCalibrated: arguments.modelIsCalibrated,
            emitModelOnly: arguments.emitModelOnly,
            split: arguments.split,
            episodes: episodes)
    }

    private static func read(_ url: URL) throws -> Data {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw RunnerError.missing(url.path)
        }
        return try Data(contentsOf: url)
    }

    private static func loadTranscript(from url: URL, slug: String) throws -> [TranscriptSegment] {
        let data = try read(url)
        let decoder = JSONDecoder()
        let trimmed = data.drop(while: { $0 == 9 || $0 == 10 || $0 == 13 || $0 == 32 })
        if trimmed.first == UInt8(ascii: "{") {
            // Top-100 transcripts are one JSON object. Gold transcripts are
            // JSONL, whose first line also starts with `{`; only select the
            // container form when the complete document decodes as one.
            if let container = try? decoder.decode(TranscriptContainer.self, from: data) {
                return container.segments.map {
                    TranscriptSegment(start: $0.start, end: $0.end, text: $0.text)
                }
            }
        }
        if trimmed.first == UInt8(ascii: "[") {
            let rows = try decoder.decode([TranscriptRow].self, from: data)
            return rows.map { TranscriptSegment(start: $0.start, end: $0.end, text: $0.text) }
        }
        var result = [TranscriptSegment]()
        for (lineNumber, line) in String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .enumerated() {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            do {
                let row = try decoder.decode(TranscriptRow.self, from: Data(line.utf8))
                result.append(TranscriptSegment(start: row.start, end: row.end, text: row.text))
            } catch {
                throw RunnerError.malformed(
                    "\(slug) transcript line \(lineNumber + 1): \(error)")
            }
        }
        return result
    }

    private static func makeLexicalBlock(_ row: LexicalRow) -> AdDetector.Block {
        AdDetector.Block(
            startLine: row.startLine ?? 0,
            endLine: row.endLine ?? (row.startLine ?? 0),
            startSec: row.startSec,
            endSec: row.endSec,
            openerHits: row.openerHits ?? 0,
            ctaHits: row.ctaHits ?? 0,
            commercialHits: row.commercialHits ?? 0,
            evidence: row.evidence ?? [])
    }

    private static func loadProbabilityMap(_ url: URL) throws -> [String: [Double]] {
        let data = try read(url)
        let object = try JSONSerialization.jsonObject(with: data)
        guard let dictionary = object as? [String: Any] else {
            throw RunnerError.malformed("\(url.path): expected slug probability object")
        }
        var result = [String: [Double]]()
        for (slug, raw) in dictionary {
            if let array = raw as? [Any] {
                result[slug] = try array.map { value in
                    guard let number = value as? NSNumber else {
                        throw RunnerError.malformed("\(url.path): invalid probability for \(slug)")
                    }
                    return number.doubleValue
                }
                continue
            }
            if let map = raw as? [String: Any] {
                let ordered = map.compactMap { key, value -> (Int, Double)? in
                    guard let index = Int(key), let number = value as? NSNumber else { return nil }
                    return (index, number.doubleValue)
                }.sorted { $0.0 < $1.0 }
                guard ordered.count == map.count else {
                    throw RunnerError.malformed("\(url.path): non-index probability map for \(slug)")
                }
                var values = [Double](repeating: 0, count: (ordered.last?.0 ?? -1) + 1)
                for (index, value) in ordered { values[index] = value }
                result[slug] = values
                continue
            }
            throw RunnerError.malformed("\(url.path): invalid probability series for \(slug)")
        }
        return result
    }

    private static func makeBlockOutput(_ block: AdEngineResult.Block) -> BlockOutput {
        BlockOutput(
            startSec: block.start,
            endSec: block.end,
            confidence: block.confidence,
            source: sourceName(block.source),
            score: block.score,
            lineStart: block.lineRange?.lowerBound,
            lineEnd: block.lineRange?.upperBound,
            evidence: block.evidence)
    }

    private static func makeTraceOutput(_ trace: AdEngineResult.Trace) -> TraceOutput {
        TraceOutput(
            startSec: trace.start,
            endSec: trace.end,
            source: sourceName(trace.source),
            includesLexical: trace.includesLexical,
            score: trace.score,
            modelLogOdds: trace.modelLogOdds,
            priorLogOdds: trace.priorLogOdds,
            phraseCount: trace.phraseCount,
            accepted: trace.accepted,
            reasons: trace.reasons,
            lineEvidenceCount: trace.lineEvidence.count,
            modelProbabilityCount: trace.lineEvidence.filter { $0.modelProbability != nil }.count)
    }

    private static func sourceName(_ source: SegmentSource) -> String {
        switch source {
        case .detector: return "lexical"
        case .user: return "user"
        case .model: return "model"
        }
    }
}
