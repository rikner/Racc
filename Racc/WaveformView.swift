import SwiftUI

/// Draws a loudness envelope (see `WaveformEnvelope`) as a filled band mirrored
/// around the centre line.
struct WaveformView: View {
    /// Loudness values in 0...1, spread evenly across the full width.
    let envelope: [Float]
    var color: Color = Theme.deckA

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Canvas { context, size in
            guard let path = Self.bandPath(envelope: envelope, size: size, displayScale: displayScale) else { return }
            context.fill(path, with: .color(color))
        }
        .accessibilityHidden(true)
    }

    /// Builds the outline of the band: along the top from left to right, then back
    /// along the mirrored bottom. Uses one point per physical pixel at most.
    static func bandPath(envelope: [Float], size: CGSize, displayScale: CGFloat) -> Path? {
        guard !envelope.isEmpty, size.width > 0, size.height > 0 else { return nil }

        let columns = max(min(envelope.count, Int(size.width * displayScale)), 1)
        let midY = size.height / 2

        // Loudest value per column, so short peaks don't vanish when the envelope
        // has more values than there are pixels.
        let heights: [CGFloat] = (0..<columns).map { column in
            let start = column * envelope.count / columns
            let end = max((column + 1) * envelope.count / columns, start + 1)
            let loudest = envelope[start..<end].max() ?? 0
            return CGFloat(min(max(loudest, 0), 1)) * midY
        }
        let columnWidth = size.width / CGFloat(columns)
        func x(_ column: Int) -> CGFloat { (CGFloat(column) + 0.5) * columnWidth }

        var path = Path()
        path.move(to: CGPoint(x: 0, y: midY - heights[0]))
        for column in 0..<columns {
            path.addLine(to: CGPoint(x: x(column), y: midY - heights[column]))
        }
        path.addLine(to: CGPoint(x: size.width, y: midY - heights[columns - 1]))
        path.addLine(to: CGPoint(x: size.width, y: midY + heights[columns - 1]))
        for column in (0..<columns).reversed() {
            path.addLine(to: CGPoint(x: x(column), y: midY + heights[column]))
        }
        path.addLine(to: CGPoint(x: 0, y: midY + heights[0]))
        path.closeSubpath()
        return path
    }
}

#Preview {
    // A made-up track: intro, build, drop with kicks, breakdown, second drop.
    let envelope: [Float] = (0..<1024).map { i in
        let t = Float(i) / 1024
        let section: Float = t < 0.1 ? 0.3 : t < 0.25 ? 0.3 + (t - 0.1) * 3 : t < 0.5 ? 0.75 : t < 0.6 ? 0.2 : 0.8
        let kick: Float = (t > 0.25 && t < 0.5) || t > 0.6 ? (i % 16 < 2 ? 0.2 : 0) : 0
        return min(section + kick, 1)
    }
    WaveformView(envelope: envelope, color: Theme.deckA)
        .frame(width: 600, height: 100)
        .padding()
        .background(Theme.well)
}
