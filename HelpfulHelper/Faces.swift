import Vision
import UIKit
import CoreML

class Faces {
    static let facesConfig: MLModelConfiguration = {
        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine
        return config
    }()

    private static let facesModel: MLModel = (try! adaface_ir50_int8(configuration: facesConfig).model)

    /// Call this off the main thread. The first load after an install can take longer than iOS allows for startup.
    static func loadModel() {
        _ = facesModel
    }

    func findFaces(image: UIImage) -> [(bbox: CGRect, embedding: [Float], aligned: CGImage)] {
        var faces: [(bbox: CGRect, embedding: [Float], aligned: CGImage)] = []
        let landmarkReq = VNDetectFaceLandmarksRequest()

        guard let photoImage = image.cgImage else { return [] }
        let handler = VNImageRequestHandler(cgImage: photoImage,
                                            orientation: CGImagePropertyOrientation(image.imageOrientation),
                                            options: [:])

        try? handler.perform([landmarkReq])
        guard let faceObservations = landmarkReq.results else { return [] }

        for faceObservation in faceObservations {
            guard faceObservation.confidence >= 0.5 else { continue }

            if let alignedFace = alignFace(observation: faceObservation, image: photoImage),
               let faceVector = getFaceEmbedding(image: alignedFace) {
                faces.append((bbox: faceObservation.boundingBox, embedding: faceVector, aligned: alignedFace))
            } else if let faceCroppedImage = cropFace(observation: faceObservation, image: photoImage),
                      let faceVector = getFaceEmbedding(image: faceCroppedImage) {
                faces.append((bbox: faceObservation.boundingBox, embedding: faceVector, aligned: faceCroppedImage))
            }
        }

        return faces
    }

    private static let refLeftEye = CGPoint(x: 38.29, y: 51.70)
    private static let refRightEye = CGPoint(x: 73.53, y: 51.50)
    private static let refNose = CGPoint(x: 56.03, y: 71.74)
    private static let refLeftMouth = CGPoint(x: 41.55, y: 92.37)
    private static let refRightMouth = CGPoint(x: 70.73, y: 92.20)

    private static func landmarkCenter(_ points: [CGPoint]) -> CGPoint {
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        let n = CGFloat(points.count)
        return CGPoint(x: sum.x / n, y: sum.y / n)
    }

    private static func similarityTransform(src: [CGPoint], dst: [CGPoint]) -> (a: CGFloat, b: CGFloat, tx: CGFloat, ty: CGFloat) {
        var ata = [[CGFloat]](repeating: [CGFloat](repeating: 0, count: 4), count: 4)
        var atb = [CGFloat](repeating: 0, count: 4)

        for i in 0..<src.count {
            let sx = src[i].x, sy = src[i].y
            let dx = dst[i].x, dy = dst[i].y
            let r1: [CGFloat] = [sx, -sy, 1, 0]
            let r2: [CGFloat] = [sy, sx, 0, 1]

            for j in 0..<4 {
                for k in 0..<4 {
                    ata[j][k] += r1[j] * r1[k] + r2[j] * r2[k]
                }
                atb[j] += r1[j] * dx + r2[j] * dy
            }
        }

        var aug = ata.enumerated().map { index, row in row + [atb[index]] }
        for col in 0..<4 {
            var maxRow = col
            var maxVal = abs(aug[col][col])
            for row in (col + 1)..<4 where abs(aug[row][col]) > maxVal {
                maxVal = abs(aug[row][col])
                maxRow = row
            }
            if maxRow != col { aug.swapAt(col, maxRow) }

            let pivot = aug[col][col]
            guard abs(pivot) > 1e-12 else { return (1, 0, 0, 0) }

            for row in (col + 1)..<4 {
                let factor = aug[row][col] / pivot
                for k in col..<5 {
                    aug[row][k] -= factor * aug[col][k]
                }
            }
        }

        var x = [CGFloat](repeating: 0, count: 4)
        for col in stride(from: 3, through: 0, by: -1) {
            var sum = aug[col][4]
            for k in (col + 1)..<4 {
                sum -= aug[col][k] * x[k]
            }
            x[col] = sum / aug[col][col]
        }
        return (x[0], x[1], x[2], x[3])
    }

    private func alignFace(observation: VNFaceObservation, image: CGImage) -> CGImage? {
        guard let landmarks = observation.landmarks,
              let leftEye = landmarks.leftEye,
              let rightEye = landmarks.rightEye else {
            return nil
        }

        let imageWidth = CGFloat(image.width)
        let imageHeight = CGFloat(image.height)
        let bbox = observation.boundingBox

        func landmarkToImage(_ point: CGPoint) -> CGPoint {
            let x = (bbox.origin.x + point.x * bbox.width) * imageWidth
            let y = (1.0 - (bbox.origin.y + point.y * bbox.height)) * imageHeight
            return CGPoint(x: x, y: y)
        }

        let leftEyeCenter = landmarkToImage(Faces.landmarkCenter(leftEye.normalizedPoints))
        let rightEyeCenter = landmarkToImage(Faces.landmarkCenter(rightEye.normalizedPoints))
        var srcPoints = [leftEyeCenter, rightEyeCenter]
        var dstPoints = [Faces.refLeftEye, Faces.refRightEye]

        if let nose = landmarks.nose {
            srcPoints.append(landmarkToImage(Faces.landmarkCenter(nose.normalizedPoints)))
            dstPoints.append(Faces.refNose)
        }

        if let outerLips = landmarks.outerLips {
            let lipPoints = outerLips.normalizedPoints
            if lipPoints.count >= 2,
               let leftMouth = lipPoints.min(by: { $0.x < $1.x }),
               let rightMouth = lipPoints.max(by: { $0.x < $1.x }) {
                srcPoints.append(landmarkToImage(leftMouth))
                srcPoints.append(landmarkToImage(rightMouth))
                dstPoints.append(Faces.refLeftMouth)
                dstPoints.append(Faces.refRightMouth)
            }
        }

        let (a, b, tx, ty) = Faces.similarityTransform(src: srcPoints, dst: dstPoints)
        let transform = CGAffineTransform(a: a, b: b, c: -b, d: a, tx: tx, ty: ty)

        let outputSize = 112
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: outputSize, height: outputSize))
        let uiImage = renderer.image { ctx in
            let cgCtx = ctx.cgContext
            cgCtx.interpolationQuality = .high
            cgCtx.concatenate(transform)
            UIImage(cgImage: image).draw(in: CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        }
        return uiImage.cgImage
    }

    private func cropFace(observation: VNFaceObservation, image: CGImage) -> CGImage? {
        var box = VNImageRectForNormalizedRect(observation.boundingBox, image.width, image.height)
        box.origin = CGPoint(x: box.minX, y: CGFloat(image.height) - box.maxY)
        return image.cropping(to: box)
    }

    private func preprocess(image: CGImage) -> MLMultiArray? {
        let size = 112
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerPixel = 4
        let bytesPerRow = bytesPerPixel * size
        var pixelData = [UInt8](repeating: 0, count: size * size * bytesPerPixel)

        guard let context = CGContext(data: &pixelData,
                                      width: size,
                                      height: size,
                                      bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            return nil
        }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))

        guard let array = try? MLMultiArray(shape: [1, 3, NSNumber(value: size), NSNumber(value: size)], dataType: .float32) else {
            return nil
        }

        let channelStride = size * size
        for y in 0..<size {
            for x in 0..<size {
                let pixelIndex = (y * size + x) * bytesPerPixel
                let r = Float(pixelData[pixelIndex]) / 127.5 - 1.0
                let g = Float(pixelData[pixelIndex + 1]) / 127.5 - 1.0
                let b = Float(pixelData[pixelIndex + 2]) / 127.5 - 1.0
                let offset = y * size + x
                array[offset] = NSNumber(value: b)
                array[channelStride + offset] = NSNumber(value: g)
                array[2 * channelStride + offset] = NSNumber(value: r)
            }
        }
        return array
    }

    func getFaceEmbedding(image: CGImage) -> [Float]? {
        guard let inputArray = preprocess(image: image),
              let inputFeatures = try? MLDictionaryFeatureProvider(dictionary: ["input": MLFeatureValue(multiArray: inputArray)]),
              let prediction = try? Self.facesModel.prediction(from: inputFeatures),
              let firstName = prediction.featureNames.first,
              let outputVal = prediction.featureValue(for: firstName)?.multiArrayValue else {
            return nil
        }

        var embedding = (0..<outputVal.count).map { Float(truncating: outputVal[$0]) }
        let norm = sqrt(embedding.reduce(0) { $0 + $1 * $1 })
        if norm > 0 {
            embedding = embedding.map { $0 / norm }
        }
        return embedding
    }
}

extension DBHelper {
    static func biggestFace(in faces: [(bbox: CGRect, embedding: [Float], aligned: CGImage)]) -> (CGRect, [Float])? {
        guard let face = faces.max(by: { lhs, rhs in
            lhs.bbox.width * lhs.bbox.height < rhs.bbox.width * rhs.bbox.height
        }) else { return nil }

        return (face.bbox, face.embedding)
    }
}

extension CGImagePropertyOrientation {
    init(_ uiOrientation: UIImage.Orientation) {
        switch uiOrientation {
        case .up: self = .up
        case .upMirrored: self = .upMirrored
        case .down: self = .down
        case .downMirrored: self = .downMirrored
        case .left: self = .left
        case .leftMirrored: self = .leftMirrored
        case .right: self = .right
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
    }
}
