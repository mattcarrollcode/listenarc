import Foundation
import AVFoundation
import CoreMedia
import Speech

/// Pull-based audio feed for SpeechAnalyzer.
///
/// We implement AsyncSequence ourselves rather than using AsyncStream so that the
/// analyzer applies natural backpressure: a buffer is only decoded when the
/// analyzer asks for the next element. With AsyncStream the whole file would be
/// decoded into memory ahead of the analyzer, which would make the peak-memory
/// number meaningless.
///
/// `startFrame` lets us resume a partially-completed episode; `bufferStartTime`
/// is set explicitly so the timestamps the transcriber reports stay absolute
/// (relative to the start of the episode) across a resume.
struct AudioFileInput: AsyncSequence, Sendable {
    typealias Element = AnalyzerInput

    let url: URL
    let format: AVAudioFormat
    let startFrame: AVAudioFramePosition
    let chunkFrames: AVAudioFrameCount
    let shouldStop: @Sendable () -> Bool
    let onProgress: @Sendable (Double) -> Void

    func makeAsyncIterator() -> Iterator {
        Iterator(url: url, format: format, startFrame: startFrame,
                 chunkFrames: chunkFrames, shouldStop: shouldStop, onProgress: onProgress)
    }

    final class Iterator: AsyncIteratorProtocol, @unchecked Sendable {
        private var file: AVAudioFile?
        private let format: AVAudioFormat
        private let chunkFrames: AVAudioFrameCount
        private let shouldStop: @Sendable () -> Bool
        private let onProgress: @Sendable (Double) -> Void
        private let sampleRate: Double
        private var nextFrame: AVAudioFramePosition

        init(url: URL, format: AVAudioFormat, startFrame: AVAudioFramePosition,
             chunkFrames: AVAudioFrameCount, shouldStop: @escaping @Sendable () -> Bool,
             onProgress: @escaping @Sendable (Double) -> Void) {
            self.format = format
            self.chunkFrames = chunkFrames
            self.shouldStop = shouldStop
            self.onProgress = onProgress
            self.sampleRate = format.sampleRate
            self.nextFrame = startFrame
            self.file = try? AVAudioFile(forReading: url,
                                         commonFormat: format.commonFormat,
                                         interleaved: format.isInterleaved)
            self.file?.framePosition = startFrame
        }

        func next() async throws -> AnalyzerInput? {
            guard let file else { return nil }
            if shouldStop() { return nil }
            if nextFrame >= file.length { return nil }

            guard let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                             frameCapacity: chunkFrames) else { return nil }
            try file.read(into: buf, frameCount: chunkFrames)
            if buf.frameLength == 0 { return nil }

            let startTime = CMTime(value: CMTimeValue(nextFrame), timescale: CMTimeScale(sampleRate))
            nextFrame += AVAudioFramePosition(buf.frameLength)
            onProgress(Double(nextFrame) / sampleRate)
            return AnalyzerInput(buffer: buf, bufferStartTime: startTime)
        }
    }
}

enum AudioPrep {
    /// SpeechAnalyzer only accepts 16 kHz (or 8 kHz) mono PCM. Podcasts are 44.1 kHz
    /// stereo MP3, so we decode+resample once with ffmpeg and cache the result.
    /// An iOS app would do the same thing with AVAudioConverter; using ffmpeg here
    /// keeps decode cost out of the measured transcription time, which we note
    /// explicitly in the assessment.
    static func prepare(source: URL, cacheDir: URL, slug: String, format: AVAudioFormat) throws -> URL {
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        // NOTE: the slug must be part of the cache key. Every show's enclosure is
        // named "episode.mp3", so keying on the source filename alone silently made
        // all four episodes share one PCM file.
        let out = cacheDir.appendingPathComponent("\(slug)-16k-mono.wav")
        if FileManager.default.fileExists(atPath: out.path),
           let sz = try? FileManager.default.attributesOfItem(atPath: out.path)[.size] as? Int, sz > 1024 {
            return out
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        p.arguments = ["-nostdin", "-v", "error", "-y", "-i", source.path,
                       "-ac", "1", "-ar", String(Int(format.sampleRate)),
                       "-c:a", "pcm_f32le", out.path]
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "AudioPrep", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "ffmpeg failed"])
        }
        return out
    }
}
