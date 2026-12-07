import AdDetectionCore
import Foundation

/// The transcript as the model reads it: its words joined by single spaces,
/// with each word's time and Unicode-scalar span. Mirrors `text_ads.data`.
///
/// The training corpus kept SpeechTranscriber's leading space on every word
/// after the first, so the model learned on two spaces between words. The
/// app trims each word, so every word after the first gets one leading space
/// back here; without it the model reads text it never saw and its types
/// flatten (no ads found, chapters everywhere).
enum ModelTranscript {
    static func build(_ transcript: [TranscriptSegment]) throws -> (text: String, words: [ModelWord]) {
        var text = "", words: [ModelWord] = [], length = 0
        func append(_ raw: String, start: Double, end: Double, id: String, segment: Int) throws {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            guard start.isFinite, end.isFinite, start >= 0, end > start else { throw StructureInputError.invalidInput }
            let value = words.isEmpty ? trimmed : " " + trimmed
            if !words.isEmpty { text += " "; length += 1 }
            let begin = length
            text += value; length += value.unicodeScalars.count
            words.append(ModelWord(text: value, start: start, end: end, charStart: begin,
                charEnd: length, wordID: id, segmentIndex: segment))
        }
        for (s, segment) in transcript.enumerated() {
            for (w, word) in (segment.words ?? []).enumerated() {
                try append(word.text, start: word.start, end: word.end, id: "s\(s):w\(w)", segment: s)
            }
        }
        // Python falls back to phrase timings only when the WHOLE episode has
        // no words. Mixing phrase and word rows would change its input stream.
        if words.isEmpty {
            for (s, segment) in transcript.enumerated() {
                try append(segment.text, start: segment.start, end: segment.end, id: "s\(s)", segment: s)
            }
        }
        return (text, words)
    }
}
