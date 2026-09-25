import Accelerate
import AVFoundation
import Foundation
import AdDetectionCore

enum NextGenAudioFeatureError: Error, Equatable, LocalizedError, Sendable {
    case invalidAudioURL
    case invalidUnit(Int)
    case decodeFailed(Int)
    case conversionFailed(Int, String)
    case unsupportedChannelCount(Int, AVAudioChannelCount)
    case noDecodedAudio(Int)

    var errorDescription: String? {
        switch self {
        case .invalidAudioURL: return "The exact episode audio is unavailable for next-generation scoring."
        case .invalidUnit(let index): return "Audio evidence unit \(index) has invalid timing."
        case .decodeFailed(let index): return "Audio evidence unit \(index) could not be decoded."
        case .conversionFailed(let index, let reason):
            return "Audio evidence unit \(index) could not be converted: \(reason)"
        case .unsupportedChannelCount(let index, let count):
            return "Audio evidence unit \(index) has unsupported audio channel count \(count)."
        case .noDecodedAudio(let index): return "Audio evidence unit \(index) contains no decodable samples."
        }
    }
}

/// Adds deterministic acoustic evidence from the episode's verified local
/// audio. The per-unit math and sample slicing follow Python's declared
/// ffmpeg-dsp-v1 contract. The feature marker is the DSP contract version,
/// separate from the model's feature_contract. Memory use is bounded by
/// converter buffers plus currently intersecting unit audio, not episode
/// duration.
enum NextGenAudioFeatureExtractor {
    private static let sampleRate = 8_000.0
    private static let sourceChunkFrames: AVAudioFrameCount = 16_384
    private static let outputChunkFrames: AVAudioFrameCount = 8_192
    private static let fftLimit = 2_048

    private struct UnitSamples {
        let outputIndex: Int
        let startFrame: Int
        let endFrame: Int
        var samples: [Float] = []
    }

    struct DSPResult {
        let features: [String: Double]
        let fingerprint: [Double]
    }

    static func attach(
        to units: [NextGenEvidenceUnit],
        from audioURL: URL
    ) throws -> [NextGenEvidenceUnit] {
        guard audioURL.isFileURL, FileManager.default.fileExists(atPath: audioURL.path) else {
            throw NextGenAudioFeatureError.invalidAudioURL
        }
        guard !units.isEmpty else { return [] }

        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: audioURL, commonFormat: .pcmFormatFloat32,
                                   interleaved: false)
        } catch {
            throw NextGenAudioFeatureError.invalidAudioURL
        }
        let sourceFormat = file.processingFormat
        guard sourceFormat.sampleRate.isFinite, sourceFormat.sampleRate > 0,
              sourceFormat.channelCount > 0 else {
            throw NextGenAudioFeatureError.invalidAudioURL
        }
        guard sourceFormat.channelCount <= 2 else {
            throw NextGenAudioFeatureError.unsupportedChannelCount(units[0].index, sourceFormat.channelCount)
        }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
            channels: sourceFormat.channelCount, interleaved: false
        ) else {
            throw NextGenAudioFeatureError.invalidAudioURL
        }

        let pending = try units.enumerated().map { index, unit -> UnitSamples in
            guard unit.start.isFinite, unit.end.isFinite,
                  unit.start >= 0, unit.end > unit.start,
                  let start = Self.roundedSampleIndex(unit.start),
                  let end = Self.roundedSampleIndex(unit.end) else {
                throw NextGenAudioFeatureError.invalidUnit(unit.index)
            }
            return UnitSamples(outputIndex: index, startFrame: max(0, start),
                               endFrame: max(max(0, start), end))
        }.sorted {
            if $0.startFrame != $1.startFrame { return $0.startFrame < $1.startFrame }
            if $0.endFrame != $1.endFrame { return $0.endFrame < $1.endFrame }
            return $0.outputIndex < $1.outputIndex
        }

        var completed = [DSPResult?](repeating: nil, count: units.count)
        var active = [UnitSamples]()
        var nextPending = 0
        var outputFrame = 0
        var decodedSampleCount = 0
        var decodedSourceFrames: AVAudioFramePosition = 0
        let errorUnit = units[0].index

        func consume(_ samples: [Float]) throws {
            try Task.checkCancellation()
            guard !samples.isEmpty else { return }
            let chunkStart = outputFrame
            let chunkEnd = chunkStart + samples.count

            while nextPending < pending.count, pending[nextPending].startFrame < chunkEnd {
                active.append(pending[nextPending])
                nextPending += 1
            }

            var stillActive = [UnitSamples]()
            stillActive.reserveCapacity(active.count)
            for var unit in active {
                let lower = max(chunkStart, unit.startFrame)
                let upper = min(chunkEnd, unit.endFrame)
                if lower < upper {
                    unit.samples.append(contentsOf: samples[(lower - chunkStart)..<(upper - chunkStart)])
                }
                if unit.endFrame <= chunkEnd {
                    completed[unit.outputIndex] = Self.evaluate(unit.samples)
                } else {
                    stillActive.append(unit)
                }
            }
            active = stillActive
            outputFrame = chunkEnd
            decodedSampleCount += samples.count
        }

        func readSourceBuffer() throws -> AVAudioPCMBuffer? {
            let remainingFrames = max(0, file.length - decodedSourceFrames)
            guard remainingFrames > 0 else { return nil }
            let frameCount = AVAudioFrameCount(min(Int64(Self.sourceChunkFrames), remainingFrames))
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: sourceFormat, frameCapacity: frameCount
            ) else {
                throw NextGenAudioFeatureError.decodeFailed(errorUnit)
            }
            do {
                try file.read(into: buffer, frameCount: frameCount)
            } catch {
                throw NextGenAudioFeatureError.decodeFailed(errorUnit)
            }
            decodedSourceFrames += AVAudioFramePosition(buffer.frameLength)
            return buffer.frameLength > 0 ? buffer : nil
        }

        if sourceFormat == targetFormat {
            while let source = try readSourceBuffer() {
                try consume(Self.monoSamples(from: source, errorUnit: errorUnit))
            }
        } else {
            guard let converter = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
                throw NextGenAudioFeatureError.conversionFailed(errorUnit, "converter initialization failed")
            }
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Normal
            var reachedEnd = false
            while !reachedEnd {
                try Task.checkCancellation()
                guard let output = AVAudioPCMBuffer(
                    pcmFormat: targetFormat, frameCapacity: Self.outputChunkFrames
                ) else {
                    throw NextGenAudioFeatureError.conversionFailed(errorUnit, "could not allocate an output buffer")
                }
                var conversionError: NSError?
                var readError: NextGenAudioFeatureError?
                var inputRequests = 0
                var inputFrames = 0
                let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
                    inputRequests += 1
                    do {
                        guard let source = try readSourceBuffer() else {
                            inputStatus.pointee = .endOfStream
                            return nil
                        }
                        inputFrames += Int(source.frameLength)
                        inputStatus.pointee = .haveData
                        return source
                    } catch let error as NextGenAudioFeatureError {
                        readError = error
                        inputStatus.pointee = .endOfStream
                        return nil
                    } catch {
                        readError = .decodeFailed(errorUnit)
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                }
                if let readError { throw readError }
                if conversionError != nil || status == .error {
                    let detail = conversionError.map { "\($0.domain):\($0.code):\($0.localizedDescription)" }
                        ?? "none"
                    throw NextGenAudioFeatureError.conversionFailed(errorUnit,
                        "status=\(status), inputRequests=\(inputRequests), inputFrames=\(inputFrames), "
                            + "fileFrames=\(file.length), sourceFramesRead=\(decodedSourceFrames), error=\(detail)")
                }
                if output.frameLength > 0 {
                    try consume(Self.monoSamples(from: output, errorUnit: errorUnit))
                }
                if status == .endOfStream {
                    reachedEnd = true
                } else if output.frameLength == 0 && status == .inputRanDry {
                    // The input callback only reports endOfStream, so an empty
                    // inputRanDry response cannot make forward progress.
                    throw NextGenAudioFeatureError.conversionFailed(errorUnit,
                        "converter ran dry without producing samples")
                }
            }
        }

        guard decodedSampleCount > 0 else {
            throw NextGenAudioFeatureError.noDecodedAudio(errorUnit)
        }

        // Units beyond EOF and zero-sample rounded intervals follow Python's
        // empty-slice contract: missing audio, not a decode failure.
        for unit in active {
            completed[unit.outputIndex] = Self.evaluate(unit.samples)
        }
        while nextPending < pending.count {
            let unit = pending[nextPending]
            completed[unit.outputIndex] = Self.evaluate([])
            nextPending += 1
        }

        var result = [NextGenEvidenceUnit]()
        result.reserveCapacity(units.count)
        var previous: [String: Double] = [:]
        for (index, unit) in units.enumerated() {
            var features = completed[index]?.features ?? ["missing": 1]
            let change: Double
            if previous.isEmpty {
                change = 0
            } else {
                change = Self.clamp(
                    0.35 * abs(features["rms", default: 0] - previous["rms", default: 0])
                    + 0.35 * abs(features["spectral_centroid", default: 0] - previous["spectral_centroid", default: 0])
                    + 0.30 * abs(features["spectral_flatness", default: 0] - previous["spectral_flatness", default: 0]))
            }
            features["acoustic_change"] = change
            // This is the audio DSP contract version, separate from the model
            // artifact's feature_contract.
            features["feature_version"] = 1
            previous = features
            result.append(NextGenEvidenceUnit(
                index: unit.index, start: unit.start, end: unit.end, text: unit.text,
                sourceIndices: unit.sourceIndices, words: unit.words, audio: features,
                audioFingerprint: completed[index]?.fingerprint ?? [], quality: unit.quality))
        }
        return result
    }

    /// Python's `round(seconds * 8000)` uses ties-to-even. Kept internal so
    /// tests can pin boundary behavior without introducing an audio container.
    static func roundedSampleIndex(_ seconds: Double) -> Int? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let scaled = (seconds * sampleRate).rounded(.toNearestOrEven)
        guard scaled.isFinite, scaled >= 0, scaled < Double(Int.max) else { return nil }
        return Int(scaled)
    }

    static func sampleRange(start: Double, end: Double, sampleCount: Int) -> Range<Int>? {
        guard sampleCount >= 0, start.isFinite, end.isFinite,
              start >= 0, end > start,
              let roundedStart = roundedSampleIndex(start),
              let roundedEnd = roundedSampleIndex(end) else { return nil }
        let lower = min(sampleCount, max(0, roundedStart))
        let upper = min(sampleCount, max(0, roundedEnd))
        return lower..<max(lower, upper)
    }

    /// Float32 DSP implementation corresponding to Python `_unit_features`.
    /// `evaluate` exposes both model inputs so fixed Python-generated vectors
    /// can test feature and retrieval-signature parity independently of decode.
    static func evaluate(_ input: [Float]) -> DSPResult {
        guard !input.isEmpty else { return DSPResult(features: ["missing": 1], fingerprint: []) }
        let mean = meanFloat32(input)
        let centered = input.map { $0 - mean }
        return DSPResult(features: featureValues(centered), fingerprint: fingerprint(centered))
    }

    static func features(_ input: [Float]) -> [String: Double] {
        evaluate(input).features
    }

    static func frameSize(sampleCount: Int) -> Int {
        guard sampleCount > 0 else { return 0 }
        let cap = min(fftLimit, sampleCount)
        guard cap >= 64 else { return cap }
        return 1 << Int(floor(log2(Double(cap))))
    }

    /// Match FFmpeg's `-ac 1` conversion for podcast mono/stereo layouts. FFmpeg
    /// uses unity gain for mono and power-preserving 1/sqrt(2) weights for
    /// stereo. Keep the source channel count through resampling, then combine
    /// in Float32. Combined sample-rate conversion and channel mapping fails
    /// for some MP3 processing formats in AVAudioConverter.
    private static func monoSamples(from buffer: AVAudioPCMBuffer, errorUnit: Int) throws -> [Float] {
        let frameCount = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        guard frameCount > 0, (1...2).contains(channelCount),
              let channels = buffer.floatChannelData else {
            if channelCount > 2 {
                throw NextGenAudioFeatureError.unsupportedChannelCount(errorUnit, buffer.format.channelCount)
            }
            throw NextGenAudioFeatureError.decodeFailed(errorUnit)
        }
        let sum = Array(UnsafeBufferPointer(start: channels[0], count: frameCount))
        guard channelCount > 1 else { return sum }
        let scale = Float(1 / sqrt(2.0))
        var mono = [Float](repeating: 0, count: frameCount)
        sum.withUnsafeBufferPointer { left in
            mono.withUnsafeMutableBufferPointer { output in
                var mutableScale = scale
                vDSP_vadd(left.baseAddress!, 1, channels[1], 1,
                          output.baseAddress!, 1, vDSP_Length(frameCount))
                vDSP_vsmul(output.baseAddress!, 1, &mutableScale,
                           output.baseAddress!, 1, vDSP_Length(frameCount))
            }
        }
        return mono
    }

    /// Unscaled, one-sided real-FFT power bins, including Nyquist for even N.
    /// The direct DFT branch matches NumPy for 1–63 sample frames; vDSP's
    /// packed radix-2 transform is used for the training contract's larger
    /// power-of-two frames.
    static func spectralPower(_ samples: [Float]) -> [Float] {
        let count = frameSize(sampleCount: samples.count)
        guard count > 0 else { return [] }
        var windowed = [Float](repeating: 0, count: count)
        if count == 1 {
            windowed[0] = samples[0]
        } else {
            for index in 0..<count {
                let hann = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(count - 1))
                windowed[index] = samples[index] * Float(hann)
            }
        }

        guard count >= 64 else {
            return (0...(count / 2)).map { bin in
                var real = 0.0
                var imaginary = 0.0
                for index in 0..<count {
                    let angle = -2 * Double.pi * Double(bin * index) / Double(count)
                    let value = Double(windowed[index])
                    real += value * cos(angle)
                    imaginary += value * sin(angle)
                }
                return Float(real * real + imaginary * imaginary)
            }
        }

        let log2Size = vDSP_Length(log2(Double(count)))
        guard let setup = vDSP_create_fftsetup(log2Size, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        var real = [Float](repeating: 0, count: count / 2)
        var imaginary = [Float](repeating: 0, count: count / 2)
        var magnitudes = [Float](repeating: 0, count: count / 2)
        real.withUnsafeMutableBufferPointer { realBuffer in
            imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                magnitudes.withUnsafeMutableBufferPointer { magnitudeBuffer in
                    var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                    windowed.withUnsafeBufferPointer { input in
                        input.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: count / 2) { complex in
                            vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(count / 2))
                        }
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2Size, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, magnitudeBuffer.baseAddress!, 1, vDSP_Length(count / 2))
                }
            }
        }
        var power = magnitudes.map { $0 * 0.25 }
        power[0] = real[0] * real[0] * 0.25
        power.append(imaginary[0] * imaginary[0] * 0.25)
        return power
    }

    private static func featureValues(_ centered: [Float]) -> [String: Double] {
        let count = centered.count
        let rms = sqrt(Double(meanSquareFloat32(centered) + 1e-12))
        let peak = Double(centered.map(abs).max() ?? 0)
        var crossings = 0
        if count > 1 {
            for index in 1..<count {
                let left = centered[index - 1].bitPattern & 0x8000_0000 != 0
                let right = centered[index].bitPattern & 0x8000_0000 != 0
                if left != right { crossings += 1 }
            }
        }
        let zeroCrossing = count > 1 ? Double(crossings) / Double(count - 1) : 0
        let power = spectralPower(centered).map { $0 + 1e-12 }
        let total = sumFloat32(power)
        let centroid: Double
        let flatness: Double
        if !power.isEmpty {
            let frameCount = frameSize(sampleCount: count)
            let weighted = power.enumerated().reduce(0.0) { partial, item in
                partial + (Double(item.offset) * sampleRate / Double(max(1, frameCount))) * Double(item.element)
            }
            centroid = weighted / Double(total) / (sampleRate / 2)
            let logSum = power.reduce(Float(0)) { partial, value in
                partial + Float(log(Double(max(Float.leastNormalMagnitude, value))))
            }
            let geometric = Float(exp(Double(logSum / Float(power.count))))
            let average = total / Float(power.count)
            flatness = Double(geometric / max(Float(1e-12), average))
        } else {
            centroid = 0
            flatness = 0
        }
        let scaledRMS = clamp(rms * 4)
        return [
            "rms": scaledRMS,
            "rms_db": 20 * log10(max(rms, 1e-6)),
            "peak": clamp(peak),
            "crest_factor": peak / max(1e-6, rms),
            "zero_crossing": clamp(zeroCrossing * 4),
            "spectral_centroid": clamp(centroid),
            "spectral_flatness": clamp(flatness),
            "music_likelihood": clamp(0.45 * flatness + 0.35 * centroid + 0.20 * (1 - scaledRMS)),
            "missing": 0,
        ]
    }

    /// `centered` is the single Float32-centered vector used by both Python's
    /// feature calculation and its fingerprint path.
    private static func fingerprint(_ centered: [Float]) -> [Double] {
        let power = spectralPower(centered).map { $0 + 1e-12 }
        guard !power.isEmpty else { return [] }
        let frameCount = frameSize(sampleCount: centered.count)
        let nyquist = sampleRate / 2
        let edges = (0...16).map { index in
            20 * pow(max(21, nyquist) / 20, Double(index) / 16)
        }
        var values = [Float]()
        values.reserveCapacity(16)
        for index in 0..<16 {
            var sum: Float = 0
            var binCount: Float = 0
            for (bin, value) in power.enumerated() {
                let frequency = Double(bin) * sampleRate / Double(max(1, frameCount))
                if frequency >= edges[index], frequency < edges[index + 1] {
                    sum += value
                    binCount += 1
                }
            }
            let average = binCount == 0 ? Float(0) : sum / binCount
            values.append(Float(log1p(Double(average))))
        }
        let mean = meanFloat32(values)
        let variance = meanFloat32(values.map { ($0 - mean) * ($0 - mean) })
        let deviation = max(Float(1e-6), sqrt(variance))
        return values.map { Double(max(-8, min(8, ($0 - mean) / deviation))) }
    }

    private static func meanFloat32(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        var mean: Float = 0
        values.withUnsafeBufferPointer { buffer in
            vDSP_meanv(buffer.baseAddress!, 1, &mean, vDSP_Length(values.count))
        }
        return mean
    }

    private static func meanSquareFloat32(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        var meanSquare: Float = 0
        values.withUnsafeBufferPointer { buffer in
            vDSP_measqv(buffer.baseAddress!, 1, &meanSquare, vDSP_Length(values.count))
        }
        return meanSquare
    }

    private static func sumFloat32(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        var sum: Float = 0
        values.withUnsafeBufferPointer { buffer in
            vDSP_sve(buffer.baseAddress!, 1, &sum, vDSP_Length(values.count))
        }
        return sum
    }

    private static func clamp(_ value: Double) -> Double {
        max(0, min(1, value.isFinite ? value : 0))
    }
}
