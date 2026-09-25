#if MODERNBERT_PARITY_CLI
import AdDetectionCore
import Foundation

/// Small host tool compiled with the shipping tokenizer and AdDetectionCore.
/// stdin: JSON string array; stdout: exact IDs/offsets/special masks.
@main struct ModernBERTParityHarness {
    struct DecodeCase: Decodable {
        let words: [ModernBERTWord]
        let adness: [Double]
        let starts: [Double]
        let ends: [Double]
        let config: ModernBERTDenseDecoderConfig
        let duration: Double
        let known: [Bool]
    }
    static func main() throws {
        guard CommandLine.arguments.count == 2 else { throw ModernBERTInferenceError.invalidInput }
        let input = FileHandle.standardInput.readDataToEndOfFile()
        if CommandLine.arguments[1] == "--decode" {
            let cases = try JSONDecoder().decode([DecodeCase].self, from: input)
            let output = try cases.map {
                try ModernBERTDenseInference.decode(words: $0.words, adness: $0.adness, starts: $0.starts,
                    ends: $0.ends, config: $0.config, duration: $0.duration, known: $0.known)
            }
            FileHandle.standardOutput.write(try JSONEncoder().encode(output))
            return
        }
        let tokenizer = try ModernBERTTokenizer(url: URL(fileURLWithPath: CommandLine.arguments[1]))
        let strings = try JSONDecoder().decode([String].self, from: input)
        let output = strings.map { tokenizer.tokenize($0) }
        FileHandle.standardOutput.write(try JSONEncoder().encode(output))
    }
}
#endif
