import Foundation

enum WordPieceError: Error, Equatable, Sendable {
    case vocabularyNotFound
    case invalidVocabulary
    case missingUnknownToken
}

struct WordPiece: Sendable {
    private let vocabulary: [String: Int32]
    private let unknownTokenID: Int32
    private let bertCompatible: Bool

    init(bertCompatible: Bool = false) throws {
        // The app vocabulary is always in the main bundle. Hosted unit tests
        // put their fixtures in the test bundle, which appears in allBundles;
        // loaded frameworks can never own this app resource.
        let bundles = [Bundle.main] + Bundle.allBundles
        guard let url = bundles.compactMap({
            $0.url(forResource: "vocab", withExtension: "txt")
        }).first else {
            throw WordPieceError.vocabularyNotFound
        }
        try self.init(vocabularyURL: url, bertCompatible: bertCompatible)
    }

    init(vocabularyURL: URL, bertCompatible: Bool = false) throws {
        self.bertCompatible = bertCompatible
        guard let text = try? String(contentsOf: vocabularyURL, encoding: .utf8) else {
            throw WordPieceError.invalidVocabulary
        }

        var vocabulary = [String: Int32](minimumCapacity: 30_522)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.last?.isEmpty == true {
            lines.removeLast()
        }
        for (index, line) in lines.enumerated() {
            let token = line.last == "\r" ? String(line.dropLast()) : String(line)
            vocabulary[token] = Int32(index)
        }

        guard let unknownTokenID = vocabulary["[UNK]"] else {
            throw WordPieceError.missingUnknownToken
        }
        self.vocabulary = vocabulary
        self.unknownTokenID = unknownTokenID
    }

    func encode(_ text: String) -> [Int32] {
        guard bertCompatible && text.contains("[") else {
            return basicTokens(in: text).flatMap(wordPieceIDs(for:))
        }
        // Hugging Face's BERT tokenizer recognizes these exact added tokens
        // before lowercasing, even when adjacent to ordinary text.
        let specials = ["[UNK]", "[SEP]", "[PAD]", "[CLS]", "[MASK]"]
        var remaining = text[...]
        var result = [Int32]()
        while !remaining.isEmpty {
            let matches = specials.compactMap { token -> (String, Range<String.Index>)? in
                remaining.range(of: token).map { (token, $0) }
            }
            guard let match = matches.min(by: { $0.1.lowerBound < $1.1.lowerBound }) else {
                result += basicTokens(in: String(remaining)).flatMap(wordPieceIDs(for:))
                break
            }
            result += basicTokens(in: String(remaining[..<match.1.lowerBound])).flatMap(wordPieceIDs(for:))
            result.append(vocabulary[match.0] ?? unknownTokenID)
            remaining = remaining[match.1.upperBound...]
        }
        return result
    }

    private func basicTokens(in text: String) -> [String] {
        let cleanedScalars = text.unicodeScalars.compactMap { scalar -> UnicodeScalar? in
            if isControl(scalar) {
                return nil
            }
            return isWhitespace(scalar) ? " " : scalar
        }
        let lowered = String(String.UnicodeScalarView(cleanedScalars)).lowercased()
        let decomposed = lowered.decomposedStringWithCanonicalMapping
        let normalizedScalars = decomposed.unicodeScalars.filter {
            $0.properties.generalCategory != Unicode.GeneralCategory.nonspacingMark
        }

        var tokens: [String] = []
        var current = ""

        func flushCurrent() {
            guard !current.isEmpty else { return }
            tokens.append(current)
            current.removeAll(keepingCapacity: true)
        }

        for scalar in normalizedScalars {
            if isWhitespace(scalar) {
                flushCurrent()
            } else if isPunctuation(scalar) || (bertCompatible && isChinese(scalar)) {
                flushCurrent()
                tokens.append(String(scalar))
            } else {
                current.unicodeScalars.append(scalar)
            }
        }
        flushCurrent()
        return tokens
    }

    private func wordPieceIDs(for token: String) -> [Int32] {
        let scalars = Array(token.unicodeScalars)
        guard scalars.count <= 100 else { return [unknownTokenID] }

        var ids: [Int32] = []
        var start = 0
        while start < scalars.count {
            var end = scalars.count
            var matchedID: Int32?

            while start < end {
                let piece = String(String.UnicodeScalarView(scalars[start..<end]))
                let candidate = start == 0 ? piece : "##" + piece
                if let id = vocabulary[candidate] {
                    matchedID = id
                    break
                }
                end -= 1
            }

            guard let matchedID else { return [unknownTokenID] }
            ids.append(matchedID)
            start = end
        }
        return ids
    }

    private func isControl(_ scalar: UnicodeScalar) -> Bool {
        if scalar == "\t" || scalar == "\n" || scalar == "\r" {
            return false
        }

        if bertCompatible {
            return scalar.value == 0 || scalar.value == 0xFFFD
                || scalar.properties.generalCategory == .control
                || scalar.properties.generalCategory == .format
        }
        switch scalar.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned:
            return true
        default:
            return false
        }
    }

    private func isChinese(_ scalar: UnicodeScalar) -> Bool {
        let c = scalar.value
        return (0x4E00...0x9FFF).contains(c) || (0x3400...0x4DBF).contains(c)
            || (0x20000...0x2A6DF).contains(c) || (0x2A700...0x2B73F).contains(c)
            || (0x2B740...0x2B81F).contains(c) || (0x2B820...0x2CEAF).contains(c)
            || (0xF900...0xFAFF).contains(c) || (0x2F800...0x2FA1F).contains(c)
    }

    private func isWhitespace(_ scalar: UnicodeScalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r"
            || scalar.properties.generalCategory == .spaceSeparator
    }

    private func isPunctuation(_ scalar: UnicodeScalar) -> Bool {
        let value = scalar.value
        let isASCIIPunctuation = (33...47).contains(value)
            || (58...64).contains(value)
            || (91...96).contains(value)
            || (123...126).contains(value)

        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation,
             .closePunctuation, .initialPunctuation, .finalPunctuation,
             .otherPunctuation:
            return true
        default:
            return isASCIIPunctuation
        }
    }
}
