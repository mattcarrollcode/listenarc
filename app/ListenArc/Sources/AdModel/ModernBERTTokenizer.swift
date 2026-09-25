import Foundation
import AdDetectionCore

/// Pinned NFC/ByteLevel BPE, including added tokens and original scalar offsets.
struct ModernBERTTokenizer: Sendable {
    enum Error: Swift.Error, Equatable, Sendable {
        case invalidTokenizer
        case missingSpecialToken(String)
    }
    private struct AddedToken: Decodable, Sendable {
        let id: Int32
        let content: String
        let special: Bool
        let lstrip: Bool
        let rstrip: Bool
        let single_word: Bool
    }
    private struct Pair: Hashable, Sendable { let left: String; let right: String }
    private struct Piece { var symbol: String; var start: Int; var end: Int }
    private let vocabulary: [String: Int32]
    private let ranks: [Pair: Int]
    private let added: [AddedToken]
    private let specials: [String: Int32]
    private let byteMap: [UInt8: String]
    private let expression: NSRegularExpression

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let file = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = file["model"] as? [String: Any], model["type"] as? String == "BPE",
              let vocab = model["vocab"] as? [String: Int], !vocab.isEmpty,
              let rawMerges = model["merges"] as? [Any], !rawMerges.isEmpty,
              let normalizer = file["normalizer"] as? [String: Any], normalizer["type"] as? String == "NFC",
              let pre = file["pre_tokenizer"] as? [String: Any], pre["type"] as? String == "ByteLevel",
              pre["add_prefix_space"] as? Bool == false, pre["use_regex"] as? Bool == true,
              let post = file["post_processor"] as? [String: Any], post["type"] as? String == "TemplateProcessing",
              let template = post["single"] as? [[String: Any]], template.count == 3,
              (template[0]["SpecialToken"] as? [String: Any])?["id"] as? String == "[CLS]",
              (template[1]["Sequence"] as? [String: Any])?["id"] as? String == "A",
              (template[2]["SpecialToken"] as? [String: Any])?["id"] as? String == "[SEP]",
              model["dropout"] is NSNull, model["byte_fallback"] as? Bool != true,
              model["ignore_merges"] as? Bool != true else { throw Error.invalidTokenizer }
        var vocabulary: [String: Int32] = [:]
        for (key, value) in vocab {
            guard let id = Int32(exactly: value) else { throw Error.invalidTokenizer }
            vocabulary[key] = id
        }
        self.vocabulary = vocabulary
        var ranks: [Pair: Int] = [:]
        for (rank, raw) in rawMerges.enumerated() {
            let parts = (raw as? [String]) ?? (raw as? String)?.split(separator: " ", maxSplits: 1).map(String.init) ?? []
            guard parts.count == 2 else { throw Error.invalidTokenizer }
            ranks[Pair(left: parts[0], right: parts[1])] = rank
        }
        self.ranks = ranks
        guard let rawAdded = file["added_tokens"] else { throw Error.invalidTokenizer }
        self.added = try JSONDecoder().decode([AddedToken].self, from: JSONSerialization.data(withJSONObject: rawAdded))
        guard added.allSatisfy({ !$0.content.isEmpty && !$0.single_word && $0.content == $0.content.precomposedStringWithCanonicalMapping }) else { throw Error.invalidTokenizer }
        var special: [String: Int32] = [:]
        for token in added where token.special { special[token.content] = token.id }
        self.specials = special
        guard special["[CLS]"] != nil,
              special["[SEP]"] != nil, special["[PAD]"] != nil else {
            throw Error.missingSpecialToken("[CLS]/[SEP]/[PAD]")
        }
        self.byteMap = Self.makeByteMap()
        // Invalid UTF-8 lead bytes are intentionally absent from this vocab.
        guard byteMap.filter({ $0.key <= 244 && $0.key != 192 && $0.key != 193 })
            .values.allSatisfy({ vocabulary[$0] != nil }) else { throw Error.invalidTokenizer }
        self.expression = try NSRegularExpression(pattern: #"'(?:s|t|re|ve|m|ll|d)| ?\p{L}+| ?\p{N}+| ?[^\s\p{L}\p{N}]+|\s+(?!\S)|\s+"#)
    }
    var clsID: Int32 { specials["[CLS]"]! }
    var sepID: Int32 { specials["[SEP]"]! }
    var padID: Int32 { specials["[PAD]"]! }
    var unknownID: Int32 { specials["[UNK]"] ?? 50280 }
    func encodeWithoutSpecials(_ text: String) -> [Int32] { tokenize(text, addSpecialTokens: false).map(\.id) }
    func encode(_ text: String, maxLength: Int) -> [Int32] {
        guard maxLength >= 2 else { return [] }
        return [clsID] + encodeWithoutSpecials(text).prefix(maxLength - 2) + [sepID]
    }

    func tokenize(_ text: String, addSpecialTokens: Bool = true) -> [ModernBERTToken] {
        let (normalized, offsets) = Self.normalize(text)
        let scalars = Array(normalized.unicodeScalars)
        let contents = added.map { Array($0.content.unicodeScalars) }
        var body: [ModernBERTToken] = []
        var cursor = 0, ordinaryStart = 0
        func ordinary(_ range: Range<Int>) {
            guard !range.isEmpty else { return }
            let string = String(String.UnicodeScalarView(scalars[range]))
            let ns = string as NSString
            var utf16ToScalar = [Int](repeating: 0, count: ns.length + 1)
            var utf16 = 0
            for (i, scalar) in string.unicodeScalars.enumerated() {
                for _ in 0..<scalar.utf16.count { utf16ToScalar[utf16] = i; utf16 += 1 }
            }
            utf16ToScalar[utf16] = range.count
            for match in expression.matches(in: string, range: NSRange(location: 0, length: ns.length)) {
                let begin = range.lowerBound + utf16ToScalar[match.range.location]
                let finish = range.lowerBound + utf16ToScalar[NSMaxRange(match.range)]
                var pieces: [Piece] = []
                for i in begin..<finish {
                    for byte in String(scalars[i]).utf8 {
                        pieces.append(Piece(symbol: byteMap[byte]!, start: offsets[i], end: offsets[i] + 1))
                    }
                }
                for piece in bpe(pieces) {
                    body.append(ModernBERTToken(id: vocabulary[piece.symbol] ?? unknownID, start: piece.start, end: piece.end))
                }
            }
        }
        while cursor < scalars.count {
            var match: Int?
            var contentStart = cursor
            // Special tokens are extracted before normalized added tokens.
            // MASK's lstrip therefore wins over an added run-of-spaces token.
            if scalars[cursor].properties.isWhitespace {
                var next = cursor
                while next < scalars.count && scalars[next].properties.isWhitespace { next += 1 }
                for i in added.indices where added[i].special && added[i].lstrip && next + contents[i].count <= scalars.count {
                    if scalars[next..<(next + contents[i].count)].elementsEqual(contents[i]) {
                        match = i; contentStart = next; break
                    }
                }
            }
            for i in added.indices where cursor + contents[i].count <= scalars.count {
                if contentStart == cursor, scalars[cursor..<(cursor + contents[i].count)].elementsEqual(contents[i]),
                   match == nil || contents[i].count > contents[match!].count { match = i }
            }
            guard let match else { cursor += 1; continue }
            let token = added[match]
            var begin = cursor, finish = contentStart + contents[match].count
            if token.lstrip {
                while begin > ordinaryStart && scalars[begin - 1].properties.isWhitespace { begin -= 1 }
            }
            if token.rstrip {
                while finish < scalars.count && scalars[finish].properties.isWhitespace { finish += 1 }
            }
            ordinary(ordinaryStart..<begin)
            // Literal special tokens have HF special_tokens_mask=0.
            body.append(ModernBERTToken(id: token.id, start: offsets[begin], end: offsets[finish - 1] + 1))
            cursor = finish; ordinaryStart = finish
        }
        ordinary(ordinaryStart..<scalars.count)
        if addSpecialTokens {
            return [ModernBERTToken(id: clsID, start: 0, end: 0, special: true)] + body +
                [ModernBERTToken(id: sepID, start: 0, end: 0, special: true)]
        }
        return body
    }

    private func bpe(_ input: [Piece]) -> [Piece] {
        var pieces = input
        while pieces.count > 1 {
            var best: (rank: Int, index: Int)?
            for i in 0..<(pieces.count - 1) {
                guard let rank = ranks[Pair(left: pieces[i].symbol, right: pieces[i + 1].symbol)] else { continue }
                if best == nil || rank < best!.rank { best = (rank, i) }
            }
            guard let best else { break }
            let i = best.index
            pieces.replaceSubrange(i...(i + 1), with: [Piece(symbol: pieces[i].symbol + pieces[i + 1].symbol,
                start: pieces[i].start, end: pieces[i + 1].end)])
        }
        return pieces
    }

    private static func normalize(_ text: String) -> (String, [Int]) {
        // Track insertion/deletion counts through canonical ordering and
        // composition, then apply tokenizers' sequential replacement offsets.
        // Reordering marks does not reorder their original offset positions.
        struct Unit { var scalar: Unicode.Scalar; var change: Int }
        var decomposed: [Unit] = [], pending: [Unit] = []
        func flush() {
            decomposed += pending.enumerated().sorted {
                let left = $0.element.scalar.properties.canonicalCombiningClass.rawValue
                let right = $1.element.scalar.properties.canonicalCombiningClass.rawValue
                return left == right ? $0.offset < $1.offset : left < right
            }.map(\.element)
            pending.removeAll(keepingCapacity: true)
        }
        for scalar in text.unicodeScalars {
            for (index, part) in String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars.enumerated() {
                if part.properties.canonicalCombiningClass.rawValue == 0 { flush() }
                pending.append(Unit(scalar: part, change: index == 0 ? 0 : 1))
            }
        }
        flush()
        var composed: [Unit] = [], starter: Int?, lastClass: UInt8 = 0
        for unit in decomposed {
            let ccc = unit.scalar.properties.canonicalCombiningClass.rawValue
            if let starter, lastClass == 0 || lastClass < ccc {
                let a = composed[starter].scalar.value, b = unit.scalar.value
                let pair: String
                // Foundation does not consistently compose an already formed
                // Hangul LV syllable with its trailing T scalar.
                if (0xAC00..<0xD7A4).contains(a), (a - 0xAC00) % 28 == 0,
                   (0x11A8..<0x11C3).contains(b) {
                    pair = String(UnicodeScalar(a + b - 0x11A7)!)
                } else {
                    pair = (String(composed[starter].scalar) + String(unit.scalar)).precomposedStringWithCanonicalMapping
                }
                if pair.unicodeScalars.count == 1, let joined = pair.unicodeScalars.first {
                    composed[starter].scalar = joined
                    composed[starter].change += unit.change - 1
                    continue
                }
            }
            if ccc == 0 { starter = composed.count }
            lastClass = ccc
            composed.append(unit)
        }
        var result = "", offsets: [Int] = [], original = 0
        for unit in composed {
            result.unicodeScalars.append(unit.scalar)
            offsets.append(unit.change > 0 ? max(0, original - 1) : original)
            if unit.change <= 0 { original += 1 - unit.change }
        }
        return (result, offsets)
    }
    private static func makeByteMap() -> [UInt8: String] {
        let used = Set(Array(33...126) + Array(161...172) + Array(174...255))
        var map: [UInt8: String] = [:], extra = 0
        for byte in 0...255 {
            map[UInt8(byte)] = String(UnicodeScalar(used.contains(byte) ? byte : 256 + extra)!)
            if !used.contains(byte) { extra += 1 }
        }
        return map
    }
}
