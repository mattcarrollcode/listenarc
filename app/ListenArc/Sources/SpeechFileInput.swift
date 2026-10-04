import AVFoundation
import Speech

/// Pull-based input: at most one source and one converted buffer are live.
/// The first buffer anchors absolute episode time. Subsequent buffers use
/// Speech's contiguous-input contract rather than independently rounded times.
actor SpeechFileInput {
    private let file: AVAudioFile
    private let format: AVAudioFormat
    private let converter: AVAudioConverter?
    private let firstFrame: AVAudioFramePosition
    private var outputFrames: Int64 = 0
    private var finished = false

    init(url: URL, offset: Double, format: AVAudioFormat) throws {
        file = try AVAudioFile(forReading: url)
        self.format = format
        let sourceRate = file.processingFormat.sampleRate
        guard offset.isFinite, offset >= 0, sourceRate > 0,
              sourceRate <= Double(Int32.max), sourceRate.rounded() == sourceRate else {
            throw InputError.invalidTime
        }
        // Clamp in floating point before converting: a finite resume offset
        // can overflow the frame-position integer when multiplied by the rate.
        let requestedFrame = (offset * sourceRate).rounded(.down)
        if requestedFrame >= Double(file.length) { firstFrame = file.length }
        else if let frame = AVAudioFramePosition(exactly: requestedFrame) { firstFrame = frame }
        else { throw InputError.invalidTime }
        file.framePosition = firstFrame
        guard file.framePosition == firstFrame else { throw InputError.invalidTime }
        converter = file.processingFormat == format ? nil : AVAudioConverter(from: file.processingFormat, to: format)
        guard file.processingFormat == format || converter != nil else { throw InputError.conversion }
        Diagnostics.emit("speech.input", fields: ["seek_frame": "\(firstFrame)",
            "source_rate": "\(file.processingFormat.sampleRate)", "output_rate": "\(format.sampleRate)", "timebase": "2"])
    }

    func next() throws -> AnalyzerInput? {
        try Task.checkCancellation()
        guard !finished else { return nil }
        let count = AVAudioFrameCount(min(16_384, max(0, file.length - file.framePosition)))
        guard let source = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: max(1, count)) else {
            throw InputError.conversion
        }
        if count > 0 { try file.read(into: source, frameCount: count) }
        let output: AVAudioPCMBuffer
        if let converter {
            let capacity = AVAudioFrameCount(ceil(Double(max(1, count)) * format.sampleRate / file.processingFormat.sampleRate)) + 256
            guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw InputError.conversion }
            let supply = ConverterSupply(buffer: source, eof: count == 0)
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, state in
                supply.take(state)
            }
            if let error { throw error }
            guard status != .error else { throw InputError.conversion }
            finished = status == .endOfStream
            output = converted
        } else {
            finished = count == 0
            output = source
        }
        guard output.frameLength > 0 else {
            if finished {
                Diagnostics.emit("speech.input_end", fields: ["read_frame": "\(file.framePosition)", "total_frames": "\(file.length)", "output_frames": "\(outputFrames)"])
                return nil
            }
            return try next()
        }
        let seconds = Double(firstFrame) / file.processingFormat.sampleRate + Double(outputFrames) / format.sampleRate
        // Repeated microsecond rounding can put a start fractionally before
        // the preceding buffer's end. Only anchor once, in source-frame time;
        // nil tells Speech to append exactly after the preceding audio buffer,
        // including any converter tail. No artificial gaps or offset drift.
        let startTime: CMTime? = outputFrames == 0
            ? CMTime(value: firstFrame, timescale: CMTimeScale(file.processingFormat.sampleRate))
            : nil
        let frameCount = output.frameLength
        outputFrames += Int64(frameCount)
        Diagnostics.sampled("speech.input_progress", key: Diagnostics.operation ?? "speech-input",
            fields: ["read_frame": "\(file.framePosition)", "buffer_start_seconds": "\(seconds)",
                     "buffer_frames": "\(frameCount)", "timebase": "2",
                     "timestamp_mode": startTime == nil ? "contiguous" : "absolute_anchor"])
        return AnalyzerInput(buffer: output, bufferStartTime: startTime)
    }

    enum InputError: Error { case invalidTime, conversion }
}

/// Converter invokes its input callback synchronously. The lock also makes
/// the one-consumption contract explicit at the SDK's Sendable boundary.
private final class ConverterSupply: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    let eof: Bool
    private let lock = NSLock()
    private var supplied = false
    init(buffer: AVAudioPCMBuffer, eof: Bool) { self.buffer = buffer; self.eof = eof }
    func take(_ state: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
        lock.lock(); defer { lock.unlock() }
        if eof { state.pointee = .endOfStream; return nil }
        guard !supplied else { state.pointee = .noDataNow; return nil }
        supplied = true; state.pointee = .haveData
        return buffer
    }
}
