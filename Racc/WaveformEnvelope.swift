import AVFoundation
import Accelerate

/// Builds a compact loudness overview of a track for display.
///
/// Drawing raw sample peaks of a whole track makes modern, heavily limited masters look
/// like a solid brick: almost every pixel column contains a near-full-scale peak.
/// RMS (average loudness) per slice varies much more, so kicks, breakdowns and drops
/// stay visible, which is what DJ software typically shows.
enum WaveformEnvelope {
    enum EnvelopeError: Error {
        case allocationFailed
    }

    /// Returns `binCount` RMS values (all channels combined) covering the whole file,
    /// normalised so the loudest slice is 0.95. Reads the file in chunks, so memory use
    /// stays small even for long tracks. Call it off the main thread.
    static func compute(url: URL, binCount: Int = 4096) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let totalFrames = Int(file.length)
        guard totalFrames > 0, binCount > 0 else { return [] }

        let bins = min(binCount, totalFrames)
        let framesPerBin = Double(totalFrames) / Double(bins)
        let channelCount = Int(file.processingFormat.channelCount)
        var sumOfSquares = [Float](repeating: 0, count: bins)
        var sampleCounts = [Int](repeating: 0, count: bins)

        let chunkFrames: AVAudioFrameCount = 65_536
        guard let chunk = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames) else {
            throw EnvelopeError.allocationFailed
        }

        var chunkStart = 0
        while chunkStart < totalFrames {
            try file.read(into: chunk, frameCount: chunkFrames)
            let chunkLength = Int(chunk.frameLength)
            guard chunkLength > 0, let channels = chunk.floatChannelData else { break }

            // Split the chunk at bin boundaries and add each piece's energy to its bin.
            var offset = 0
            while offset < chunkLength {
                let frame = chunkStart + offset
                let bin = min(Int(Double(frame) / framesPerBin), bins - 1)
                let binEnd = bin == bins - 1 ? totalFrames : Int((Double(bin + 1) * framesPerBin).rounded(.up))
                let length = max(min(binEnd, chunkStart + chunkLength) - frame, 1)

                for channel in 0..<channelCount {
                    var energy: Float = 0
                    vDSP_svesq(channels[channel].advanced(by: offset), 1, &energy, vDSP_Length(length))
                    sumOfSquares[bin] += energy
                }
                sampleCounts[bin] += length * channelCount
                offset += length
            }
            chunkStart += chunkLength
        }

        var envelope = zip(sumOfSquares, sampleCounts).map { energy, count in
            count > 0 ? (energy / Float(count)).squareRoot() : 0
        }
        if let loudest = envelope.max(), loudest > 0 {
            let scale = 0.95 / loudest
            envelope = envelope.map { $0 * scale }
        }
        return envelope
    }

    /// Converts an envelope into the sample layout the `Waveform` view expects. It draws
    /// the min/max of neighbouring samples, so `[+v, -v]` pairs render as a band of
    /// height `v` mirrored around the centre line.
    static func waveformSamples(from envelope: [Float]) -> [Float] {
        envelope.flatMap { [$0, -$0] }
    }
}
