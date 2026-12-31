import AVFoundation

/// Small real-time-safe helpers for deinterleaved Float32 buffer lists.
extension UnsafeMutableAudioBufferListPointer {
    /// Pointer to the samples of `channel`, or nil if the buffer has no data.
    func samples(ofChannel channel: Int) -> UnsafeMutablePointer<Float>? {
        self[channel].mData?.assumingMemoryBound(to: Float.self)
    }

    /// Zeroes frames `start..<end` in every channel.
    func fillSilence(from start: Int, to end: Int) {
        guard end > start else { return }
        for channel in 0..<count {
            samples(ofChannel: channel)?.advanced(by: start).update(repeating: 0, count: end - start)
        }
    }

    /// Multiplies `frameCount` frames starting at `start` by a gain moving linearly
    /// from `startGain` to `endGain`.
    func applyGainRamp(at start: Int, frameCount: Int, from startGain: Float, to endGain: Float) {
        guard frameCount > 0 else { return }
        let step = (endGain - startGain) / Float(frameCount)
        for channel in 0..<count {
            guard let data = samples(ofChannel: channel) else { continue }
            for i in 0..<frameCount {
                data[start + i] *= startGain + step * Float(i)
            }
        }
    }
}
