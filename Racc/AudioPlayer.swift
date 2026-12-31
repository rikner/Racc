import AVFoundation

class AudioPlayer: ObservableObject {
    var audioFile: AVAudioFile?
    
    private var engine: AVAudioEngine
    /// Time-stretching source: changes playback speed while keeping the pitch stable.
    private let stretchSource: TimeStretchSource
    private let sourceNode: AVAudioSourceNode
    /// Incremented on every load so a slow, outdated decode can't replace a newer track.
    private var loadGeneration = 0
    private let equalizerNode = AVAudioUnitEQ(numberOfBands: 3)
    
    let mixerNode = AVAudioMixerNode()

    @Published private(set) var isPlaying: Bool = false

    /// Key lock: when on, speed changes keep the original pitch (time-stretching).
    /// When off, pitch follows speed like a turntable.
    @Published var isKeyLockEnabled: Bool = true {
        didSet { stretchSource.isKeyLocked = isKeyLockEnabled }
    }
    
    // MARK: Playback position
    // Not @Published: the position changes on every audio buffer. Poll these from
    // the UI instead (e.g. with a TimelineView) while the deck is playing.

    /// Length of the loaded track in seconds, or 0 if no track is loaded.
    var duration: TimeInterval {
        guard let audioFile else { return 0 }
        return Double(audioFile.length) / audioFile.fileFormat.sampleRate
    }

    /// Current playback position in seconds.
    var currentTime: TimeInterval {
        Double(stretchSource.framesPlayed) / stretchSource.format.sampleRate
    }

    /// Current playback position as a fraction of the track (0...1).
    var progress: Double {
        let total = stretchSource.totalFrames
        guard total > 0 else { return 0 }
        return min(max(Double(stretchSource.framesPlayed) / Double(total), 0), 1)
    }

    /// Jumps to a position given as a fraction of the track (0...1). Works while playing
    /// (with a short crossfade) and while paused. Ignored until the track has finished decoding.
    func seek(toProgress fraction: Double) {
        let total = stretchSource.totalFrames
        guard total > 0 else { return }
        let clamped = min(max(fraction, 0), 1)
        stretchSource.seek(to: Int(clamped * Double(total)))
    }

    /// Configure EQ Bands (Low, Mid, High)
    private func configureEqualizer() {
        // Band 0: Low Shelf
        let lowBand = equalizerNode.bands[0]
        lowBand.filterType = .lowShelf
        lowBand.frequency = 120.0
        lowBand.gain = 0.0
        lowBand.bypass = false

        // Band 1: Mid Parametric/Peaking
        let midBand = equalizerNode.bands[1]
        midBand.filterType = .parametric
        midBand.frequency = 1000.0
        midBand.bandwidth = 1.0
        midBand.gain = 0.0
        midBand.bypass = false

        // Band 2: High Shelf
        let highBand = equalizerNode.bands[2]
        highBand.filterType = .highShelf
        highBand.frequency = 5000.0
        highBand.gain = 0.0
        highBand.bypass = false
    }
    

    init(attachTo engine: AVAudioEngine, toBus bus: AVAudioNodeBus) {
        self.engine = engine

        // Render at the hardware rate so the engine doesn't resample our output.
        let hardwareSampleRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        let stretchSource = TimeStretchSource(sampleRate: hardwareSampleRate > 0 ? hardwareSampleRate : 44_100)
        self.stretchSource = stretchSource
        self.sourceNode = AVAudioSourceNode(format: stretchSource.format) { isSilence, _, frameCount, bufferList in
            stretchSource.render(isSilence: isSilence, frameCount: frameCount, bufferList: bufferList)
        }

        engine.attach(sourceNode)
        engine.attach(mixerNode)
        engine.attach(equalizerNode)
        
        configureEqualizer()

        // Time-stretching Source -> Equalizer
        engine.connect(sourceNode, to: equalizerNode, format: stretchSource.format)
        
        // Equalizer -> This player's MixerNode
        // Effect units can't resample, so the EQ's output must use the same format as its input.
        // (Its default output format is 44.1 kHz, which fails if the source runs at e.g. 48 kHz.)
        engine.connect(equalizerNode, to: mixerNode, format: stretchSource.format)

        // This player's MixerNode -> Engine's MainMixerNode (or another upstream mixer) on the specified bus
        let mixerOutputFormat = mixerNode.outputFormat(forBus: 0)
        engine.connect(
            mixerNode,
            to: engine.mainMixerNode,
            fromBus: 0,
            toBus: bus,
            format: mixerOutputFormat
        )
    }

    func loadFile(url: URL) {
        guard sourceNode.engine == engine else {
             return print("AudioPlayer: SourceNode not attached to the assigned engine. Cannot load file.")
        }

        do {
            audioFile = try AVAudioFile(forReading: url)
        } catch {
            return print("AudioPlayer: Error loading audio file \(url.lastPathComponent): \(error.localizedDescription)")
        }

        stop()
        stretchSource.setBuffer(nil)

        // Decoding the whole track takes a moment, so do it off the main thread.
        loadGeneration += 1
        let generation = loadGeneration
        let format = stretchSource.format
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let buffer = try AudioFileDecoder.decode(url: url, to: format)
                await self?.installDecodedBuffer(buffer, generation: generation, url: url)
            } catch {
                print("AudioPlayer: Error decoding audio file \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }

    /// Hands a decoded track to the stretcher, unless a newer load has started meanwhile.
    @MainActor
    private func installDecodedBuffer(_ buffer: AVAudioPCMBuffer, generation: Int, url: URL) {
        guard loadGeneration == generation else { return }
        stretchSource.setBuffer(buffer)
        print("AudioPlayer: Loaded file \(url.lastPathComponent)")
    }
    
    func setVolume(_ volume: Float) {
        mixerNode.volume = max(0.0, min(1.0, volume))
    }
    
    func setModWheel(value: Float) {
        let a: Float = 0.8
        let b: Float = 1.2
        // Rubber Band changes the tempo without changing the pitch.
        stretchSource.rate = Double(a + (value * (b - a)))
    }
    
    private func mapToDB(_ value: Float) -> Float {
        let minDB: Float = -24.0
        let maxDB: Float = 6.0
        // Ensure input value is clamped between 0.0 and 1.0
        let clampedValue = max(0.0, min(1.0, value))
        let a = minDB + (clampedValue * (maxDB - minDB))
        return a
    }

    func setLowEQ(value: Float) {
        guard equalizerNode.bands.indices.contains(0) else { return }
        equalizerNode.bands[0].gain = value //mapToDB(value)
    }

    func setMidEQ(value: Float) {
        guard equalizerNode.bands.indices.contains(1) else { return }
        equalizerNode.bands[1].gain = value //mapToDB(value)
    }

    func setHighEQ(value: Float) {
        guard equalizerNode.bands.indices.contains(2) else { return }
        equalizerNode.bands[2].gain = value //mapToDB(value)
    }

    func play() {
        guard audioFile != nil else {
            return print("AudioPlayer: Cannot play. No audio file loaded.")
        }
        
        guard sourceNode.engine == engine else {
            print("AudioPlayer: Cannot play. Node not attached to its assigned engine.")
            return
        }

        if !stretchSource.isPlaying {
            do {
                if !engine.isRunning {
                    try engine.start()
                }
                stretchSource.isPlaying = true
                isPlaying = true
                print("AudioPlayer: Play command issued.")
            } catch {
                print("AudioPlayer: Error playing audio: \(error.localizedDescription)")
            }
        }
    }

    func pause() {
        if stretchSource.isPlaying {
            stretchSource.isPlaying = false
            isPlaying = false
        }
    }

    /// Stops playback and rewinds to the start of the track.
    func stop() {
        stretchSource.isPlaying = false
        stretchSource.rewind()
        isPlaying = false
    }
}
