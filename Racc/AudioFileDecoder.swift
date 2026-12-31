import AVFoundation

/// Decodes audio files completely into memory.
enum AudioFileDecoder {
    enum DecodeError: Error {
        case allocationFailed
        case unsupportedFormat
        case conversionFailed
    }

    /// Decodes the file at `url` into a single buffer in `format`, converting the sample
    /// rate and channel count if needed (mono files are copied to both channels).
    /// This is slow for long files; call it off the main thread.
    static func decode(url: URL, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        let fileFormat = file.processingFormat
        guard let fileBuffer = AVAudioPCMBuffer(pcmFormat: fileFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw DecodeError.allocationFailed
        }
        try file.read(into: fileBuffer)

        if fileFormat == format {
            return fileBuffer
        }
        return try convert(fileBuffer, to: format)
    }

    private static func convert(_ input: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let converter = AVAudioConverter(from: input.format, to: format) else {
            throw DecodeError.unsupportedFormat
        }
        if input.format.channelCount == 1 && format.channelCount == 2 {
            converter.channelMap = [0, 0]
        }

        let ratio = format.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw DecodeError.allocationFailed
        }

        var inputConsumed = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, inputStatus in
            if inputConsumed {
                inputStatus.pointee = .endOfStream
                return nil
            }
            inputConsumed = true
            inputStatus.pointee = .haveData
            return input
        }
        if status == .error {
            throw conversionError ?? DecodeError.conversionFailed
        }
        return output
    }
}
