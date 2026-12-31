import AVFoundation

/// Plays a decoded track through a `RubberBandStretcher`, from any position, at any
/// speed, with or without key lock.
///
/// It knows nothing about threads or the audio engine: it just turns "give me N frames"
/// into stretcher input/output and keeps track of the position. Real-time safe, but
/// **not** thread-safe; `TimeStretchSource` takes care of synchronisation.
final class StretchedTrackReader {
    private let stretcher: RubberBandStretcher

    private(set) var track: AVAudioPCMBuffer?
    /// Next track frame to feed to the stretcher. Runs ahead of `position`
    /// by the stretcher's internal buffering.
    private var readPosition = 0
    private var padFramesRemaining = 0
    private var outputFramesToDiscard = 0
    private var endOfInputSent = false

    /// Position of the audio output so far, in track frames.
    private(set) var position = 0.0

    var trackLength: Int { Int(track?.frameLength ?? 0) }

    init(sampleRate: Double, channels: Int) {
        stretcher = RubberBandStretcher(sampleRate: sampleRate, channels: channels)
        seek(to: 0)
    }

    /// Replaces the track and rewinds. Returns the previous track so the caller can
    /// decide where it gets deallocated.
    func replaceTrack(with newTrack: AVAudioPCMBuffer?) -> AVAudioPCMBuffer? {
        let previous = track
        track = newTrack
        seek(to: 0)
        return previous
    }

    /// Sets the playback speed (1.0 = original). With `keyLocked`, the pitch stays the same;
    /// otherwise it follows the speed like a turntable.
    func setSpeed(_ rate: Double, keyLocked: Bool) {
        stretcher.setTimeRatio(1.0 / rate)
        stretcher.setPitchScale(keyLocked ? 1.0 : rate)
    }

    /// Continues playback from `frame` (clamped to the track).
    func seek(to frame: Int) {
        let target = min(max(frame, 0), trackLength)
        stretcher.reset()
        readPosition = target
        position = Double(target)
        endOfInputSent = false
        // Pad the start with silence and drop the matching output delay, as
        // recommended for real-time mode, so the first beat isn't smeared or late.
        padFramesRemaining = stretcher.preferredStartPad
        outputFramesToDiscard = stretcher.startDelay
    }

    /// Writes up to `frameCount` frames into `buffers` starting at frame `offset`.
    /// Returns the number written, which is less than `frameCount` only at the end
    /// of the track (or if no track is loaded).
    func read(into buffers: UnsafeMutableAudioBufferListPointer, at offset: Int, frameCount: Int) -> Int {
        guard let track else { return 0 }

        var written = 0
        while written < frameCount {
            let available = stretcher.available

            if available > 0 {
                if outputFramesToDiscard > 0 {
                    outputFramesToDiscard -= stretcher.discard(frameCount: min(available, outputFramesToDiscard))
                } else {
                    written += stretcher.retrieve(
                        into: buffers,
                        offset: offset + written,
                        frameCount: min(available, frameCount - written)
                    )
                }
                continue
            }

            // available < 0 means all output has been retrieved after the final input.
            if available < 0 || endOfInputSent {
                break
            }
            feedInput(from: track)
        }

        // Each output frame covers `1 / timeRatio` frames of the original track.
        position = min(position + Double(written) / stretcher.timeRatio, Double(trackLength))
        return written
    }

    /// Feeds the next block of input: start padding first, then track audio.
    private func feedInput(from track: AVAudioPCMBuffer) {
        let required = max(stretcher.samplesRequired, 1)

        if padFramesRemaining > 0 {
            padFramesRemaining -= stretcher.processSilence(frameCount: min(required, padFramesRemaining))
            return
        }

        guard let channelData = track.floatChannelData else {
            endOfInputSent = true
            return
        }
        let remaining = max(trackLength - readPosition, 0)
        let count = min(required, remaining)
        let isFinal = count == remaining
        stretcher.process(channelData, offset: readPosition, frameCount: count, isFinal: isFinal)
        readPosition += count
        endOfInputSent = isFinal
    }
}
