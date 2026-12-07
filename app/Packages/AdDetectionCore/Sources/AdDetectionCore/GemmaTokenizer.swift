import Foundation

public enum GemmaTokenizerError: Error, Equatable, Sendable {
    case invalidVocabulary
    case invalidMerges
}

/// Gemma's BPE tokenizer, matching Hugging Face `tokenizers` for
/// `google/t5gemma-2-270m-270m` (ids and Unicode-scalar offsets):
/// added tokens are split out of the raw text first (leftmost, longest);
/// every other run has spaces replaced by U+2581 and is merged as one word,
/// lowest merge rank first and leftmost on ties; a scalar outside the
/// vocabulary falls back to its UTF-8 byte tokens.
public final class GemmaTokenizer: Sendable {
    private struct Vocabulary: Decodable {
        let kind: String
        let pieces: [String]
        let added: [[AddedToken]]
        let unk: Int32
        let byteFallback: Bool
        enum CodingKeys: String, CodingKey {
            case kind, pieces, added, unk, byteFallback = "byte_fallback"
        }
    }

    private enum AddedToken: Decodable {
        case content(String)
        case id(Int32)
        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let id = try? container.decode(Int32.self) { self = .id(id) } else { self = .content(try container.decode(String.self)) }
        }
    }

    public let pieces: [String]
    private let unk: Int32
    /// Single-scalar pieces, the BPE's initial symbols.
    private let scalarIDs: [UInt32: Int32]
    private let byteIDs: [Int32]
    /// (left << 32 | right) -> (rank << 32 | result).
    private let merges: [UInt64: UInt64]
    /// Added tokens by first scalar, longest first.
    private let added: [UInt32: [(scalars: [UInt32], id: Int32)]]
    private let byteValues: [Int32: UInt8]

    public init(vocabularyURL: URL, mergesURL: URL) throws {
        let vocabulary = try JSONDecoder().decode(Vocabulary.self, from: Data(contentsOf: vocabularyURL))
        guard vocabulary.kind == "gemma-bpe", vocabulary.byteFallback,
              vocabulary.pieces.indices.contains(Int(vocabulary.unk)) else { throw GemmaTokenizerError.invalidVocabulary }
        pieces = vocabulary.pieces
        unk = vocabulary.unk
        var scalarIDs: [UInt32: Int32] = [:]
        var pieceIDs: [String: Int32] = [:]
        pieceIDs.reserveCapacity(pieces.count)
        for (index, piece) in pieces.enumerated() {
            pieceIDs[piece] = Int32(index)
            let scalars = piece.unicodeScalars
            if scalars.count == 1, let scalar = scalars.first { scalarIDs[scalar.value] = Int32(index) }
        }
        var byteIDs: [Int32] = []
        var byteValues: [Int32: UInt8] = [:]
        for byte in 0...255 {
            guard let id = pieceIDs[String(format: "<0x%02X>", byte)] else { throw GemmaTokenizerError.invalidVocabulary }
            byteIDs.append(id)
            byteValues[id] = UInt8(byte)
        }
        var added: [UInt32: [(scalars: [UInt32], id: Int32)]] = [:]
        for entry in vocabulary.added {
            guard entry.count == 2, case .content(let content) = entry[0], case .id(let id) = entry[1],
                  let first = content.unicodeScalars.first,
                  pieces.indices.contains(Int(id)), pieces[Int(id)] == content else { throw GemmaTokenizerError.invalidVocabulary }
            added[first.value, default: []].append((content.unicodeScalars.map(\.value), id))
        }
        for key in added.keys { added[key]!.sort { $0.scalars.count > $1.scalars.count } }
        let data = try Data(contentsOf: mergesURL)
        guard data.count % 12 == 0 else { throw GemmaTokenizerError.invalidMerges }
        var merges: [UInt64: UInt64] = [:]
        merges.reserveCapacity(data.count / 12)
        try data.withUnsafeBytes { raw in
            let count = data.count / 12
            for rank in 0..<count {
                let left = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: rank * 12, as: Int32.self))
                let right = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: rank * 12 + 4, as: Int32.self))
                let result = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: rank * 12 + 8, as: Int32.self))
                guard [left, right, result].allSatisfy({ $0 >= 0 && Int($0) < vocabulary.pieces.count }) else {
                    throw GemmaTokenizerError.invalidMerges
                }
                let key = UInt64(UInt32(left)) << 32 | UInt64(UInt32(right))
                guard merges.updateValue(UInt64(rank) << 32 | UInt64(UInt32(result)), forKey: key) == nil else {
                    throw GemmaTokenizerError.invalidMerges  // Gemma lists each pair once
                }
            }
        }
        self.scalarIDs = scalarIDs
        self.byteIDs = byteIDs
        self.byteValues = byteValues
        self.merges = merges
        self.added = added
    }

    /// Token ids (original vocabulary) with Unicode-scalar offsets into `text`.
    public func tokenize(_ text: String) -> [ModernBERTToken] {
        let scalars = text.unicodeScalars.map(\.value)
        var tokens: [ModernBERTToken] = []
        var runStart = 0
        var position = 0
        while position < scalars.count {
            if let match = addedToken(in: scalars, at: position) {
                if runStart < position { merge(scalars, runStart..<position, into: &tokens) }
                tokens.append(ModernBERTToken(id: match.id, start: position, end: position + match.length))
                position += match.length
                runStart = position
            } else {
                position += 1
            }
        }
        if runStart < scalars.count { merge(scalars, runStart..<scalars.count, into: &tokens) }
        return tokens
    }

    /// Text for ids, as `tokenizer.decode(..., skip_special_tokens=True)`
    /// does for ordinary pieces: U+2581 becomes a space and byte tokens fuse.
    public func decode(_ ids: [Int32], skipping special: Set<Int32> = []) -> String {
        var bytes: [UInt8] = []
        for id in ids where !special.contains(id) && pieces.indices.contains(Int(id)) {
            if let byte = byteValues[id] {
                bytes.append(byte)
            } else {
                bytes.append(contentsOf: Array(pieces[Int(id)].replacingOccurrences(of: "\u{2581}", with: " ").utf8))
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func addedToken(in scalars: [UInt32], at position: Int) -> (id: Int32, length: Int)? {
        guard let candidates = added[scalars[position]] else { return nil }
        for candidate in candidates where position + candidate.scalars.count <= scalars.count {
            if scalars[position..<(position + candidate.scalars.count)].elementsEqual(candidate.scalars) {
                return (candidate.id, candidate.scalars.count)
            }
        }
        return nil
    }

    private struct Symbol {
        var id: Int32
        var start: Int
        var end: Int
        var previous: Int
        var next: Int
        var alive: Bool
    }

    /// One normalized run, merged as a single BPE word.
    private func merge(_ scalars: [UInt32], _ range: Range<Int>, into tokens: inout [ModernBERTToken]) {
        let space: UInt32 = 0x20, marker: UInt32 = 0x2581
        var symbols: [Symbol] = []
        symbols.reserveCapacity(range.count)
        for position in range {
            let value = scalars[position] == space ? marker : scalars[position]
            if let id = scalarIDs[value] {
                symbols.append(Symbol(id: id, start: position, end: position + 1, previous: symbols.count - 1,
                                      next: symbols.count + 1, alive: true))
            } else {
                let encoded = String(UnicodeScalar(value).map(Character.init) ?? "\u{FFFD}").utf8
                for byte in encoded {
                    symbols.append(Symbol(id: byteIDs[Int(byte)], start: position, end: position + 1,
                                          previous: symbols.count - 1, next: symbols.count + 1, alive: true))
                }
            }
        }
        guard !symbols.isEmpty else { return }
        symbols[symbols.count - 1].next = -1
        var heap = MergeHeap()
        func push(_ index: Int) {
            let next = symbols[index].next
            guard next >= 0 else { return }
            let key = UInt64(UInt32(symbols[index].id)) << 32 | UInt64(UInt32(symbols[next].id))
            if let found = merges[key] {
                heap.push(.init(rank: UInt32(found >> 32), position: index, result: Int32(truncatingIfNeeded: found)))
            }
        }
        for index in symbols.indices { push(index) }
        while let top = heap.pop() {
            let index = top.position
            guard symbols[index].alive else { continue }
            let next = symbols[index].next
            guard next >= 0 else { continue }
            let key = UInt64(UInt32(symbols[index].id)) << 32 | UInt64(UInt32(symbols[next].id))
            guard let found = merges[key], Int32(truncatingIfNeeded: found) == top.result else { continue }
            symbols[index].id = top.result
            symbols[index].end = symbols[next].end
            symbols[next].alive = false
            let after = symbols[next].next
            symbols[index].next = after
            if after >= 0 { symbols[after].previous = index }
            if symbols[index].previous >= 0 { push(symbols[index].previous) }
            push(index)
        }
        var index = 0
        while index >= 0 {
            let symbol = symbols[index]
            tokens.append(ModernBERTToken(id: symbol.id, start: symbol.start, end: symbol.end))
            index = symbol.next
        }
    }
}

/// Min-heap by merge rank, then position (the order `tokenizers` pops).
private struct MergeHeap {
    struct Entry {
        let rank: UInt32
        let position: Int
        let result: Int32
        func precedes(_ other: Entry) -> Bool {
            rank != other.rank ? rank < other.rank : position < other.position
        }
    }

    private var entries: [Entry] = []

    mutating func push(_ entry: Entry) {
        entries.append(entry)
        var child = entries.count - 1
        while child > 0 {
            let parent = (child - 1) / 2
            guard entries[child].precedes(entries[parent]) else { break }
            entries.swapAt(child, parent)
            child = parent
        }
    }

    mutating func pop() -> Entry? {
        guard let first = entries.first else { return nil }
        let last = entries.removeLast()
        if !entries.isEmpty {
            entries[0] = last
            var parent = 0
            while true {
                let left = 2 * parent + 1, right = left + 1
                var smallest = parent
                if left < entries.count && entries[left].precedes(entries[smallest]) { smallest = left }
                if right < entries.count && entries[right].precedes(entries[smallest]) { smallest = right }
                if smallest == parent { break }
                entries.swapAt(parent, smallest)
                parent = smallest
            }
        }
        return first
    }
}
