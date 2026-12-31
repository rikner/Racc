import AVFoundation

/// A thin Swift wrapper around the Rubber Band C API in real-time mode.
///
/// It hides the raw pointer handling and owns the scratch memory, so callers never
/// allocate. All methods are real-time safe, but the class is **not** thread-safe:
/// use it from one thread at a time (in practice, the audio render thread).
final class RubberBandStretcher {
    let channelCount: Int

    /// Time stretch factor: output duration / input duration (1 / playback speed).
    private(set) var timeRatio = 1.0
    /// Pitch scale factor: 1.0 keeps the original pitch.
    private(set) var pitchScale = 1.0

    private let state: RubberBandState
    private let inputPointers: UnsafeMutablePointer<UnsafePointer<Float>?>
    private let outputPointers: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>
    private let silence: UnsafeMutablePointer<Float>
    private let discardBuffer: UnsafeMutablePointer<Float>
    private static let scratchFrames = 16_384

    init(sampleRate: Double, channels: Int) {
        channelCount = channels

        // - Faster (R2) engine: light enough for two decks on the render thread.
        // - PitchHighConsistency: smooth sound while the pitch scale changes
        //   continuously (key lock off + moving the speed fader).
        let options = Int32(RubberBandOptionProcessRealTime.rawValue)
            | Int32(RubberBandOptionEngineFaster.rawValue)
            | Int32(RubberBandOptionPitchHighConsistency.rawValue)
        state = rubberband_new(UInt32(sampleRate), UInt32(channels), options, 1.0, 1.0)

        inputPointers = .allocate(capacity: channels)
        inputPointers.initialize(repeating: nil, count: channels)
        outputPointers = .allocate(capacity: channels)
        outputPointers.initialize(repeating: nil, count: channels)
        silence = .allocate(capacity: Self.scratchFrames)
        silence.initialize(repeating: 0, count: Self.scratchFrames)
        discardBuffer = .allocate(capacity: Self.scratchFrames)
        discardBuffer.initialize(repeating: 0, count: Self.scratchFrames)
    }

    deinit {
        rubberband_delete(state)
        inputPointers.deallocate()
        outputPointers.deallocate()
        silence.deallocate()
        discardBuffer.deallocate()
    }

    // MARK: Parameters

    func setTimeRatio(_ ratio: Double) {
        guard ratio != timeRatio else { return }
        rubberband_set_time_ratio(state, ratio)
        timeRatio = ratio
    }

    func setPitchScale(_ scale: Double) {
        guard scale != pitchScale else { return }
        rubberband_set_pitch_scale(state, scale)
        pitchScale = scale
    }

    /// Clears all buffered audio, keeping the current time ratio and pitch scale.
    func reset() {
        rubberband_reset(state)
        rubberband_set_time_ratio(state, timeRatio)
        rubberband_set_pitch_scale(state, pitchScale)
    }

    // MARK: Latency compensation

    /// Silent frames to feed before the real input after a reset.
    var preferredStartPad: Int { Int(rubberband_get_preferred_start_pad(state)) }

    /// Output frames to drop after a reset so the output lines up with the input.
    var startDelay: Int { Int(rubberband_get_start_delay(state)) }

    // MARK: Processing

    /// Input frames needed before more output becomes available.
    var samplesRequired: Int { Int(rubberband_get_samples_required(state)) }

    /// Output frames ready to retrieve, or -1 once everything has been retrieved
    /// after the final input.
    var available: Int { Int(rubberband_available(state)) }

    /// Feeds `frameCount` frames of every channel in `channelData`, starting at frame `offset`.
    func process(
        _ channelData: UnsafePointer<UnsafeMutablePointer<Float>>,
        offset: Int,
        frameCount: Int,
        isFinal: Bool
    ) {
        for channel in 0..<channelCount {
            inputPointers[channel] = UnsafePointer(channelData[channel].advanced(by: offset))
        }
        rubberband_process(state, inputPointers, UInt32(frameCount), isFinal ? 1 : 0)
    }

    /// Feeds up to `frameCount` frames of silence. Returns the number actually fed.
    @discardableResult
    func processSilence(frameCount: Int) -> Int {
        let count = min(frameCount, Self.scratchFrames)
        for channel in 0..<channelCount {
            inputPointers[channel] = UnsafePointer(silence)
        }
        rubberband_process(state, inputPointers, UInt32(count), 0)
        return count
    }

    /// Retrieves up to `frameCount` frames into `buffers` starting at frame `offset`.
    /// Returns the number of frames retrieved.
    func retrieve(into buffers: UnsafeMutableAudioBufferListPointer, offset: Int, frameCount: Int) -> Int {
        for channel in 0..<channelCount {
            outputPointers[channel] = buffers.samples(ofChannel: channel)?.advanced(by: offset)
        }
        return Int(rubberband_retrieve(state, outputPointers, UInt32(frameCount)))
    }

    /// Retrieves and drops up to `frameCount` frames. Returns the number dropped.
    @discardableResult
    func discard(frameCount: Int) -> Int {
        let count = min(frameCount, Self.scratchFrames)
        for channel in 0..<channelCount {
            outputPointers[channel] = discardBuffer
        }
        return Int(rubberband_retrieve(state, outputPointers, UInt32(count)))
    }
}
