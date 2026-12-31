import SwiftUI
import Controls
import Waveform

enum DeckLayout {
    case left, right
}

struct DeckView: View {
    let deckName: String
    let layout: DeckLayout
    let accent: Color

    @ObservedObject var audioPlayer: AudioPlayer

    @State private var samples: [Float]?

    @State private var isLoadingFile = false
    @State private var loadingError: Error?

    @State private var audioFileURL: URL?
    @State private var sampleBuffer: SampleBuffer?
    /// Target position (0...1) while dragging on the waveform; nil when not dragging.
    @State private var seekPreview: Double?
    @State var isPlaying = false
    @State var pitchFaderValue: Float = 0.5
    @State var lowEqKnobValue: Float = 0
    @State var midEqKnobValue: Float = 0
    @State var highEqKnobValue: Float = 0

    private var header: some View {
        HStack(spacing: 10) {
            StatusLED(color: accent, isOn: audioPlayer.isPlaying)

            Text(deckName.uppercased())
                .font(.system(size: 13, weight: .heavy, design: .rounded))
                .tracking(1.8)
                .foregroundStyle(accent)

            Spacer()

            AudioFilePicker(selectedFileUrl: $audioFileURL)

            PlayPauseButton(isPlaying: .init(
                get: { audioPlayer.isPlaying },
                set: { newValue in
                    if newValue {
                        audioPlayer.play()
                    } else {
                        audioPlayer.pause()
                    }
                }
            ), disabled: audioFileURL == nil, accent: accent)
        }
        .buttonStyle(DeckButtonStyle(accent: accent))
    }

    private var trackTitle: some View {
        HStack(spacing: 8) {
            Text(audioFileURL?.lastPathComponent ?? "— no track loaded —")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(audioFileURL == nil ? Theme.textDim : Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            if audioFileURL != nil {
                // The text only changes once per second, so 10 updates per second is plenty.
                // While dragging on the waveform, show the target time instead.
                TimelineView(.animation(minimumInterval: 0.1, paused: !audioPlayer.isPlaying)) { _ in
                    PlaybackTimeLabel(
                        elapsed: seekPreview.map { $0 * audioPlayer.duration } ?? audioPlayer.currentTime,
                        duration: audioPlayer.duration
                    )
                }
            }
        }
    }

    private var waveForm: some View {
        let waveformHeight: CGFloat = 100

        return Group {
            if isLoadingFile {
                ProgressView("Loading waveform...")
                    .font(.legend())
                    .tint(accent)
                    .foregroundStyle(Theme.textSecondary)
            } else if let sampleBuffer = sampleBuffer {
                Waveform(samples: sampleBuffer)
                    .foregroundColor(accent)
                    .overlay(alignment: .center) {
                        // Centre line, so quiet passages still read as a signal.
                        Rectangle()
                            .fill(accent.opacity(0.35))
                            .frame(height: 1)
                    }
                    .overlay {
                        // The position isn't @Published, so poll it every frame while playing.
                        // Scoped tightly so only the playhead redraws, not the waveform.
                        TimelineView(.animation(paused: !audioPlayer.isPlaying)) { _ in
                            Playhead(progress: audioPlayer.progress)
                        }
                    }
                    .overlay {
                        if let seekPreview {
                            Playhead(progress: seekPreview, color: accent)
                        }
                    }
                    .overlay {
                        GeometryReader { proxy in
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(seekGesture(in: proxy.size))
                        }
                    }
            } else if let error = loadingError {
                Text(error.localizedDescription)
                    .font(.legend())
                    .foregroundStyle(Theme.danger)
                    .padding(.horizontal)
                    .multilineTextAlignment(.center)
            } else {
                Image(systemName: "waveform")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(Theme.textDim)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: waveformHeight)
        .wellStyle()
    }

    /// Click/tap jumps straight to that spot. Dragging shows a ghost playhead and the
    /// target time while the music keeps playing; the jump happens on release.
    /// Dragging well above or below the waveform cancels.
    private func seekGesture(in size: CGSize) -> some Gesture {
        let cancelMargin: CGFloat = 40

        func isCancelled(_ location: CGPoint) -> Bool {
            location.y < -cancelMargin || location.y > size.height + cancelMargin
        }

        return DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard size.width > 0, !isCancelled(value.location) else {
                    seekPreview = nil
                    return
                }
                seekPreview = min(max(value.location.x / size.width, 0), 1)
            }
            .onEnded { value in
                if let target = seekPreview, !isCancelled(value.location) {
                    audioPlayer.seek(toProgress: target)
                }
                seekPreview = nil
            }
    }

    @ViewBuilder
    private var pitchFader: some View {
        VStack(spacing: 8) {
            Text("Pitch")
                .legendLabel()

            GeometryReader { proxy in
                let height = min(280, proxy.size.height)
                let width = max(28, height / 6)

                VStack {
                    Spacer(minLength: 0)

                    ModWheel(value: $pitchFaderValue)
                        .backgroundColor(Theme.well)
                        .foregroundColor(accent)
                        .cornerRadius(Theme.controlCorner)
                        .frame(width: width, height: height)
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.controlCorner)
                                .strokeBorder(Theme.stroke, lineWidth: 1)
                        )
                        .onChange(of: pitchFaderValue) { audioPlayer.setModWheel(value: $1) }

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity)
            }

            KeyLockButton(isOn: $audioPlayer.isKeyLockEnabled, accent: accent)
        }
    }

    private var equalizerControl: some View {
        VStack(spacing: 8) {
            Text("EQ")
                .legendLabel()

            Equalizer(
                hi: $highEqKnobValue,
                mid: $midEqKnobValue,
                lo: $lowEqKnobValue,
                accent: accent
            )
            .onChange(of: highEqKnobValue) { audioPlayer.setHighEQ(value: $1) }
            .onChange(of: midEqKnobValue) { audioPlayer.setMidEQ(value: $1) }
            .onChange(of: lowEqKnobValue) { audioPlayer.setLowEQ(value: $1) }
        }
    }

    var body: some View {
        VStack(spacing: 12) {
            header

            waveForm

            trackTitle

            HStack(spacing: 16) {
                if layout == .left {
                    pitchFader
                    equalizerControl
                } else {
                    equalizerControl
                    pitchFader
                }
            }
        }
        .padding(16)
        .panelStyle(accent: accent)
        .onChange(of: audioFileURL) { _, newURL in
            if let url = newURL {
                isLoadingFile = true
                loadingError = nil

                audioPlayer.loadFile(url: url)

                Task.detached(priority: .userInitiated) {
                    // A loudness overview instead of raw peaks, so loud masters don't
                    // render as a solid block (see WaveformEnvelope).
                    let result = Result {
                        WaveformEnvelope.waveformSamples(from: try WaveformEnvelope.compute(url: url))
                    }
                    await MainActor.run {
                        // Ignore results for a track that has since been replaced.
                        guard audioFileURL == url else { return }
                        switch result {
                        case .success(let samples):
                            sampleBuffer = SampleBuffer(samples: samples)
                        case .failure(let error):
                            sampleBuffer = nil
                            loadingError = error
                        }
                        isLoadingFile = false
                    }
                }
            } else {
                audioPlayer.stop()
                sampleBuffer = nil
                isLoadingFile = false
                loadingError = nil
            }
        }
    }
}


struct Equalizer: View {
    @Binding var hi: Float
    @Binding var mid: Float
    @Binding var lo: Float
    var accent: Color = Theme.deckA

    let range: ClosedRange<Float> = -36 ... 12
    private let maxHeight : CGFloat = 80

    var body: some View {
        VStack {
            knob("Hi", value: $hi)
            knob("Mid", value: $mid)
            knob("Lo", value: $lo)
        }
    }

    private func knob(_ label: String, value: Binding<Float>) -> some View {
        ArcKnob(label, value: value, range: range)
            .backgroundColor(Theme.controlTrack)
            .foregroundColor(accent)
            .frame(maxHeight: maxHeight)
    }
}


/// Vertical line marking a playback position over the waveform.
struct Playhead: View {
    /// Position as a fraction of the track (0...1).
    let progress: Double
    var color: Color = Theme.textPrimary

    var body: some View {
        GeometryReader { proxy in
            Rectangle()
                .fill(color)
                .frame(width: 2)
                .shadow(color: .black.opacity(0.6), radius: 2)
                .offset(x: progress * proxy.size.width - 1)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}


/// Elapsed and remaining time of a track, e.g. "1:23  -2:45".
struct PlaybackTimeLabel: View {
    let elapsed: TimeInterval
    let duration: TimeInterval

    var body: some View {
        let remaining = max(duration - elapsed, 0)

        HStack(spacing: 8) {
            Text(Self.format(elapsed))
                .foregroundStyle(Theme.textSecondary)
            Text(verbatim: "-" + Self.format(remaining))
                .foregroundStyle(Theme.textDim)
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Elapsed \(Self.format(elapsed)), remaining \(Self.format(remaining))")
    }

    private static func format(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .minuteSecond))
    }
}


/// Toggles key lock: when lit, the pitch stays the same while the speed changes.
struct KeyLockButton: View {
    @Binding var isOn: Bool
    var accent: Color = Theme.deckA

    var body: some View {
        Button {
            isOn.toggle()
        } label: {
            Label("Key", systemImage: isOn ? "lock.fill" : "lock.open")
                .labelStyle(.titleAndIcon)
                .font(.legend())
                .frame(height: 16)
        }
        .buttonStyle(DeckButtonStyle(accent: accent, isActive: isOn))
        .help(isOn ? "Key lock on: pitch stays the same when changing speed"
                   : "Key lock off: pitch follows speed")
        .accessibilityLabel("Key lock")
        .accessibilityValue(isOn ? "On" : "Off")
    }
}


struct PlayPauseButton: View {
    @Binding var isPlaying: Bool
    var disabled: Bool
    var accent: Color = Theme.deckA

    var body: some View {
        Button {
            isPlaying.toggle()
        } label: {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .frame(width: 44, height: 16)
        }
        .buttonStyle(DeckButtonStyle(accent: accent, isActive: isPlaying))
        .disabled(disabled)
    }
}
