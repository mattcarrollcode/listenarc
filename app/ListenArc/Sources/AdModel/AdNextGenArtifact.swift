import AdDetectionCore
import Foundation

import CryptoKit

/// Optional, content-addressed memory produced by nextgen.corpus_memory.
/// Transcript-derived records stay weak: this type intentionally does not
/// decode sponsor names, ad types, DAI claims, or deterministic identities.
struct AdNextGenRuntimeMemory: Sendable {
    static let manifestName = "memory-manifest.json"
    static let priorsName = "priors.json"
    static let runtimeRetrievalName = "runtime-retrieval.json"
    private static let filenames = [manifestName, priorsName, runtimeRetrievalName]

    let manifestSHA256: String
    let priorSHA256: String
    let retrievalSHA256: String
    private let priorStore: PriorStore
    private let creatives: [WeakCreative]
    private let postings: [String: [Int]]

    struct Context: Sendable {
        let show: String?
        let network: String?
        let feed: String?

        init(show: String? = nil, network: String? = nil, feed: String? = nil) {
            self.show = show
            self.network = network
            self.feed = feed
        }
    }

    /// No memory files means the exact pre-memory runtime. Partial bundles,
    /// unbound bytes, or a malformed seal fail closed.
    static func loadIfPresent(
        from directory: URL,
        declaredAssetHashes: [String: String]
    ) throws -> AdNextGenRuntimeMemory? {
        let present = filenames.map { FileManager.default.fileExists(atPath: directory.appending(path: $0).path) }
        guard present.contains(true) else { return nil }
        guard present.allSatisfy({ $0 }) else { throw AdNextGenMemoryError.invalidContract }

        var data = [String: Data]()
        for name in filenames {
            guard let expected = declaredAssetHashes[name], isSHA256(expected) else {
                throw AdNextGenMemoryError.invalidContract
            }
            let url = directory.appending(path: name)
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            let maximumBytes = name == runtimeRetrievalName ? 8 * 1024 * 1024 : 32 * 1024 * 1024
            guard let size = values.fileSize, size > 0, size <= maximumBytes else {
                throw AdNextGenMemoryError.invalidContract
            }
            let bytes = try Data(contentsOf: url)
            guard digest(bytes) == expected else { throw AdNextGenMemoryError.hashMismatch }
            data[name] = bytes
        }

        let manifestRoot = try CanonicalJSON.parse(data[manifestName]!)
        guard case let .object(fields) = manifestRoot else { throw AdNextGenMemoryError.invalidContract }
        var manifestFields = fields
        guard case let .string(seal)? = manifestFields.removeValue(forKey: "manifest_sha256"),
              isSHA256(seal), digest(CanonicalJSON.data(.object(manifestFields))) == seal else {
            throw AdNextGenMemoryError.hashMismatch
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let manifest = try decoder.decode(MemoryManifest.self, from: data[manifestName]!)
        guard manifest.schema == 1, manifest.kind == "new_corpus_memory",
              manifest.sourceScope == "new_corpus_luna_train_only",
              manifest.labelBasis == "transcript_model_reviewed_weak",
              !manifest.enabledByBuild, manifest.ablationRequired, !manifest.rightsClearanceEstablished,
              ["full_training", "text_repeat_isolated_training"].contains(manifest.view),
              isSHA256(manifest.viewsManifestSha256), isSHA256(manifest.humanTestManifestSha256),
              isSHA256(manifest.priorSha256), isSHA256(manifest.retrievalSha256),
              isSHA256(manifest.runtimeRetrievalSha256) else {
            throw AdNextGenMemoryError.invalidContract
        }

        let priorRoot = try CanonicalJSON.parse(data[priorsName]!)
        let retrievalRoot = try CanonicalJSON.parse(data[runtimeRetrievalName]!)
        guard digest(CanonicalJSON.data(priorRoot)) == manifest.priorSha256,
              digest(CanonicalJSON.data(retrievalRoot)) == manifest.runtimeRetrievalSha256 else {
            throw AdNextGenMemoryError.hashMismatch
        }
        guard hasExactRuntimeProjectionShape(retrievalRoot) else {
            throw AdNextGenMemoryError.invalidContract
        }

        let priors = try decoder.decode(PriorStore.self, from: data[priorsName]!)
        let retrieval = try decoder.decode(RuntimeRetrievalStore.self, from: data[runtimeRetrievalName]!)
        guard priors.schema == 1, retrieval.schema == 1,
              retrieval.kind == "weak_soft_repeat_runtime_projection",
              retrieval.sourceRetrievalSha256 == manifest.retrievalSha256,
              (3...1000).contains(priors.minimumShowObservations),
              priors.decay.isFinite, (0.5...1).contains(priors.decay),
              priors.allProfilesValid,
              priors.showCounts.values.allSatisfy({ $0 >= 0 }),
              priors.networkCounts.values.allSatisfy({ $0 >= 0 }) else {
            throw AdNextGenMemoryError.invalidContract
        }

        let manifestBinding = MemoryBinding(manifest)
        guard manifestBinding.matches(priors.memory), manifestBinding.matches(retrieval.memory),
              priors.memory.breakTruth == false,
              priors.memory.sources.allSatisfy({ $0.isWeakLunaTrainingSource }),
              priors.memory.observations.allSatisfy({ $0.isWeakObservation }),
              retrieval.memory.deterministicReuseAllowed == false,
              retrieval.memory.audioIdentityConfirmed == false,
              retrieval.records.count <= 20_000,
              retrieval.records.allSatisfy({ $0.isWeakTranscriptRecord }) else {
            throw AdNextGenMemoryError.invalidContract
        }

        let creatives = retrieval.records.map(WeakCreative.init)
        var postings = [String: [Int]]()
        for (index, creative) in creatives.enumerated() {
            for gram in creative.grams.sorted() {
                // Bound per-unit candidate work. A common phrase cannot turn
                // an optional lookup into an episode-sized quadratic scan.
                if postings[gram, default: []].count < 256 { postings[gram, default: []].append(index) }
            }
        }
        return AdNextGenRuntimeMemory(
            manifestSHA256: seal,
            priorSHA256: manifest.priorSha256,
            retrievalSHA256: manifest.runtimeRetrievalSha256,
            priorStore: priors,
            creatives: creatives,
            postings: postings)
    }

    /// Add only a bounded repeat score. Weak transcript records can never
    /// assign sponsor/entity identity or ad-type labels.
    func applyingSoftRepeatEvidence(
        to prediction: AdNextGenModelPrediction,
        context: Context?
    ) -> AdNextGenModelPrediction {
        guard let context, !creatives.isEmpty, prediction.units.count == prediction.local.count else {
            return prediction
        }
        let units = prediction.units
        var local = prediction.local
        var left = 0
        var right = 0
        for index in units.indices {
            let lower = units[index].start - 12
            let upper = units[index].end + 12
            while left < units.count, units[left].end < lower { left += 1 }
            right = max(right, index + 1)
            while right < units.count, units[right].start <= upper { right += 1 }
            let window = Array(units[left..<right])
            let grams = Self.trigrams(window.map(\.text).joined(separator: " "))
            guard !grams.isEmpty else { continue }
            var candidateIDs = Set<Int>()
            for gram in grams.sorted() {
                for candidate in postings[gram, default: []] {
                    candidateIDs.insert(candidate)
                    if candidateIDs.count == 512 { break }
                }
                if candidateIDs.count == 512 { break }
            }
            var best = 0.5
            for candidate in candidateIDs.sorted() {
                let creative = creatives[candidate]
                let textScore = Self.jaccard(grams, creative.grams)
                guard textScore >= 0.18 else { continue }
                let audioScore = Self.audioSimilarity(
                    Self.quantizedAudio(window.flatMap(\.audioFingerprint)), creative.audioFingerprint)
                let scope = context.feed != nil && context.feed == creative.feed ? 1.0
                    : context.show != nil && context.show == creative.show ? 0.65 : 0.2
                let score = 0.55 * textScore + 0.30 * audioScore + 0.15 * scope
                // Acoustic-only similarity is not enough; and even a strong
                // lexical repeat contributes at most +0.20 above neutral.
                guard textScore >= 0.35 else { continue }
                best = max(best, min(0.70, 0.50 + 0.20 * max(0, (score - 0.40) / 0.60)))
            }
            let prior = local[index]
            local[index] = NextGenLocalEvidence(
                adness: prior.adness, paidness: prior.paidness, skipability: prior.skipability,
                adStart: prior.adStart, adEnd: prior.adEnd, adType: .unknown, sponsor: nil,
                repeatMatch: max(prior.repeatMatch, best),
                typeScores: ["unknown": 1], entityScores: [:])
        }
        return AdNextGenModelPrediction(units: units, local: local, temporal: prediction.temporal,
                                        version: prediction.version, calibrated: prediction.calibrated)
    }

    /// Centered, deliberately weak candidate-interval prior for the HSMM.
    /// An absent show profile falls through to network and then global.
    func structuralPriorHint(
        start: Double,
        end: Double,
        ordinal: Int,
        episodeDuration: Double,
        context: Context?
    ) -> Double {
        guard let context, start.isFinite, end.isFinite, end > start,
              episodeDuration.isFinite, episodeDuration > 0 else { return 0 }
        let profile = priorStore.profile(show: context.show, network: context.network)
        let positions = profile.positions[String(max(1, ordinal))].flatMap { $0.isEmpty ? nil : $0 }
            ?? profile.positions.values.flatMap { $0 }
        guard !positions.isEmpty, !profile.durations.isEmpty else { return 0 }
        let positionAffinity = Self.gaussianAffinity(start / episodeDuration, values: positions, minimumSigma: 0.04)
        let durationAffinity = Self.gaussianAffinity(log(max(0.1, end - start)),
            values: profile.durations.map { log(max(0.1, $0)) }, minimumSigma: 0.35)
        return ((positionAffinity + durationAffinity) / 2) - 0.5
    }

    func priorScope(show: String?, network: String?) -> String {
        priorStore.scope(show: show, network: network)
    }

    static func canonicalSHA256(_ data: Data) throws -> String {
        digest(CanonicalJSON.data(try CanonicalJSON.parse(data)))
    }

    fileprivate static func isSHA256(_ value: String) -> Bool { isSHA256Hex(value) }

    private static func hasExactRuntimeProjectionShape(_ value: CanonicalJSONValue) -> Bool {
        guard case let .object(root) = value,
              Set(root.keys) == Set(["schema", "kind", "source_retrieval_sha256", "memory", "records"]),
              case let .object(memory)? = root["memory"],
              Set(memory.keys) == Set(["views_manifest_sha256", "view", "human_test_manifest_sha256",
                  "source_scope", "label_basis", "enabled_by_build", "ablation_required",
                  "rights_clearance_established", "deterministic_reuse_allowed", "audio_identity_confirmed"]),
              case let .array(records)? = root["records"] else { return false }
        let recordKeys: Set<String> = ["text", "show", "feed", "audio_fingerprint", "confirmed", "label_basis"]
        return records.allSatisfy { record in
            guard case let .object(fields) = record else { return false }
            return Set(fields.keys) == recordKeys
        }
    }

    private static func gaussianAffinity(_ value: Double, values: [Double], minimumSigma: Double) -> Double {
        guard !values.isEmpty else { return 0.5 }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
            / Double(max(1, values.count - 1))
        let sigma = max(minimumSigma, sqrt(variance))
        return exp(max(-8, -0.5 * pow((value - mean) / sigma, 2)))
    }

    private static func normalizedTokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    private static func trigrams(_ text: String) -> Set<String> {
        let tokens = normalizedTokens(text)
        guard !tokens.isEmpty else { return [] }
        if tokens.count < 3 { return [tokens.joined(separator: " ")] }
        return Set((0...(tokens.count - 3)).map { tokens[$0..<$0 + 3].joined(separator: " ") })
    }

    private static func jaccard(_ left: Set<String>, _ right: Set<String>) -> Double {
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        return Double(left.intersection(right).count) / Double(left.union(right).count)
    }

    private static func quantizedAudio(_ values: [Double]) -> [Int] {
        values.map { max(-127, min(127, Int(($0 * 16).rounded(.toNearestOrEven)))) }
    }

    private static func audioSimilarity(_ left: [Int], _ right: [Int]) -> Double {
        guard !left.isEmpty, !right.isEmpty else { return 0 }
        func resample(_ values: [Int]) -> [Double] {
            guard values.count > 1 else { return Array(repeating: Double(values[0]), count: 32) }
            return (0..<32).map { position in
                Double(values[Int((Double(position) * Double(values.count - 1) / 31).rounded())])
            }
        }
        let a = resample(left), b = resample(right)
        let distance = zip(a, b).reduce(0) { $0 + abs($1.0 - $1.1) } / (32 * 254)
        return max(0, 1 - distance)
    }
}

enum AdNextGenMemoryError: Error, Equatable {
    case invalidContract
    case hashMismatch
}

private struct MemoryManifest: Decodable {
    let schema: Int
    let kind: String
    let sourceScope: String
    let labelBasis: String
    let view: String
    let viewsManifestSha256: String
    let humanTestManifestSha256: String
    let priorSha256: String
    let retrievalSha256: String
    let runtimeRetrievalSha256: String
    let enabledByBuild: Bool
    let ablationRequired: Bool
    let rightsClearanceEstablished: Bool
}

private struct MemoryBinding: Decodable {
    let viewsManifestSha256: String
    let view: String
    let humanTestManifestSha256: String
    let sourceScope: String
    let labelBasis: String
    let enabledByBuild: Bool
    let ablationRequired: Bool
    let rightsClearanceEstablished: Bool
    let breakTruth: Bool?
    let deterministicReuseAllowed: Bool?
    let audioIdentityConfirmed: Bool?

    init(_ manifest: MemoryManifest) {
        viewsManifestSha256 = manifest.viewsManifestSha256
        view = manifest.view
        humanTestManifestSha256 = manifest.humanTestManifestSha256
        sourceScope = manifest.sourceScope
        labelBasis = manifest.labelBasis
        enabledByBuild = manifest.enabledByBuild
        ablationRequired = manifest.ablationRequired
        rightsClearanceEstablished = manifest.rightsClearanceEstablished
        breakTruth = nil
        deterministicReuseAllowed = nil
        audioIdentityConfirmed = nil
    }

    func matches(_ other: any MemoryMetadataFields) -> Bool {
        viewsManifestSha256 == other.viewsManifestSha256 && view == other.view
            && humanTestManifestSha256 == other.humanTestManifestSha256
            && sourceScope == other.sourceScope && labelBasis == other.labelBasis
            && !enabledByBuild && ablationRequired && !rightsClearanceEstablished
            && !other.enabledByBuild && other.ablationRequired && !other.rightsClearanceEstablished
    }
}

private protocol MemoryMetadataFields {
    var viewsManifestSha256: String { get }
    var view: String { get }
    var humanTestManifestSha256: String { get }
    var sourceScope: String { get }
    var labelBasis: String { get }
    var enabledByBuild: Bool { get }
    var ablationRequired: Bool { get }
    var rightsClearanceEstablished: Bool { get }
}

private struct PriorStore: Decodable {
    let schema: Int
    let minimumShowObservations: Int
    let decay: Double
    let shows: [String: PriorProfile]
    let networks: [String: PriorProfile]
    let global: PriorProfile
    let showCounts: [String: Int]
    let networkCounts: [String: Int]
    let memory: PriorMemory

    var allProfilesValid: Bool {
        (Array(shows.values) + Array(networks.values) + [global]).allSatisfy(\.isValid)
    }

    func scope(show: String?, network: String?) -> String {
        if let show, shows[show] != nil, showCounts[show, default: 0] >= minimumShowObservations { return "show" }
        if let network, networks[network] != nil, networkCounts[network, default: 0] > 0 { return "network" }
        return "global"
    }

    func profile(show: String?, network: String?) -> PriorProfile {
        var result = global
        if let network, let profile = networks[network] {
            result = result.merging(profile)
        }
        if let show, shows[show] != nil, showCounts[show, default: 0] >= minimumShowObservations,
           let profile = shows[show] {
            result = result.merging(profile)
        }
        return result
    }
}

private struct PriorProfile: Decodable, Sendable {
    let positions: [String: [Double]]
    let durations: [Double]
    let creativeCounts: [Int]
    let phrases: [String: Int]
    let jingles: [String: Int]
    let introEndPositions: [Double]
    let outroStartPositions: [Double]

    var isValid: Bool {
        positions.allSatisfy { key, values in
            Int(key).map { $0 > 0 } == true && values.allSatisfy { $0.isFinite && (0...1).contains($0) }
        } && durations.allSatisfy { $0.isFinite && $0 > 0 && $0 <= 86_400 }
          && creativeCounts.allSatisfy { $0 > 0 }
          && phrases.values.allSatisfy { $0 >= 0 } && jingles.values.allSatisfy { $0 >= 0 }
          && (introEndPositions + outroStartPositions).allSatisfy { $0.isFinite && (0...1).contains($0) }
    }

    func merging(_ other: PriorProfile) -> PriorProfile {
        var mergedPositions = positions
        for (key, values) in other.positions { mergedPositions[key, default: []].append(contentsOf: values) }
        var mergedPhrases = phrases
        for (key, value) in other.phrases { mergedPhrases[key, default: 0] += value }
        var mergedJingles = jingles
        for (key, value) in other.jingles { mergedJingles[key, default: 0] += value }
        return PriorProfile(positions: mergedPositions, durations: durations + other.durations,
            creativeCounts: creativeCounts + other.creativeCounts, phrases: mergedPhrases, jingles: mergedJingles,
            introEndPositions: introEndPositions + other.introEndPositions,
            outroStartPositions: outroStartPositions + other.outroStartPositions)
    }
}

private struct PriorMemory: Decodable, MemoryMetadataFields {
    let viewsManifestSha256: String
    let view: String
    let humanTestManifestSha256: String
    let sourceScope: String
    let labelBasis: String
    let enabledByBuild: Bool
    let ablationRequired: Bool
    let rightsClearanceEstablished: Bool
    let breakTruth: Bool
    let observations: [PriorObservation]
    let sources: [MemorySource]
}

private struct PriorObservation: Decodable {
    let observation: ObservationValue
    let labelBasis: String
    let breakTruth: Bool
    let creativeCountBasis: String

    var isWeakObservation: Bool {
        labelBasis == "transcript_model_reviewed_weak" && breakTruth == false
            && creativeCountBasis == "authored_span_candidates_not_reviewed_creative_identities"
            && observation.confirmed == false
    }
}

private struct ObservationValue: Decodable { let confirmed: Bool }

private struct MemorySource: Decodable {
    let source: String
    let split: String
    let labelBasis: String
    let audioReviewed: Bool

    var isWeakLunaTrainingSource: Bool {
        source == "luna" && split == "train" && labelBasis == "transcript_model_reviewed_weak"
            && audioReviewed == false
    }
}

private struct RuntimeRetrievalStore: Decodable {
    let schema: Int
    let kind: String
    let sourceRetrievalSha256: String
    let records: [RuntimeRetrievalRecord]
    let memory: RuntimeRetrievalMemory
}

private struct RuntimeRetrievalRecord: Decodable {
    let text: String
    let show: String?
    let feed: String?
    let audioFingerprint: [Int]
    let confirmed: Bool
    let labelBasis: String

    var isWeakTranscriptRecord: Bool {
        text.count <= 2048 && (show.map { $0.count <= 256 } ?? true)
            && (feed.map { $0.count <= 2048 } ?? true)
            && (audioFingerprint.isEmpty || audioFingerprint.count == 32)
            && confirmed == false && labelBasis == "transcript_model_reviewed_weak"
            && audioFingerprint.allSatisfy { (-127...127).contains($0) }
    }
}

private struct RuntimeRetrievalMemory: Decodable, MemoryMetadataFields {
    let viewsManifestSha256: String
    let view: String
    let humanTestManifestSha256: String
    let sourceScope: String
    let labelBasis: String
    let enabledByBuild: Bool
    let ablationRequired: Bool
    let rightsClearanceEstablished: Bool
    let deterministicReuseAllowed: Bool
    let audioIdentityConfirmed: Bool
}

private struct WeakCreative: Sendable {
    let grams: Set<String>
    let show: String?
    let feed: String?
    let audioFingerprint: [Int]

    init(_ record: RuntimeRetrievalRecord) {
        let tokens = record.text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        if tokens.isEmpty { grams = [] }
        else if tokens.count < 3 { grams = [tokens.joined(separator: " ")] }
        else { grams = Set((0...(tokens.count - 3)).map { tokens[$0..<$0 + 3].joined(separator: " ") }) }
        show = record.show
        feed = record.feed
        audioFingerprint = record.audioFingerprint
    }
}

private enum CanonicalJSONValue {
    case object([String: CanonicalJSONValue])
    case array([CanonicalJSONValue])
    case string(String)
    case number(String)
    case bool(Bool)
    case null
}

/// Python sha256_json uses sorted, compact UTF-8 JSON and preserves Python's
/// numeric spellings. This parser canonicalizes keys/strings while retaining
/// each validated JSON number token, including `30.0` versus `30`.
private enum CanonicalJSON {
    static func parse(_ data: Data) throws -> CanonicalJSONValue {
        _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        var parser = Parser(bytes: Array(data))
        let value = try parser.parseValue()
        parser.skipWhitespace()
        guard parser.offset == parser.bytes.count else { throw AdNextGenMemoryError.invalidContract }
        return value
    }

    static func data(_ value: CanonicalJSONValue) -> Data {
        var bytes = [UInt8]()
        append(value, to: &bytes)
        return Data(bytes)
    }

    private static func append(_ value: CanonicalJSONValue, to bytes: inout [UInt8]) {
        switch value {
        case .object(let object):
            bytes.append(123)
            let keys = object.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            for (index, key) in keys.enumerated() {
                if index > 0 { bytes.append(44) }
                appendString(key, to: &bytes)
                bytes.append(58)
                append(object[key]!, to: &bytes)
            }
            bytes.append(125)
        case .array(let array):
            bytes.append(91)
            for (index, element) in array.enumerated() {
                if index > 0 { bytes.append(44) }
                append(element, to: &bytes)
            }
            bytes.append(93)
        case .string(let string): appendString(string, to: &bytes)
        case .number(let number): bytes.append(contentsOf: number.utf8)
        case .bool(let value): bytes.append(contentsOf: (value ? "true" : "false").utf8)
        case .null: bytes.append(contentsOf: "null".utf8)
        }
    }

    private static func appendString(_ value: String, to bytes: inout [UInt8]) {
        bytes.append(34)
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 34: bytes.append(contentsOf: "\\\"".utf8)
            case 92: bytes.append(contentsOf: "\\\\".utf8)
            case 8: bytes.append(contentsOf: "\\b".utf8)
            case 9: bytes.append(contentsOf: "\\t".utf8)
            case 10: bytes.append(contentsOf: "\\n".utf8)
            case 12: bytes.append(contentsOf: "\\f".utf8)
            case 13: bytes.append(contentsOf: "\\r".utf8)
            case 0...31:
                bytes.append(contentsOf: String(format: "\\u%04x", scalar.value).utf8)
            default: bytes.append(contentsOf: String(scalar).utf8)
            }
        }
        bytes.append(34)
    }

    private struct Parser {
        let bytes: [UInt8]
        var offset = 0

        mutating func skipWhitespace() {
            while offset < bytes.count, [9, 10, 13, 32].contains(bytes[offset]) { offset += 1 }
        }

        mutating func parseValue() throws -> CanonicalJSONValue {
            skipWhitespace()
            guard offset < bytes.count else { throw AdNextGenMemoryError.invalidContract }
            switch bytes[offset] {
            case 123: return try parseObject()
            case 91: return try parseArray()
            case 34: return .string(try parseString())
            case 116: try consume("true"); return .bool(true)
            case 102: try consume("false"); return .bool(false)
            case 110: try consume("null"); return .null
            default: return try parseNumber()
            }
        }

        mutating func parseObject() throws -> CanonicalJSONValue {
            offset += 1
            skipWhitespace()
            var fields = [String: CanonicalJSONValue]()
            if consumeIf(125) { return .object(fields) }
            while true {
                skipWhitespace()
                guard offset < bytes.count, bytes[offset] == 34 else { throw AdNextGenMemoryError.invalidContract }
                let key = try parseString()
                skipWhitespace()
                guard consumeIf(58), fields[key] == nil else { throw AdNextGenMemoryError.invalidContract }
                fields[key] = try parseValue()
                skipWhitespace()
                if consumeIf(125) { break }
                guard consumeIf(44) else { throw AdNextGenMemoryError.invalidContract }
            }
            return .object(fields)
        }

        mutating func parseArray() throws -> CanonicalJSONValue {
            offset += 1
            skipWhitespace()
            var values = [CanonicalJSONValue]()
            if consumeIf(93) { return .array(values) }
            while true {
                values.append(try parseValue())
                skipWhitespace()
                if consumeIf(93) { break }
                guard consumeIf(44) else { throw AdNextGenMemoryError.invalidContract }
            }
            return .array(values)
        }

        mutating func parseString() throws -> String {
            let start = offset
            offset += 1
            var escaped = false
            while offset < bytes.count {
                let byte = bytes[offset]
                offset += 1
                if escaped { escaped = false; continue }
                if byte == 92 { escaped = true; continue }
                if byte == 34 {
                    let token = Data(bytes[start..<offset])
                    return try JSONDecoder().decode(String.self, from: token)
                }
            }
            throw AdNextGenMemoryError.invalidContract
        }

        mutating func parseNumber() throws -> CanonicalJSONValue {
            let start = offset
            while offset < bytes.count, ![9, 10, 13, 32, 44, 93, 125].contains(bytes[offset]) { offset += 1 }
            guard offset > start, let number = String(bytes: bytes[start..<offset], encoding: .utf8) else {
                throw AdNextGenMemoryError.invalidContract
            }
            return .number(number)
        }

        mutating func consume(_ value: String) throws {
            let expected = Array(value.utf8)
            guard offset + expected.count <= bytes.count,
                  Array(bytes[offset..<(offset + expected.count)]) == expected else {
                throw AdNextGenMemoryError.invalidContract
            }
            offset += expected.count
        }

        mutating func consumeIf(_ byte: UInt8) -> Bool {
            guard offset < bytes.count, bytes[offset] == byte else { return false }
            offset += 1
            return true
        }
    }
}

private func isSHA256Hex(_ value: String) -> Bool {
    value.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
}

private func isSHA256(_ value: String) -> Bool { isSHA256Hex(value) }

private func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Validation shared by explicit parity runs and the existing release activation
/// transaction. A component export is never sufficient permission to activate.
struct AdNextGenArtifact {
    static let reportName = "export-report.json"
    static func isDeclared(at directory: URL) -> Bool {
        [reportName, "AdNextGenText.mlpackage", "AdNextGenScorer.mlpackage"].contains {
            FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
        }
    }
    let report: NextGenExportReport
    let calibration: [String: NextGenPlattMap]
    let config: AdNextGenModelConfig
    let runtimeMemory: AdNextGenRuntimeMemory?

    init(directory: URL, requireQualified: Bool = false) throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let report = try decoder.decode(NextGenExportReport.self,
            from: Data(contentsOf: directory.appending(path: Self.reportName)))
        guard report.schema == 2, report.featureContract == 2,
              report.textEncoderContract == "center-masked-context-v2",
              report.temporalBackend == "tcn",
              report.outputs == CoreMLAdNextGenModelAdapter.outputNames,
              report.targetContract == nil || ["known-duration-v2", "legacy-unspecified"].contains(report.targetContract!),
              report.targetContract != "known-duration-v2" || report.supportedHeads != nil,
              let assets = report.assetSha256,
              assets["vocab.txt"] != nil, assets["calibration.json"] != nil else {
            throw AdNextGenModelAdapterError.invalidConfiguration
        }
        // Validate every declared asset, including fixtures and qualification,
        // before interpreting it. Only sibling files are allowed in the bundle.
        for (name, hash) in assets {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
                  hash == (try AdModelReleaseLayout.contentSHA256(directory.appending(path: name))) else {
                throw AdModelReleaseError.hashMismatch
            }
        }
        let runtimeMemory = try AdNextGenRuntimeMemory.loadIfPresent(
            from: directory, declaredAssetHashes: assets)
        let packages = ["AdNextGenText.mlpackage", "AdNextGenScorer.mlpackage"]
        guard Set(report.packageSha256.keys) == Set(packages) else {
            // New enabled components require a corresponding Swift adapter.
            throw AdNextGenModelAdapterError.invalidConfiguration
        }
        for name in packages {
            guard report.packageSha256[name] == (try CoreMLAdNextGenModelAdapter.packageSHA256(
                directory.appending(path: name))) else { throw AdModelReleaseError.hashMismatch }
        }
        let calibration = try JSONDecoder().decode(NextGenCalibrationFile.self,
            from: Data(contentsOf: directory.appending(path: "calibration.json"))).maps
        var required = ["local.adness", "local.paidness", "local.skipability", "local.ad_start", "local.ad_end",
                        "temporal.adness", "temporal.paidness", "temporal.ad_start", "temporal.ad_end"]
        if report.supportedHeads?.contains("bridge") == true { required.append("temporal.bridge") }
        if report.temporalSkipability == true { required.append("temporal.skipability") }
        guard required.allSatisfy({ calibration[$0]?.isValid == true }),
              !(try Data(contentsOf: directory.appending(path: "vocab.txt"))).isEmpty else {
            throw AdNextGenModelAdapterError.invalidConfiguration
        }
        var qualified = false
        if report.releaseEligible {
            guard !report.experimental, report.targetContract == "known-duration-v2",
                  report.deliveryStyleSupervision != nil, report.supportedHeads != nil,
                  report.temporalSkipability == true,
                  report.decoderPolicy != nil, report.boundaryPolicy?.enabled == false,
                  report.verificationPolicy != nil, assets["release-gate.json"] != nil else {
                throw AdNextGenModelAdapterError.invalidConfiguration
            }
            // Consume the existing Python release gate, including its device
            // and human-reference checks. Do not infer quality from training basis.
            let gate = try decoder.decode(ReleaseGate.self,
                from: Data(contentsOf: directory.appending(path: "release-gate.json")))
            let manifest = gate.artifactManifest
            guard gate.schema == 1, gate.kind == "nextgen_release_gate",
                  gate.releaseEligible, gate.safeToPromote, gate.releaseBlockers.isEmpty,
                  gate.qualification.deviceQualificationComplete,
                  gate.qualification.simulatorReady, gate.qualification.physicalDeviceReady,
                  manifest.modelVersion == report.modelVersion,
                  manifest.checkpointSha256 == report.checkpointSha256,
                  manifest.backboneFingerprint == report.backboneFingerprint,
                  manifest.checkpointSha256.count == 64, manifest.backboneFingerprint.count == 64,
                  manifest.calibrationSha256 == assets["calibration.json"],
                  manifest.contextSecondsEachSide == report.contextSecondsEachSide,
                  manifest.decoderPolicy == report.decoderPolicy,
                  manifest.boundaryPolicy == report.boundaryPolicy,
                  manifest.verificationPolicy == report.verificationPolicy,
                  manifest.featureContract == 2, manifest.targetContract == report.targetContract,
                  manifest.deliveryStyleSupervision == report.deliveryStyleSupervision,
                  !manifest.deliveryStyleSupervision || (manifest.audioReviewedRecordCount ?? 0) > 0,
                  Set(manifest.supportedHeads) == Set(report.supportedHeads ?? []),
                  manifest.evaluationPassed, manifest.evaluationManifestSha256.count == 64,
                  ["audio_reviewed_gold", "single_reviewer_audio_reviewed"].contains(manifest.evaluationLabelBasis),
                  manifest.priorFingerprint == runtimeMemory?.priorSHA256,
                  manifest.retrievalFingerprint == runtimeMemory?.retrievalSHA256 else {
                throw AdNextGenModelAdapterError.releaseGateFailed(report.labelBasis)
            }
            qualified = true
        }
        let config = AdNextGenModelConfig(
            modelVersion: report.modelVersion, experimental: report.experimental,
            gatePassed: qualified, labelBasis: report.labelBasis,
            contextSecondsEachSide: report.contextSecondsEachSide,
            temporalBackend: report.temporalBackend,
            decoderPolicy: report.decoderPolicy ?? .init(), boundaryPolicy: report.boundaryPolicy ?? .init(),
            // Missing policy on historical component exports means no repair.
            postCutIterations: report.verificationPolicy?.maxIterations ?? 0,
            residualThreshold: report.verificationPolicy?.repairThreshold ?? 0.78,
            postCutEnabled: report.verificationPolicy?.enabled ?? false,
            modelSHA256: report.packageSha256["AdNextGenScorer.mlpackage"],
            priorSHA256: runtimeMemory?.priorSHA256,
            retrievalSHA256: runtimeMemory?.retrievalSHA256,
            targetContract: report.targetContract,
            deliveryStyleSupervision: report.deliveryStyleSupervision ?? false,
            encoderSHA256: report.packageSha256["AdNextGenText.mlpackage"],
            calibrationSHA256: assets["calibration.json"], vocabularySHA256: assets["vocab.txt"],
            qualificationVerified: qualified,
            supportedHeads: report.supportedHeads.map(Set.init) ?? AdNextGenModelConfig.baselineHeads)
        try config.validate()
        guard !requireQualified || config.isReleaseEligible else {
            throw AdNextGenModelAdapterError.releaseGateFailed(report.labelBasis)
        }
        self.report = report
        self.calibration = calibration
        self.config = config
        self.runtimeMemory = runtimeMemory
    }

    private struct ReleaseGate: Decodable {
        let schema: Int
        let kind: String
        let releaseEligible: Bool
        let safeToPromote: Bool
        let releaseBlockers: [String]
        let qualification: Qualification
        let artifactManifest: Manifest

        struct Qualification: Decodable {
            let deviceQualificationComplete: Bool
            let simulatorReady: Bool
            let physicalDeviceReady: Bool
        }
        struct Manifest: Decodable {
            let modelVersion: String
            let checkpointSha256: String
            let backboneFingerprint: String
            let calibrationSha256: String
            let contextSecondsEachSide: Double
            let decoderPolicy: NextGenHSMMDecoder.Policy
            let boundaryPolicy: NextGenBoundaryRefiner.Policy
            let verificationPolicy: NextGenExportReport.VerificationPolicy
            let featureContract: Int
            let targetContract: String
            let deliveryStyleSupervision: Bool
            let audioReviewedRecordCount: Int?
            let supportedHeads: [String]
            let evaluationPassed: Bool
            let evaluationManifestSha256: String
            let evaluationLabelBasis: String
            let priorFingerprint: String?
            let retrievalFingerprint: String?
        }
    }
}
