import SwiftUI

/// Holly's face. The mouth follows her voice, and she sleeps when no conversation is active.
struct HollyFaceView: View {
    let isAwake: Bool
    let voiceLevel: (Date) -> Double

    private static let features = Color(red: 0.09, green: 0.23, blue: 0.17)

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: !isAwake)) { timeline in
            Image(.hollyHead)
                .resizable()
                .scaledToFit()
                .overlay {
                    Canvas { context, size in
                        // The coordinates are the same as in scripts/make_artwork.py.
                        context.scaleBy(x: size.width / 840, y: size.height / 840)
                        context.translateBy(x: -92, y: -133)
                        drawEyes(in: context, openness: isAwake ? eyeOpenness(at: timeline.date) : 0)
                        drawMouth(in: context, openness: isAwake ? voiceLevel(timeline.date) : 0)
                    }
                }
        }
        .accessibilityElement()
        .accessibilityLabel(isAwake ? "Holly is awake" : "Holly is asleep")
    }

    private func eyeOpenness(at date: Date) -> Double {
        let blink = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 4.3) / 0.18
        return blink < 1 ? abs(2 * blink - 1) : 1
    }

    private func drawEyes(in context: GraphicsContext, openness: Double) {
        for x in [404.0, 620.0] {
            if openness < 0.2 {
                var lid = Path()
                lid.move(to: CGPoint(x: x - 38, y: 612))
                lid.addQuadCurve(to: CGPoint(x: x + 38, y: 612), control: CGPoint(x: x, y: 646))
                context.stroke(lid, with: .color(Self.features), style: StrokeStyle(lineWidth: 18, lineCap: .round))
            } else {
                let height = 100 * openness
                context.fill(Path(ellipseIn: CGRect(x: x - 37, y: 612 - height / 2, width: 74, height: height)), with: .color(Self.features))
                let shine = 26 * openness
                context.fill(Path(ellipseIn: CGRect(x: x, y: 612 - 20 * openness - shine / 2, width: 26, height: shine)), with: .color(.white))
            }
        }
    }

    /// A smile that opens into a mouth.
    private func drawMouth(in context: GraphicsContext, openness: Double) {
        let left = CGPoint(x: 430, y: 716), right = CGPoint(x: 594, y: 716)
        var mouth = Path()
        mouth.move(to: left)
        mouth.addQuadCurve(to: right, control: CGPoint(x: 512, y: 800 - 70 * openness))
        mouth.addQuadCurve(to: left, control: CGPoint(x: 512, y: 800 + 110 * openness))
        context.fill(mouth, with: .color(Self.features))
        context.stroke(mouth, with: .color(Self.features), style: StrokeStyle(lineWidth: 24, lineCap: .round, lineJoin: .round))
    }
}

#Preview {
    HollyFaceView(isAwake: true) { abs(sin($0.timeIntervalSinceReferenceDate * 6)) }
}
