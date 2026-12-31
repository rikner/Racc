import AVFoundation
import Synchronization
import os

/// Connects a `StretchedTrackReader` to the real-time audio thread.
///
/// This type is only about *threading*; the actual playback logic lives in
/// `StretchedTrackReader`, and the Rubber Band specifics in `RubberBandStretcher`.
///
/// Threading model:
/// - `render(...)` runs on the real-time audio thread. It never blocks: it only
///   *try*-locks and outputs silence if the lock is held by another thread.
/// - Speed, key lock, play/pause and seeks during playback are passed through atomics,
///   so moving a control never makes the render thread miss a buffer. They are applied
///   to the reader on the render thread.
/// - Loading a track and seeking while paused take the lock briefly on the calling thread.
final class TimeStretchSource: @unchecked Sendable {
    /// The format produced by this source (deinterleaved Float32).
    let format: AVAudioFormat

    // Lock-free state shared with the render thread.
    private let requestedRate = Atomic<UInt64>(1.0.bitPattern)
    private let playing = Atomic<Bool>(false)
    private let keyLocked = Atomic<Bool>(true)
    /// Seek target in track frames requested while playing, or -1 if none.
    private let pendingSeek = Atomic<Int>(-1)
    /// Mirrors of the reader's position and track length that the UI can read without locking.
    private let playedFrames = Atomic<Int>(0)
    private let trackFrames = Atomic<Int>(0)

    // Guarded by `lock`.
    private let lock = UnfairLock()
    private let reader: StretchedTrackReader
    /// Frames left in the fade-in that follows a seek.
    private var fadeInFramesRemaining = 0

    /// Length of the fade-out/fade-in around a seek (~5 ms), which avoids clicks.
    private let fadeFrames: Int

    init(sampleRate: Double, channels: AVAudioChannelCount = 2) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else {
            fatalError("TimeStretchSource: Unsupported format \(sampleRate) Hz / \(channels) ch")
        }
        self.format = format
        self.fadeFrames = max(Int(sampleRate * 0.005), 1)
        self.reader = StretchedTrackReader(sampleRate: sampleRate, channels: Int(channels))
    }

    // MARK: - Control (any non-real-time thread)

    /// Playback speed, where 1.0 is the original tempo.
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

    /// Number of track frames that have been played so far. Lock-free; safe to poll from the UI.
    var framesPlayed: Int { playedFrames.load(ordering: .relaxed) }

    /// Length of the loaded track in frames, or 0 if none is loaded yet.
    var totalFrames: Int { trackFrames.load(ordering: .relaxed) }

    /// Replaces the current track and rewinds to the start. The buffer must be in `format`.
    func setBuffer(_ buffer: AVAudioPCMBuffer?) {
        precondition(buffer == nil || buffer?.format == format, "Buffer must match TimeStretchSource.format")
        let previous = lock.withLock {
            pendingSeek.store(-1, ordering: .relaxed)
            trackFrames.store(Int(buffer?.frameLength ?? 0), ordering: .relaxed)
            let previous = reader.replaceTrack(with: buffer)
            didSeekLocked()
            return previous
        }
        // Release the previous (possibly large) buffer outside the lock.
        withExtendedLifetime(previous) {}
    }

    /// Rewinds playback to the start of the track.
    func rewind() {
        seek(to: 0)
    }

    /// Jumps to `frame` (in track frames).
    ///
    /// While playing, the jump is handed to the render thread, which fades the current
    /// audio out, jumps and fades back in so there is no click. While paused, the
    /// position changes immediately.
    func seek(to frame: Int) {
        let target = max(frame, 0)
        if playing.load(ordering: .relaxed) {
            pendingSeek.store(target, ordering: .relaxed)
        } else {
            lock.withLock {
                pendingSeek.store(-1, ordering: .relaxed)
                reader.seek(to: target)
                didSeekLocked()
            }
        }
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

        guard playing.load(ordering: .relaxed), lock.tryLock() else {
            buffers.fillSilence(from: 0, to: frames)
            isSilence.pointee = true
            return noErr
        }
        defer { lock.unlock() }

        // Apply control changes here so they never overlap the stretcher's processing.
        let rate = Double(bitPattern: requestedRate.load(ordering: .relaxed))
        reader.setSpeed(rate, keyLocked: keyLocked.load(ordering: .relaxed))

        var cursor = 0
        let seekTarget = pendingSeek.exchange(-1, ordering: .relaxed)
        if seekTarget >= 0 {
            cursor = renderSeekFadeOut(into: buffers, frameCount: frames)
            reader.seek(to: seekTarget)
            didSeekLocked()
        }

        let produced = reader.read(into: buffers, at: cursor, frameCount: frames - cursor)
        applyFadeIn(to: buffers, at: cursor, frameCount: produced)
        playedFrames.store(Int(reader.position), ordering: .relaxed)

        let end = cursor + produced
        buffers.fillSilence(from: end, to: frames)
        if end == 0 {
            isSilence.pointee = true
        }
        return noErr
    }

    // MARK: - Seek crossfade (lock held)

    /// Renders a short fade-out at the current position. Returns the number of frames used.
    private func renderSeekFadeOut(into buffers: UnsafeMutableAudioBufferListPointer, frameCount: Int) -> Int {
        let fadeOutFrames = min(fadeFrames, frameCount)
        let produced = reader.read(into: buffers, at: 0, frameCount: fadeOutFrames)
        buffers.applyGainRamp(at: 0, frameCount: produced, from: 1, to: 0)
        buffers.fillSilence(from: produced, to: fadeOutFrames)
        return fadeOutFrames
    }

    /// Continues the fade-in that follows a seek, if one is in progress.
    private func applyFadeIn(to buffers: UnsafeMutableAudioBufferListPointer, at offset: Int, frameCount: Int) {
        guard fadeInFramesRemaining > 0, frameCount > 0 else { return }
        let count = min(fadeInFramesRemaining, frameCount)
        let done = fadeFrames - fadeInFramesRemaining
        buffers.applyGainRamp(
            at: offset,
            frameCount: count,
            from: Float(done) / Float(fadeFrames),
            to: Float(done + count) / Float(fadeFrames)
        )
        fadeInFramesRemaining -= count
    }

    /// Bookkeeping after the reader jumped: publish the new position and fade in,
    /// since starting mid-track could otherwise begin with a click.
    private func didSeekLocked() {
        playedFrames.store(Int(reader.position), ordering: .relaxed)
        fadeInFramesRemaining = fadeFrames
    }
}

/// `os_unfair_lock` wrapper with a non-blocking `tryLock()` for the render thread.
/// (`OSAllocatedUnfairLock` would require the guarded state to be `Sendable`.)
private final class UnfairLock: @unchecked Sendable {
    private let pointer: UnsafeMutablePointer<os_unfair_lock>

    init() {
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: os_unfair_lock())
    }

    deinit {
        pointer.deinitialize(count: 1)
        pointer.deallocate()
    }

    func tryLock() -> Bool { os_unfair_lock_trylock(pointer) }
    func unlock() { os_unfair_lock_unlock(pointer) }

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(pointer)
        defer { os_unfair_lock_unlock(pointer) }
        return try body()
    }
}
