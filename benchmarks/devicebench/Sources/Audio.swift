import Foundation
import AVFoundation
import CoreMedia
import Speech

/// On-device MP3 -> 16 kHz mono Float32 conversion, streamed straight into
/// SpeechAnalyzer. The Mac harness shelled out to ffmpeg and excluded that cost
/// from the timing; on the phone we do what a real app must do and convert with
/// AVAudioConverter inline, so the RTF reported here INCLUDES decode+resample.
struct DeviceAudioInput: AsyncSequence, Sendable {
    typealias Element = AnalyzerInput

    let url: URL
    let targetFormat: AVAudioFormat
    let secondsPerChunk: Double
    let shouldStop: @Sendable () -> Bool

    func makeAsyncIterator() -> Iterator {
        Iterator(url: url, target: targetFormat, secondsPerChunk: secondsPerChunk, shouldStop: shouldStop)
    }

    final class Iterator: AsyncIteratorProtocol, @unchecked Sendable {
        private let file: AVAudioFile?
        private let converter: AVAudioConverter?
        private let target: AVAudioFormat
        private let inFormat: AVAudioFormat?
        private let outFrames: AVAudioFrameCount
        private let shouldStop: @Sendable () -> Bool
        private var outFramePos: AVAudioFramePosition = 0
        private var finished = false

        init(url: URL, target: AVAudioFormat, secondsPerChunk: Double,
             shouldStop: @escaping @Sendable () -> Bool) {
            self.target = target
            self.shouldStop = shouldStop
            self.outFrames = AVAudioFrameCount(target.sampleRate * secondsPerChunk)
            let f = try? AVAudioFile(forReading: url)
            self.file = f
            self.inFormat = f?.processingFormat
            self.converter = f.flatMap { AVAudioConverter(from: $0.processingFormat, to: target) }
            self.converter?.sampleRateConverterQuality = AVAudioQuality.medium.rawValue
        }

        func next() async throws -> AnalyzerInput? {
            guard !finished, !shouldStop(),
                  let file, let converter, let inFormat,
                  let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outFrames)
            else { return nil }

            var convError: NSError?
            let status = converter.convert(to: out, error: &convError) { _, outStatus in
                guard let inBuf = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: 8192) else {
                    outStatus.pointee = .endOfStream; return nil
                }
                do { try file.read(into: inBuf) } catch {
                    outStatus.pointee = .endOfStream; return nil
                }
                if inBuf.frameLength == 0 { outStatus.pointee = .endOfStream; return nil }
                outStatus.pointee = .haveData
                return inBuf
            }
            if let convError { throw convError }
            if status == .endOfStream || out.frameLength == 0 { finished = true; return nil }

            let startTime = CMTime(value: CMTimeValue(outFramePos),
                                   timescale: CMTimeScale(target.sampleRate))
            outFramePos += AVAudioFramePosition(out.frameLength)
            if status == .inputRanDry && out.frameLength == 0 { finished = true; return nil }
            return AnalyzerInput(buffer: out, bufferStartTime: startTime)
        }
    }
}
