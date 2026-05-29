import SwiftUI
import Vision
import DockKit

struct FaceDetectionOverlayView: View {
    let observations: [VNFaceObservation]
    let mirrored: Bool
    let showLandmarks: Bool
    let dockSubject: DockAccessory.TrackedPerson?

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let lineWidth = max(size.width, size.height) * 0.004
            let dotRadius = max(size.width, size.height) * 0.005

            ZStack {
                ForEach(Array(observations.enumerated()), id: \.offset) { _, observation in
                    let rect = Self.rect(for: observation.boundingBox, in: size, mirrored: mirrored)

                    Rectangle()
                        .stroke(Color.green, lineWidth: lineWidth)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)

                    if showLandmarks {
                        landmarkDots(for: observation, in: size, dotRadius: dotRadius)
                    }
                }

                if let dockSubject,
                   let largestObservation = Self.largestObservation(in: observations) {
                    let rect = Self.rect(for: largestObservation.boundingBox, in: size, mirrored: mirrored)

                    Text("🗣")
                        .font(.system(size: 36))
                        .foregroundColor(.green)
                        .opacity(dockSubject.speakingConfidence ?? 0)
                        .position(x: rect.minX, y: rect.minY)

                    Text("👀")
                        .font(.system(size: 36))
                        .foregroundColor(.blue)
                        .opacity(dockSubject.lookingAtCameraConfidence ?? 0)
                        .position(x: rect.maxX, y: rect.minY)
                }
            }
            .frame(width: size.width, height: size.height)
        }
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func landmarkDots(for observation: VNFaceObservation, in size: CGSize, dotRadius: CGFloat) -> some View {
        if let landmarks = observation.landmarks {
            landmarkDots(landmarks.leftEye, color: .red, observation: observation, in: size, dotRadius: dotRadius)
            landmarkDots(landmarks.rightEye, color: .cyan, observation: observation, in: size, dotRadius: dotRadius)
            landmarkDots(landmarks.nose, color: .yellow, observation: observation, in: size, dotRadius: dotRadius)
            landmarkDots(landmarks.outerLips, color: .orange, observation: observation, in: size, dotRadius: dotRadius)
        }
    }

    @ViewBuilder
    private func landmarkDots(_ region: VNFaceLandmarkRegion2D?, color: Color, observation: VNFaceObservation, in size: CGSize, dotRadius: CGFloat) -> some View {
        if let region {
            ForEach(Array(region.normalizedPoints.enumerated()), id: \.offset) { _, point in
                let position = Self.point(for: point, in: observation.boundingBox, size: size, mirrored: mirrored)

                Circle()
                    .fill(color)
                    .frame(width: dotRadius * 2, height: dotRadius * 2)
                    .position(position)
            }
        }
    }

    private static func largestObservation(in observations: [VNFaceObservation]) -> VNFaceObservation? {
        observations.max { lhs, rhs in
            lhs.boundingBox.width * lhs.boundingBox.height < rhs.boundingBox.width * rhs.boundingBox.height
        }
    }

    private static func rect(for box: CGRect, in size: CGSize, mirrored: Bool) -> CGRect {
        let width = box.width * size.width
        let height = box.height * size.height
        let x = (mirrored ? 1 - box.origin.x - box.width : box.origin.x) * size.width
        let y = (1 - box.origin.y - box.height) * size.height

        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func point(for point: CGPoint, in box: CGRect, size: CGSize, mirrored: Bool) -> CGPoint {
        let normalizedX = box.origin.x + point.x * box.width
        let normalizedY = box.origin.y + point.y * box.height
        let x = (mirrored ? 1 - normalizedX : normalizedX) * size.width
        let y = (1 - normalizedY) * size.height

        return CGPoint(x: x, y: y)
    }
}