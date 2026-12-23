import AVFoundation

/// Takes one full-resolution photo. The camera preview keeps its lower resolution.
final class PhotoCapture: NSObject, AVCapturePhotoCaptureDelegate {
    private var continuation: CheckedContinuation<CGImage, Error>?
    private var keepAlive: PhotoCapture?

    /// Call this on the camera queue.
    static func start(with output: AVCapturePhotoOutput, continuation: CheckedContinuation<CGImage, Error>) {
        // AVFoundation throws an exception if the connection is not active.
        guard let connection = output.connection(with: .video), connection.isActive, connection.isEnabled else {
            continuation.resume(throwing: CameraSessionError.outputUnavailable)
            return
        }
        let settings = AVCapturePhotoSettings()
        settings.maxPhotoDimensions = output.maxPhotoDimensions
        settings.isShutterSoundSuppressionEnabled = output.isShutterSoundSuppressionSupported

        let capture = PhotoCapture()
        capture.continuation = continuation
        capture.keepAlive = capture
        output.capturePhoto(with: settings, delegate: capture)
    }

    private var image: CGImage?

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        image = photo.cgImageRepresentation()
    }

    /// AVFoundation always calls this last, also after an error.
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let image {
            continuation?.resume(returning: image)
        } else {
            continuation?.resume(throwing: error ?? CameraSessionError.captureFailed)
        }
        continuation = nil
        keepAlive = nil
    }
}
