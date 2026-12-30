import AVFoundation
import Synchronization
import os

/// A real-time audio source that plays a fully decoded track through the
/// Rubber Band time-stretcher, so playback speed can change without
/// affecting pitch.
///
/// Threading model:
/// - `render(...)` runs on the real-time audio thread. It never blocks: it only
///   *try*-locks the state lock and outputs silence if the lock is contended.
/// - The playback rate and play/pause flag are atomics, so dragging the speed
///   fader never causes the render thread to miss a buffer. The new rate is
///   applied to Rubber Band on the render thread, as the library recommends.
/// - Loading a new track and resetting the position take the lock briefly on
///   the calling thread.
final class TimeStretchSource: @unchecked Sendable {
    /// The format produced by this source (deinterleaved Float32).
    let format: AVAudioFormat

    private let channelCount: Int
    private let stretcher: RubberBandState

    // Lock-free state shared with the render thread.
    private let requestedRate = Atomic<UInt64>(1.0.bitPattern)
    private let playing = Atomic<Bool>(false)
    private let keyLocked = Atomic<Bool>(true)

    // State guarded by `lock`.
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var source: AVAudioPCMBuffer?
    private var readPosition = 0
    private var padFramesRemaining = 0
    private var outputFramesToDiscard = 0
    private var endOfInputSent = false
    private var appliedRate = 1.0
    private var appliedPitch = 1.0

    // Preallocated buffers so the render thread never allocates.
    private static let scratchFrames = 16_384
    private let inputPointers: UnsafeMutablePointer<UnsafePointer<Float>?>
    private let outputPointers: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>
    private let zeroBuffer: UnsafeMutablePointer<Float>
    private let discardBuffer: UnsafeMutablePointer<Float>

    init(sampleRate: Double, channels: AVAudioChannelCount = 2) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else {
            fatalError("TimeStretchSource: Unsupported format \(sampleRate) Hz / \(channels) ch")
        }
        self.format = format
        self.channelCount = Int(channels)

        // PitchHighConsistency keeps the sound smooth while the pitch scale changes
        // continuously (key lock off + moving the speed fader).
        let options = Int32(RubberBandOptionProcessRealTime.rawValue)
            | Int32(RubberBandOptionEngineFaster.rawValue)
            | Int32(RubberBandOptionPitchHighConsistency.rawValue)
        stretcher = rubberband_new(UInt32(sampleRate), UInt32(channels), options, 1.0, 1.0)

        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())

        inputPointers = .allocate(capacity: channelCount)
        inputPointers.initialize(repeating: nil, count: channelCount)
        outputPointers = .allocate(capacity: channelCount)
        outputPointers.initialize(repeating: nil, count: channelCount)
        zeroBuffer = .allocate(capacity: Self.scratchFrames)
        zeroBuffer.initialize(repeating: 0, count: Self.scratchFrames)
        discardBuffer = .allocate(capacity: Self.scratchFrames)
        discardBuffer.initialize(repeating: 0, count: Self.scratchFrames)

        resetLocked()
    }

    deinit {
        rubberband_delete(stretcher)
        lock.deinitialize(count: 1)
        lock.deallocate()
        inputPointers.deallocate()
        outputPointers.deallocate()
        zeroBuffer.deallocate()
        discardBuffer.deallocate()
    }

    // MARK: - Control (any non-real-time thread)

    /// Playback speed, where 1.0 is the original tempo. Pitch is unaffected.
    var rate: Double {
        get { Double(bitPattern: requestedRate.load(ordering: .relaxed)) }
        set { requestedRate.store(max(0.01, newValue).bitPattern, ordering: .relaxed) }
    }

    var isPlaying: Bool {
        get { playing.load(ordering: .relaxed) }
        set { playing.store(newValue, ordering: .relaxed) }
    }

    /// When `true` (default), speed changes keep the original pitch (time-stretching).
    /// When `false`, pitch follows speed like a turntable or tape (varispeed).
    var isKeyLocked: Bool {
        get { keyLocked.load(ordering: .relaxed) }
        set { keyLocked.store(newValue, ordering: .relaxed) }
    }

    /// Replaces the current track and rewinds to the start. The buffer must be in `format`.
    func setBuffer(_ buffer: AVAudioPCMBuffer?) {
        precondition(buffer == nil || buffer?.format == format, "Buffer must match TimeStretchSource.format")
        os_unfair_lock_lock(lock)
        let previous = source
        source = buffer
        resetLocked()
        os_unfair_lock_unlock(lock)
        // Release the previous (possibly large) buffer outside the lock.
        withExtendedLifetime(previous) {}
    }

    /// Rewinds playback to the start of the track.
    func rewind() {
        os_unfair_lock_lock(lock)
        resetLocked()
        os_unfair_lock_unlock(lock)
    }

    /// Decodes an audio file completely into memory, converted to `format`.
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

        guard let converter = AVAudioConverter(from: fileFormat, to: format) else {
            throw DecodeError.unsupportedFormat
        }
        if fileFormat.channelCount == 1 && format.channelCount == 2 {
            // Play mono files on both channels.
            converter.channelMap = [0, 0]
        }

        let ratio = format.sampleRate / fileFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(fileBuffer.frameLength) * ratio).rounded(.up)) + 4096
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw DecodeError.allocationFailed
        }

        var inputConsumed = false
        var conversionError: NSError?
        let status = converter.convert(to: converted, error: &conversionError) { _, inputStatus in
            if inputConsumed {
                inputStatus.pointee = .endOfStream
                return nil
            }
            inputConsumed = true
            inputStatus.pointee = .haveData
            return fileBuffer
        }
        if status == .error {
            throw conversionError ?? DecodeError.conversionFailed
        }
        return converted
    }

    enum DecodeError: Error {
        case allocationFailed
        case unsupportedFormat
        case conversionFailed
    }

    // MARK: - Real-time rendering

    /// Fills `bufferList` with time-stretched audio. Called on the audio render thread.
    func render(
        isSilence: UnsafeMutablePointer<ObjCBool>,
        frameCount: AVAudioFrameCount,
        bufferList: UnsafeMutablePointer<AudioBufferList>
    ) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        let frames = Int(frameCount)

        guard playing.load(ordering: .relaxed), os_unfair_lock_trylock(lock) else {
            Self.fillSilence(buffers, from: 0, to: frames)
            isSilence.pointee = true
            return noErr
        }
        defer { os_unfair_lock_unlock(lock) }

        guard let source else {
            Self.fillSilence(buffers, from: 0, to: frames)
            isSilence.pointee = true
            return noErr
        }

        // Apply speed changes on this thread so they never overlap rubberband_process.
        let rate = Double(bitPattern: requestedRate.load(ordering: .relaxed))
        if rate != appliedRate {
            rubberband_set_time_ratio(stretcher, 1.0 / rate)
            appliedRate = rate
        }
        // Without key lock, scale the pitch by the same factor as the speed,
        // which gives classic varispeed behaviour.
        let pitch = keyLocked.load(ordering: .relaxed) ? 1.0 : rate
        if pitch != appliedPitch {
            rubberband_set_pitch_scale(stretcher, pitch)
            appliedPitch = pitch
        }

        var written = 0
        while written < frames {
            let available = Int(rubberband_available(stretcher))

            if available > 0 {
                if outputFramesToDiscard > 0 {
                    // Remove the stretcher's start delay so playback starts on time.
                    let count = min(available, outputFramesToDiscard, Self.scratchFrames)
                    for channel in 0..<channelCount {
                        outputPointers[channel] = discardBuffer
                    }
                    rubberband_retrieve(stretcher, outputPointers, UInt32(count))
                    outputFramesToDiscard -= count
                    continue
                }

                let count = min(available, frames - written)
                for channel in 0..<channelCount {
                    outputPointers[channel] = buffers[channel].mData?
                        .assumingMemoryBound(to: Float.self)
                        .advanced(by: written)
                }
                written += Int(rubberband_retrieve(stretcher, outputPointers, UInt32(count)))
                continue
            }

            // available < 0 means all output has been retrieved after the final input.
            if available < 0 || endOfInputSent {
                break
            }
            feedInput(from: source)
        }

        if written < frames {
            Self.fillSilence(buffers, from: written, to: frames)
        }
        if written == 0 {
            isSilence.pointee = true
        }
        return noErr
    }

    /// Feeds the next block of input (start padding, then track audio) to the stretcher.
    /// Must be called with `lock` held.
    private func feedInput(from source: AVAudioPCMBuffer) {
        let required = max(Int(rubberband_get_samples_required(stretcher)), 1)

        if padFramesRemaining > 0 {
            let count = min(required, padFramesRemaining, Self.scratchFrames)
            for channel in 0..<channelCount {
                inputPointers[channel] = UnsafePointer(zeroBuffer)
            }
            rubberband_process(stretcher, inputPointers, UInt32(count), 0)
            padFramesRemaining -= count
            return
        }

        guard let channelData = source.floatChannelData else {
            endOfInputSent = true
            return
        }
        let remaining = max(Int(source.frameLength) - readPosition, 0)
        let count = min(required, remaining)
        for channel in 0..<channelCount {
            inputPointers[channel] = UnsafePointer(channelData[channel].advanced(by: readPosition))
        }
        let isFinal = count == remaining
        rubberband_process(stretcher, inputPointers, UInt32(count), isFinal ? 1 : 0)
        readPosition += count
        if isFinal {
            endOfInputSent = true
        }
    }

    /// Resets the stretcher and rewinds to the start. Must be called with `lock` held
    /// (or before the source is attached to an engine).
    private func resetLocked() {
        rubberband_reset(stretcher)
        rubberband_set_time_ratio(stretcher, 1.0 / appliedRate)
        rubberband_set_pitch_scale(stretcher, appliedPitch)
        readPosition = 0
        endOfInputSent = false
        // Pad the start with silence and drop the matching output delay, as
        // recommended for real-time mode, so the first beat isn't smeared or late.
        padFramesRemaining = Int(rubberband_get_preferred_start_pad(stretcher))
        outputFramesToDiscard = Int(rubberband_get_start_delay(stretcher))
    }

    private static func fillSilence(_ buffers: UnsafeMutableAudioBufferListPointer, from start: Int, to end: Int) {
        guard end > start else { return }
        for buffer in buffers {
            guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            data.advanced(by: start).update(repeating: 0, count: end - start)
        }
    }
}
