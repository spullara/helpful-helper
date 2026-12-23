//
//  CameraSessionCoordinator.swift
//  HelpfulHelper
//
//  Created by Sam Pullara on 10/24/24.
//

import AVFoundation
import DockKit
import Spatial
import CoreImage
import UIKit
import SwiftUI
import Vision

enum DockConnectionState: String {
    case unknown
    case docked
    case undocked
}

enum DockActivity {
    case disconnected
    case turning
    case holding
    case off
    case following
    case looking
    case notResponding
}

enum DockCommandResult {
    case success
    case limited
    case noGimbal
    case error(String)
}

// MARK: - Camera Session Coordinator
class CameraSessionCoordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, ObservableObject {
    // Add properties to store latest frames
    private var latestFrontFrame: CVPixelBuffer?
    private var latestBackFrame: CVPixelBuffer?
    private let frameBufferLock = NSLock()
    private var faceDetectionTimer: Timer?
    private let faceDetectionQueue = DispatchQueue(label: "faceDetectionQueue", qos: .userInitiated, attributes: .concurrent)
    private var faceDetectionInFlight = false
    
    private var multiCamSession: AVCaptureMultiCamSession?
    private let cameraQueue = DispatchQueue(label: "cameraQueue", qos: .userInitiated)
    private let imageContext = CIContext()
    private var photoOutputs: [AVCaptureDevice.Position: AVCapturePhotoOutput] = [:]
    private var hasNewFrame = false
    private var secondsWithoutFrames = 0
    private var frontPreviewLayer: AVCaptureVideoPreviewLayer?
    private var backPreviewLayer: AVCaptureVideoPreviewLayer?
    private var metadataOutput: AVCaptureMetadataOutput?
    private var currentDockAccessory: DockAccessory?
    private var lastProcessedTime: TimeInterval = 0
    private let minimumProcessingInterval: TimeInterval = 0.1 // 10Hz maximum processing rate
    private var frontCameraConnection: AVCaptureConnection?
    private let systemTracking = true
    private let debugTracking = false
    private var frontVideoOutput: AVCaptureVideoDataOutput?
    private var backVideoOutput: AVCaptureVideoDataOutput?
    private var gimbalStandbyWatchdogTimer: Timer?
    private var accessoryEventsTask: Task<Void, Never>?
    private var lastSessionToggleAt: Date?
    private var livePresenceTimer: Timer?
    private var livePresenceInFlight = false
    @Published private var isDockCommandRunning = false
    private var isWaitingForPerson = true
    private var lastPersonSeenAt = Date.distantPast
    private var dockPosition: Vector3D?
    /// Where the last turn should have ended.
    private var dockTarget: Vector3D?
    private var loggedDockPosition: (position: Vector3D, time: Date)?
    private var motionStatesTask: Task<Void, Never>?
    private var batteryStatesTask: Task<Void, Never>?
    private var dockBattery: String?
    /// True after a requested turn, until someone asks the dock to follow people again.
    @Published private(set) var isHoldingDockPosition = false
    /// The person can turn following off. The app keeps this choice.
    @Published private(set) var isFollowingEnabled = UserDefaults.standard.object(forKey: "isFollowingEnabled") as? Bool ?? true
    private var lastLiveFaceDetectedAt: Date?
    private var lastTop3LogAt: Date?
    private var didLogOrientation = false
    private let livePresenceFaces = Faces()
    private let liveConfidenceWindowSize = 3
    private var liveSpeakingSamples: [Double] = []
    private var liveLookingSamples: [Double] = []
    var knownFaces: KnownFaces?
    /// Face checks are less frequent when no conversation is active, to keep the phone cool.
    var isConversationActive = false
    private var faceDetectionTick = 0
    private var livePresenceTick = 0
    private var nameToConfirm: String?
    @Published var trackedSubjects: [DockAccessory.TrackedSubjectType] = []
    @Published var frontFaceObservations: [VNFaceObservation] = []
    @Published var backFaceObservations: [VNFaceObservation] = []
    @Published var lastTrackingUpdateAt: Date?
    @Published var gimbalStandbySuspected: Bool = false
    @Published var liveSpeakingConfidence: Double = 0
    @Published var liveLookingConfidence: Double = 0
    @Published var liveFaceDetected: Bool = false
    @Published var liveProbableUser: String = "Unknown"
    @Published var liveProbableUserScore: Float = 0
    @Published var lastAlignedFace: UIImage? = nil
    @Published var dockState: DockConnectionState = .unknown
    @Published var accessoryName: String?
    @Published var firmwareVersion: String?
    @Published var trackingButtonEnabled = false
    @Published var isSystemTrackingEnabled = DockAccessoryManager.shared.isSystemTrackingEnabled
    @Published var currentFramingMode = "automatic"
    @Published var sessionToggleRequestedAt: Date?
    /// The photo that Holly looks at, shown for a few seconds.
    @Published private(set) var look: Look?

    struct Look: Equatable {
        let id = UUID()
        let camera: String
        let image: UIImage
        let zoom: Double
    }
    
    static let shared = CameraSessionCoordinator()

    private static func logHeat() {
        print("[Heat] \(Date()): \(ProcessInfo.processInfo.thermalState.rawValue) of 3")
    }

    private override init() {
        super.init()
        Self.logHeat()
        NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { _ in
            Self.logHeat()
        }
        setupSession()
        monitorDockAccessories()
        startGimbalStandbyWatchdog()
        startLivePresenceTimer()
    }

    deinit {
        stopLivePresence()
        accessoryEventsTask?.cancel()
        motionStatesTask?.cancel()
        gimbalStandbyWatchdogTimer?.invalidate()
        faceDetectionTimer?.invalidate()
    }
    
    private func setupSession() {
        guard AVCaptureMultiCamSession.isMultiCamSupported else {
            print("MultiCam not supported")
            return
        }
        
        let session = AVCaptureMultiCamSession()
        session.beginConfiguration()
        
        // Setup front camera
        if let frontCamera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
           let frontInput = try? AVCaptureDeviceInput(device: frontCamera),
           session.canAddInput(frontInput) {
            session.addInput(frontInput)
            setupCameraPreview(for: .front, input: frontInput, in: session)
            if !systemTracking {
                setupMetadataOutput(for: frontInput, in: session)
            }
            print("Front camera setup successful")
        } else {
            print("Failed to setup front camera")
        }
        
        // Setup back camera
        if let backCamera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
           let backInput = try? AVCaptureDeviceInput(device: backCamera),
           session.canAddInput(backInput) {
            session.addInput(backInput)
            setupCameraPreview(for: .back, input: backInput, in: session)
            print("Back camera setup successful")
        } else {
            print("Failed to setup back camera")
        }
        
        let costs = (session.hardwareCost, session.systemPressureCost)
        for input in session.inputs.compactMap({ $0 as? AVCaptureDeviceInput }) {
            reduceLoad(of: input.device)
            addPhotoOutput(for: input, to: session)
        }
        session.commitConfiguration()
        print("[Camera] Hardware cost \(costs.0) to \(session.hardwareCost), system pressure cost \(costs.1) to \(session.systemPressureCost)")
        self.multiCamSession = session
        
        // Start the session
        cameraQueue.async {
            session.startRunning()
        }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(cameraFailed),
            name: AVCaptureSession.runtimeErrorNotification,
            object: session
        )
        startFaceDetectionTimer()
        
        print("Camera session setup completed")
    }

    /// Two cameras at full HD and 30 frames per second make the phone hot.
    private func reduceLoad(of camera: AVCaptureDevice) {
        // The dock follows people with the front camera, and fewer frames can make it overshoot.
        let framesPerSecond = camera.position == .front ? 30.0 : 15.0
        let formats = camera.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return format.isMultiCamSupported && size.width == 1280 && size.height == 720
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= framesPerSecond && framesPerSecond <= $0.maxFrameRate }
        }
        // Prefer the format that takes the sharpest photos.
        guard let format = formats.max(by: { Self.largestPhoto(of: $0).width < Self.largestPhoto(of: $1).width }) else {
            print("[Camera] No smaller format for \(camera.localizedName)")
            return
        }
        do {
            try camera.lockForConfiguration()
            camera.activeFormat = format
            let duration = CMTime(value: 1, timescale: CMTimeScale(framesPerSecond))
            camera.activeVideoMinFrameDuration = duration
            camera.activeVideoMaxFrameDuration = duration
            camera.unlockForConfiguration()
            print("[Camera] \(camera.localizedName): \(Int(framesPerSecond)) frames per second")
        } catch {
            print("[Camera] Could not reduce the load of \(camera.localizedName): \(error)")
        }
    }

    private static func largestPhoto(of format: AVCaptureDevice.Format) -> CMVideoDimensions {
        format.supportedMaxPhotoDimensions.max { $0.width < $1.width } ?? CMVideoDimensions(width: 0, height: 0)
    }

    private func addPhotoOutput(for input: AVCaptureDeviceInput, to session: AVCaptureMultiCamSession) {
        let output = AVCapturePhotoOutput()
        guard session.canAddOutput(output), let port = input.ports.first(where: { $0.mediaType == .video }) else {
            print("[Camera] No photos from \(input.device.localizedName)")
            return
        }
        session.addOutputWithNoConnections(output)
        let connection = AVCaptureConnection(inputPorts: [port], output: output)
        guard session.canAddConnection(connection) else {
            session.removeOutput(output)
            print("[Camera] No photos from \(input.device.localizedName)")
            return
        }
        session.addConnection(connection)
        let size = Self.largestPhoto(of: input.device.activeFormat)
        if size.width > 0 { output.maxPhotoDimensions = size }
        photoOutputs[input.device.position] = output
        print("[Camera] \(input.device.localizedName): photos up to \(size.width)x\(size.height)")
    }

    @objc private func cameraFailed(_ notification: Notification) {
        print("[Camera] Failed at \(Date()): \(String(describing: notification.userInfo?[AVCaptureSessionErrorKey]))")
        DispatchQueue.main.async { [weak self] in self?.restartCameras() }
    }

    /// The camera service can stop without an error, so this also looks for missing frames. It runs each second.
    private func checkCameras() {
        guard let multiCamSession, !multiCamSession.isInterrupted else {
            secondsWithoutFrames = 0
            dropFrames()
            return
        }
        frameBufferLock.lock()
        let isReceiving = hasNewFrame
        hasNewFrame = false
        frameBufferLock.unlock()

        secondsWithoutFrames = isReceiving ? 0 : secondsWithoutFrames + 1
        if secondsWithoutFrames >= 6 {
            print("[Camera] No frames for \(secondsWithoutFrames)s at \(Date())")
            restartCameras()
        }
    }

    private func dropFrames() {
        frameBufferLock.lock()
        latestFrontFrame = nil
        latestBackFrame = nil
        frameBufferLock.unlock()
    }

    private func restartCameras() {
        guard let session = multiCamSession else { return }
        secondsWithoutFrames = 0
        dropFrames()

        cameraQueue.async {
            session.stopRunning()
            session.startRunning()
            print("[Camera] Restarted at \(Date()): running \(session.isRunning)")
        }
    }

    private func startFaceDetectionTimer() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            self.faceDetectionTimer?.invalidate()
            self.faceDetectionTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                self?.detectFacesInLatestFrames()
            }
        }
    }

    private func detectFacesInLatestFrames() {
        faceDetectionTick += 1
        guard !faceDetectionInFlight, isConversationActive || faceDetectionTick % 5 == 0 else { return }

        let (frontFrame, backFrame) = latestFrameSnapshot()
        guard frontFrame != nil || backFrame != nil else {
            frontFaceObservations = []
            backFaceObservations = []
            return
        }

        faceDetectionInFlight = true

        let group = DispatchGroup()
        var frontResults: [VNFaceObservation] = []
        var backResults: [VNFaceObservation] = []

        if let frontFrame {
            group.enter()
            faceDetectionQueue.async {
                frontResults = Self.detectFaceObservations(in: frontFrame, orientation: .right)
                group.leave()
            }
        }

        if let backFrame {
            group.enter()
            faceDetectionQueue.async {
                backResults = Self.detectFaceObservations(in: backFrame, orientation: .right)
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self else { return }

            self.faceDetectionInFlight = false
            self.frontFaceObservations = frontResults
            self.backFaceObservations = backResults
        }
    }

    private func latestFrameSnapshot() -> (front: CVPixelBuffer?, back: CVPixelBuffer?) {
        frameBufferLock.lock()
        defer { frameBufferLock.unlock() }

        return (front: latestFrontFrame, back: latestBackFrame)
    }

    private static func detectFaceObservations(in pixelBuffer: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> [VNFaceObservation] {
        let landmarkRequest = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])

        do {
            try handler.perform([landmarkRequest])
            return (landmarkRequest.results ?? []).filter { $0.confidence >= 0.5 }
        } catch {
            print("Face landmark detection failed: \(error)")
            return []
        }
    }
    
    private func setupCameraPreview(for position: AVCaptureDevice.Position, input: AVCaptureDeviceInput, in session: AVCaptureMultiCamSession) {
        let output = AVCaptureVideoDataOutput()
        output.setSampleBufferDelegate(self, queue: DispatchQueue(label: "videoQueue"))
        guard session.canAddOutput(output) else {
            print("Cannot add video data output for \(position) camera")
            return
        }
        session.addOutput(output)
        
        let layer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
        layer.videoGravity = .resizeAspectFill
        
        guard let port = input.ports.first(where: { $0.mediaType == .video }) else {
            print("No video port found for \(position) camera")
            return
        }
        
        let connection = AVCaptureConnection(inputPort: port, videoPreviewLayer: layer)
        guard session.canAddConnection(connection) else {
            print("Cannot add connection for \(position) camera")
            return
        }
        session.addConnection(connection)
        
        if position == .front {
            self.frontPreviewLayer = layer
            self.frontVideoOutput = output
        } else {
            self.backPreviewLayer = layer
            self.backVideoOutput = output
        }
        
        print("Preview setup completed for \(position) camera")
    }

    private func setupMetadataOutput(for input: AVCaptureDeviceInput, in session: AVCaptureMultiCamSession) {
        let metadataOutput = AVCaptureMetadataOutput()
        
        guard session.canAddOutput(metadataOutput) else {
            print("Cannot add metadata output")
            return
        }
        
        session.addOutput(metadataOutput)
        
        // Configure metadata output
        metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        
        if metadataOutput.availableMetadataObjectTypes.contains(.face) {
            metadataOutput.metadataObjectTypes = [.face]
        }
        
        // Ensure the connection is set up correctly
        if let connection = metadataOutput.connection(with: .metadata) {
            connection.isEnabled = true
        }
        
        self.metadataOutput = metadataOutput
        print("Metadata output setup completed")
    }

    private func monitorDockAccessories() {
        Task {
            do {
                // Disable system tracking since we're doing manual tracking
                try await DockAccessoryManager.shared.setSystemTrackingEnabled(isFollowingEnabled)
                await updateSystemTrackingState()
                print("System tracking \(isFollowingEnabled ? "enabled" : "disabled")")
                
                for await stateChange in try DockAccessoryManager.shared.accessoryStateChanges {
                    await updateDockState(from: stateChange)

                    switch stateChange.state {
                    case .docked:
                        guard let accessory = stateChange.accessory else {
                            print("Dock accessory docked without accessory details")
                            continue
                        }

                        subscribeToAccessoryEvents(accessory: accessory)
                        subscribeToMotionStates(accessory: accessory)
                        subscribeToBatteryStates(accessory: accessory)

                        // Set framing mode to center when accessory connects
                        if !systemTracking {
                            do {
                                try await accessory.setFramingMode(.center)
                                await updateCurrentFramingMode(accessory.framingMode)
                            } catch {
                                print("Error setting framing mode: \(error)")
                            }
                        }
                        
                        if systemTracking {
                            subscribeToTrackingUpdates(accessory: accessory)
                        }

                    case .undocked:
                        accessoryEventsTask?.cancel()
                        accessoryEventsTask = nil
                        motionStatesTask?.cancel()
                        motionStatesTask = nil
                        batteryStatesTask?.cancel()
                        batteryStatesTask = nil
                        print("Dock accessory disconnected at \(Date()); position \(String(describing: dockPosition)), moving \(isDockCommandRunning), holding \(isHoldingDockPosition), battery \(dockBattery ?? "unknown"), phone heat \(ProcessInfo.processInfo.thermalState.rawValue) of 3")
                        dockPosition = nil
                        loggedDockPosition = nil
                        dockBattery = nil
                        await followPeople()

                    @unknown default:
                        print("Unhandled dock accessory state: \(stateChange.state)")
                    }
                }
            } catch {
                print("Error monitoring accessories: \(error)")
            }
        }
    }

    static func dockAccessoryAnimation(named name: String) -> DockAccessory.Animation? {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "yes":
            return .yes
        case "no":
            return .no
        case "wakeup":
            return .wakeup
        case "kapow":
            return .kapow
        default:
            return nil
        }
    }

    var dockActivity: DockActivity {
        if dockState != .docked { return .disconnected }
        if isDockCommandRunning { return .turning }
        if !isFollowingEnabled { return .off }
        if isHoldingDockPosition { return .holding }
        if gimbalStandbySuspected { return .notResponding }
        return hasTrackedPerson ? .following : .looking
    }

    /// The state of the dock when the person started to talk.
    @MainActor private(set) var dockDescriptionAtRequest = "Unknown."

    @MainActor
    func noteDockAtRequest() {
        dockDescriptionAtRequest = dockDescription
    }

    /// Tells Holly what the dock does and where it points. The signs match moveDock.
    @MainActor
    var dockDescription: String {
        let activity: String
        switch dockActivity {
        case .disconnected: return "The dock is disconnected."
        case .turning: activity = "is turning"
        case .holding: activity = "holds its position and does not follow people"
        case .off: activity = "does not follow people, because a person turned following off"
        case .following: activity = "follows a person"
        case .looking: activity = "looks for a person to follow, but sees nobody"
        case .notResponding: activity = "should follow people, but does not respond"
        }
        guard let dockPosition else { return "The dock \(activity). Its position is unknown." }
        let pan = Int((-dockPosition.y * 180 / .pi).rounded())
        let tilt = Int((-dockPosition.x * 180 / .pi).rounded())
        return "The dock \(activity). Position: pan \(pan), tilt \(tilt) degrees."
    }

    var isTrackingPeople: Bool {
        dockState == .docked && isFollowingEnabled && !isHoldingDockPosition && !isDockCommandRunning
    }

    private var hasTrackedPerson: Bool {
        trackedSubjects.contains { subject in
            if case .person = subject { return true }
            return false
        }
    }

    /// False only when the dock tracked a person and then lost them for a few seconds.
    var shouldListen: Bool {
        !isTrackingPeople || isWaitingForPerson || hasTrackedPerson || Date().timeIntervalSince(lastPersonSeenAt) < 3
    }

    /// Keeps the microphone open until the dock tracks a person again.
    func listenUntilPersonIsSeen() {
        isWaitingForPerson = true
    }

    @MainActor
    func performGimbalAnimation(_ animationName: String) async -> DockCommandResult {
        guard let animation = Self.dockAccessoryAnimation(named: animationName) else {
            return .error("Unsupported gimbal animation: \(animationName)")
        }
        return await runDockCommand("gesture \(animationName)") { accessory in
            try await accessory.animate(motion: animation)
        }
    }

    /// Turns the dock and holds the new position. Positive pan is right (clockwise from above), and positive tilt is up.
    @MainActor
    func moveDock(panDegrees: Double, tiltDegrees: Double, isRelative: Bool, degreesPerSecond: Double) async -> DockCommandResult {
        guard currentDockAccessory != nil else { return .noGimbal }

        // DockKit pitch is negative when the dock tilts up, and yaw is negative when it turns clockwise from above.
        let requested = Vector3D(x: -tiltDegrees * .pi / 180, y: -panDegrees * .pi / 180, z: 0)
        let wasHolding = isHoldingDockPosition
        isHoldingDockPosition = true
        var isLimited = false
        var target: Vector3D?

        var result = await runDockCommand("move pan \(panDegrees) tilt \(tiltDegrees) relative \(isRelative)") { [weak self] accessory in
            let limits = try? accessory.limits
            let position = self?.dockPosition
            var request = requested
            if isRelative, wasHolding, let position, let last = self?.dockTarget,
               max(abs(last.x - position.x), abs(last.y - position.y)) < 3 * .pi / 180 {
                // Start from the last target, or small errors add up over many turns.
                request = Vector3D(x: requested.x + last.x - position.x, y: requested.y + last.y - position.y, z: 0)
            }
            let pitch = Self.limited(request.x, by: limits?.pitch, from: position?.x, isRelative: isRelative)
            let yaw = Self.limited(request.y, by: limits?.yaw, from: position?.y, isRelative: isRelative)
            isLimited = abs(pitch - request.x) > 0.02 || abs(yaw - request.y) > 0.02

            if !isRelative {
                target = Vector3D(x: pitch, y: yaw, z: 0)
            } else if let position {
                target = Vector3D(x: position.x + pitch, y: position.y + yaw, z: 0)
            }

            let distance = isRelative
                ? max(abs(pitch), abs(yaw))
                : max(abs(pitch - (position?.x ?? 0)), abs(yaw - (position?.y ?? 0)))
            let maximumSpeed = min(limits?.pitch?.maximumSpeed ?? .infinity, limits?.yaw?.maximumSpeed ?? .infinity)
            let requestedSpeed = degreesPerSecond * .pi / 180
            let speed = maximumSpeed > 0 ? min(requestedSpeed, maximumSpeed) : requestedSpeed
            let duration = max(0.5, distance / speed)
            print("[DockKit] Turn starts at \(Date()): from \(String(describing: position)), pitch \(pitch), yaw \(yaw), \(duration)s, yaw limit \(String(describing: limits?.yaw)), pitch limit \(String(describing: limits?.pitch))")
            return try await accessory.setOrientation(
                Vector3D(x: pitch, y: yaw, z: 0),
                duration: .seconds(duration),
                relative: isRelative
            )
        }

        // Check the real position and correct it. The dock can stop early and still report success.
        // Its position has steps of about 1.2 degrees, so a correction cannot remove a smaller error.
        dockTarget = target
        var corrections = 0
        var lastMissing = Double.infinity
        while case .success = result, isHoldingDockPosition, let target, let position = dockPosition {
            let pitch = target.x - position.x
            let yaw = target.y - position.y
            let missing = max(abs(pitch), abs(yaw))
            print("[DockKit] Turn is \(String(format: "%.1f", missing * 180 / .pi)) degrees off after \(corrections) corrections")
            guard missing > 1.5 * .pi / 180 else { break }
            guard corrections < 4, missing < lastMissing else {
                if missing > 3 * .pi / 180 {
                    result = .error("The dock stopped \(Int(missing * 180 / .pi)) degrees before the requested position. Call moveDock once more for the missing part")
                }
                break
            }
            corrections += 1
            lastMissing = missing
            result = await runDockCommand("rest of the turn") { accessory in
                try await accessory.setOrientation(
                    Vector3D(x: pitch, y: yaw, z: 0),
                    duration: .seconds(max(0.5, missing / (degreesPerSecond * .pi / 180))),
                    relative: true
                )
            }
        }

        switch result {
        case .success:
            return isLimited ? .limited : .success
        case .limited, .noGimbal, .error:
            if !wasHolding { await followPeople() }
            return result
        }
    }

    @MainActor
    func setFollowing(_ isEnabled: Bool) async {
        isFollowingEnabled = isEnabled
        UserDefaults.standard.set(isEnabled, forKey: "isFollowingEnabled")
        if isEnabled { isHoldingDockPosition = false }
        // A running command restores tracking when it ends.
        if !isDockCommandRunning { await restoreTracking() }
    }

    /// Ends the hold after a movement. The dock follows people only if the person allows it.
    @MainActor
    func followPeople() async {
        guard isHoldingDockPosition else { return }
        isHoldingDockPosition = false
        // A running command restores tracking when it ends.
        if !isDockCommandRunning { await restoreTracking() }
    }

    private static func limited(
        _ value: Double,
        by limit: DockAccessory.Limits.Limit?,
        from position: Double?,
        isRelative: Bool
    ) -> Double {
        guard let range = limit?.positionRange else { return value }
        guard isRelative else { return min(max(value, range.lowerBound), range.upperBound) }
        guard let position else { return value }
        return min(max(position + value, range.lowerBound), range.upperBound) - position
    }

    @MainActor
    private func runDockCommand(
        _ name: String,
        start: (DockAccessory) async throws -> Progress
    ) async -> DockCommandResult {
        guard let accessory = currentDockAccessory else { return .noGimbal }
        guard !isDockCommandRunning else { return .error("The dock is still moving") }
        isDockCommandRunning = true

        let result: DockCommandResult
        do {
            // DockKit terminates the app if a command starts while system tracking is on.
            try await DockAccessoryManager.shared.setSystemTrackingEnabled(false)
            let progress: Progress
            do {
                progress = try await start(accessory)
            } catch {
                print("[DockKit] \(name) refused, trying again: \(error)")
                try await Task.sleep(for: .seconds(1))
                progress = try await start(accessory)
            }
            let deadline = Date().addingTimeInterval(30)
            while !progress.isFinished && !progress.isCancelled && Date() < deadline && currentDockAccessory != nil {
                try await Task.sleep(for: .milliseconds(100))
            }
            await waitUntilDockIsStill()
            if currentDockAccessory == nil {
                result = .error("The dock disconnected during the movement")
                print("[DockKit] \(name) interrupted: the dock disconnected")
            } else {
                result = .success
                print("[DockKit] \(name) finished")
            }
        } catch {
            print("[DockKit] \(name) failed: \(error)")
            result = .error(String(describing: error))
        }

        isDockCommandRunning = false
        if !isHoldingDockPosition { await restoreTracking() }
        return result
    }

    /// DockKit reports the end of a command before the dock stops.
    @MainActor
    private func waitUntilDockIsStill() async {
        let deadline = Date().addingTimeInterval(2)
        var last = dockPosition
        var stillSince = Date()
        while Date() < deadline, Date().timeIntervalSince(stillSince) < 0.6, currentDockAccessory != nil {
            try? await Task.sleep(for: .milliseconds(100))
            guard let position = dockPosition else { continue }
            if let last, max(abs(position.x - last.x), abs(position.y - last.y)) < 0.005 { continue }
            last = position
            stillSince = Date()
        }
    }

    @MainActor
    private func restoreTracking() async {
        trackedSubjects = []
        listenUntilPersonIsSeen()
        do {
            try await DockAccessoryManager.shared.setSystemTrackingEnabled(isFollowingEnabled)
        } catch {
            print("[DockKit] Could not restore tracking: \(error)")
        }
        lastTrackingUpdateAt = Date()
        updateSystemTrackingState()
        print("[DockKit] Tracking on: \(isSystemTrackingEnabled)")
    }

    /// Logs movement of more than one degree, at most twice each second.
    @MainActor
    private func logDockPosition(_ position: Vector3D) {
        let now = Date()
        if let last = loggedDockPosition {
            let change = max(abs(position.x - last.position.x), abs(position.y - last.position.y)) * 180 / .pi
            guard change > 1, now.timeIntervalSince(last.time) >= 0.5 else { return }
        }
        loggedDockPosition = (position, now)
        let people = trackedSubjects.compactMap { subject -> String? in
            guard case .person(let person) = subject else { return nil }
            return String(format: "%@ at x %.2f y %.2f", String(person.identifier.uuidString.prefix(4)), person.rect.midX, person.rect.midY)
        }
        // The signs match moveDock: positive pan is right, and positive tilt is up.
        print(String(format: "[Dock] %@: pan %.1f, tilt %.1f, following %@, people [%@], other %d", "\(now)", -position.y * 180 / .pi, -position.x * 180 / .pi, isTrackingPeople ? "yes" : "no", people.joined(separator: "; "), trackedSubjects.count - people.count))
    }

    private func subscribeToMotionStates(accessory: DockAccessory) {
        motionStatesTask?.cancel()
        motionStatesTask = Task { @MainActor [weak self] in
            do {
                for await state in try accessory.motionStates {
                    self?.dockPosition = state.angularPositions
                    self?.logDockPosition(state.angularPositions)
                }
            } catch {
                print("[DockKit] Position updates are not available: \(error)")
            }
        }
    }

    private func subscribeToBatteryStates(accessory: DockAccessory) {
        batteryStatesTask?.cancel()
        batteryStatesTask = Task { @MainActor [weak self] in
            do {
                for await state in try accessory.batteryStates {
                    let battery = "\(state.batteryLevel), low \(state.lowBattery), \(state.chargeState)"
                    guard let self, battery != self.dockBattery else { continue }
                    self.dockBattery = battery
                    print("[DockKit] Battery at \(Date()): \(battery)")
                }
            } catch {
                print("[DockKit] Battery updates are not available: \(error)")
            }
        }
    }

    private func subscribeToAccessoryEvents(accessory: DockAccessory) {
        accessoryEventsTask?.cancel()
        accessoryEventsTask = Task { [weak self] in
            do {
                for await event in try accessory.accessoryEvents {
                    print("[DockKit] accessoryEvent: \(event)")
                    await self?.handleAccessoryEvent(event)
                }
            } catch {
                if Task.isCancelled { return }
                print("Error subscribing to accessory events: \(error)")
            }
        }
    }

    @MainActor
    private func handleAccessoryEvent(_ event: DockAccessory.AccessoryEvent) {
        switch event {
        case .cameraShutter, .button(id: _, pressed: true):
            requestSessionToggle()
        case .button(id: _, pressed: false), .cameraFlip, .cameraZoom:
            break
        @unknown default:
            break
        }
    }

    @MainActor
    private func requestSessionToggle() {
        let now = Date()
        if let lastSessionToggleAt, now.timeIntervalSince(lastSessionToggleAt) < 0.5 {
            return
        }

        lastSessionToggleAt = now
        sessionToggleRequestedAt = now
    }

    @MainActor
    private func updateDockState(from stateChange: DockAccessory.StateChange) {
        trackingButtonEnabled = stateChange.trackingButtonEnabled
        isSystemTrackingEnabled = DockAccessoryManager.shared.isSystemTrackingEnabled

        switch stateChange.state {
        case .docked:
            dockState = .docked
            listenUntilPersonIsSeen()
            currentDockAccessory = stateChange.accessory
            accessoryName = stateChange.accessory.map { $0.identifier.debugDescription }
            firmwareVersion = stateChange.accessory?.firmwareVersion
            currentFramingMode = stateChange.accessory.map { framingModeDescription($0.framingMode) } ?? currentFramingMode
            if let accessory = stateChange.accessory {
                print("Dock accessory connected at \(Date()): \(accessory.identifier)")
            }

        case .undocked:
            dockState = .undocked
            gimbalStandbySuspected = false
            currentDockAccessory = nil
            accessoryName = nil
            firmwareVersion = nil
            currentFramingMode = "automatic"

        @unknown default:
            dockState = .unknown
            gimbalStandbySuspected = false
        }
    }

    private func startGimbalStandbyWatchdog() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            self.gimbalStandbyWatchdogTimer?.invalidate()
            self.gimbalStandbyWatchdogTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.checkGimbalStandby()
                self?.checkCameras()
            }
        }
    }

    private func checkGimbalStandby() {
        if !isTrackingPeople {
            gimbalStandbySuspected = false
            return
        }

        let age = Date().timeIntervalSince(lastTrackingUpdateAt ?? Date())
        if age >= 10.0 && !gimbalStandbySuspected {
            gimbalStandbySuspected = true
            print("[DockKit] Gimbal standby suspected at \(Date()); last trackingStates yield was \(Int(age))s ago")
        }
    }

    private func startLivePresenceTimer() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            self.livePresenceTimer?.invalidate()
            self.livePresenceTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.tickLivePresence()
            }
        }
    }

    func stopLivePresence() {
        livePresenceTimer?.invalidate()
        livePresenceTimer = nil
        livePresenceInFlight = false
    }

    /// Names each face, or calls it "unknown" until the person says their name.
    func identifyFaces(in jpegData: Data) -> [(name: String, score: Float, bbox: CGRect)] {
        guard let image = UIImage(data: jpegData) else { return [] }
        return livePresenceFaces.findFaces(image: image).map { face in
            let match = identify(face.embedding)
            return (name: match.name ?? "unknown", score: match.score, bbox: face.bbox)
        }
    }

    /// Saves the face in front of the device under the name that the person said.
    func rememberFace(as name: String, isSamePerson: Bool) async -> String {
        var samples: [[Float]] = []
        var photo: CGImage?
        for _ in 0..<12 where samples.count < 4 {
            if let data = try? await captureImage(from: "front"), let image = UIImage(data: data) {
                let faces = livePresenceFaces.findFaces(image: image).sorted { $0.bbox.width > $1.bbox.width }
                if faces.count > 1, faces[1].bbox.width > faces[0].bbox.width * 0.7 {
                    return "Not saved. Several people are equally close. Ask the person to come closer and say their name again."
                }
                if let face = faces.first {
                    if let first = samples.first, calculateCosineSimilarity(embedding1: first, embedding2: face.embedding) < 0.4 {
                        return "Not saved. The person in view changed. Ask them to face you and say their name again."
                    }
                    samples.append(face.embedding)
                    photo = face.aligned
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard samples.count >= 2, let embedding = averageEmbeddings(samples), let photo else {
            return "Not saved. No clear face is in front of the device. Ask the person to face you."
        }

        let saved = DBHelper.shared.getUserByName(name)
        if let match = identify(embedding).name {
            guard match.caseInsensitiveCompare(name) == .orderedSame else {
                return "Not saved. This face is already saved as \(match). If the saved name is wrong, use renamePerson."
            }
        } else if let saved, !DBHelper.shared.getAssociatedEmbeddings(for: saved.id).isEmpty,
                  !isSamePerson || nameToConfirm != saved.name {
            // The assistant can claim this without asking, so it counts only after this question.
            nameToConfirm = saved.name
            return "Not saved. \(saved.name) is already saved with a different face. Ask if they are that person. If not, ask for their full name."
        }

        guard DBHelper.shared.addFace(embedding, photo: UIImage(cgImage: photo), to: saved, named: name) else {
            return "Not saved. The device could not store the face."
        }
        nameToConfirm = nil
        knownFaces?.reloadUsers()
        print("[Faces] Saved a face for \(name)")
        return "Saved. This person is \(name)."
    }

    /// Changes the name of a saved person and keeps their faces.
    func renamePerson(from currentName: String, to newName: String) -> String {
        guard let person = DBHelper.shared.getUserByName(currentName) else {
            let words = currentName.lowercased().split(separator: " ")
            let similar = Set(DBHelper.shared.getAllUsers().map(\.name).filter { name in
                name.lowercased().split(separator: " ").contains { words.contains($0) }
            }).sorted().prefix(8)
            return "Not renamed. Nobody is saved as \(currentName)."
                + (similar.isEmpty ? "" : " Similar names: \(similar.joined(separator: ", ")). Ask which person they mean.")
        }
        if let other = DBHelper.shared.getUserByName(newName), other.name.caseInsensitiveCompare(person.name) != .orderedSame {
            return "Not renamed. \(other.name) is already another saved person. Ask for a different or full name."
        }
        guard DBHelper.shared.renameUsers(from: person.name, to: newName) else {
            return "Not renamed. The device could not save the name."
        }
        knownFaces?.reloadUsers()
        print("[Faces] Renamed \(person.name) to \(newName)")
        return "Renamed. \(person.name) is now \(newName)."
    }

    private func tickLivePresence() {
        livePresenceTick += 1
        guard !livePresenceInFlight, isConversationActive || livePresenceTick % 4 == 0 else { return }
        livePresenceInFlight = true

        Task { [weak self] in
            await self?.updateLivePresenceFromFrontCamera()
        }
    }

    private func updateLivePresenceFromFrontCamera() async {
        do {
            let imageData = try await captureImage(from: "front")
            if let image = UIImage(data: imageData),
               let face = Self.biggestFace(in: livePresenceFaces.findFaces(image: image)) {
                logTop3MatchesIfNeeded(for: face.embedding)
                let match = identify(face.embedding)
                let alignedImage = UIImage(cgImage: face.aligned)

                if !didLogOrientation {
                    let alignedSize = CGSize(width: CGFloat(face.aligned.width), height: CGFloat(face.aligned.height))
                    print("[FaceDebug] uiImage.orientation=\(image.imageOrientation.rawValue), image.size=\(image.size), alignedSize=\(alignedSize)")
                    didLogOrientation = true
                }

                await MainActor.run {
                    lastLiveFaceDetectedAt = Date()
                    liveFaceDetected = true
                    liveProbableUser = match.name ?? "Unknown"
                    liveProbableUserScore = match.score
                    lastAlignedFace = alignedImage
                }
            } else {
                await markNoLiveFaceDetected()
            }
        } catch {
            await markNoLiveFaceDetected()
        }

        await finishLivePresenceTick()
    }

    @MainActor
    private func finishLivePresenceTick() {
        livePresenceInFlight = false
    }

    @MainActor
    private func markNoLiveFaceDetected() {
        let shouldClear: Bool
        if let lastLiveFaceDetectedAt {
            shouldClear = Date().timeIntervalSince(lastLiveFaceDetectedAt) >= 3.0
        } else {
            shouldClear = true
        }

        if shouldClear {
            liveFaceDetected = false
            liveProbableUser = "Unknown"
            liveProbableUserScore = 0
            lastAlignedFace = nil
        }
    }

    @MainActor
    private func updateLiveConfidenceSamples(from subjects: [DockAccessory.TrackedSubjectType]) {
        let person = Self.topSaliencyPerson(in: subjects)
        liveSpeakingSamples.append(person?.speakingConfidence ?? 0)
        liveLookingSamples.append(person?.lookingAtCameraConfidence ?? 0)

        if liveSpeakingSamples.count > liveConfidenceWindowSize {
            liveSpeakingSamples.removeFirst(liveSpeakingSamples.count - liveConfidenceWindowSize)
        }
        if liveLookingSamples.count > liveConfidenceWindowSize {
            liveLookingSamples.removeFirst(liveLookingSamples.count - liveConfidenceWindowSize)
        }

        liveSpeakingConfidence = liveSpeakingSamples.reduce(0, +) / Double(liveSpeakingSamples.count)
        liveLookingConfidence = liveLookingSamples.reduce(0, +) / Double(liveLookingSamples.count)
    }

    private func currentLiveMatchThreshold() -> Float {
        if UserDefaults.standard.object(forKey: "liveMatchThreshold") == nil {
            return 0.40
        }

        return Float(UserDefaults.standard.double(forKey: "liveMatchThreshold"))
    }

    private func logTop3MatchesIfNeeded(for embedding: [Float]) {
        let now = Date()
        guard now.timeIntervalSince(lastTop3LogAt ?? .distantPast) >= 5 else { return }

        lastTop3LogAt = now
        print("[FaceMatch] top3 user=[\(formattedTopMatches(in: knownFaces?.users, for: embedding))]")
    }

    private func formattedTopMatches(in index: EmbeddingIndex?, for embedding: [Float]) -> String {
        guard let index, index.getCount() > 0 else { return "" }
        let matches = index.search(vector: embedding, k: 3).compactMap { result -> (String, Float)? in
            index.getLocalIdentifier(result.0).map { ($0, result.1) }
        }

        return matches.map { "(\($0.0), \(String(format: "%.3f", Double($0.1))))" }.joined(separator: ", ")
    }

    /// Only faces with a name count. The name is nil when no person is similar enough.
    private func identify(_ embedding: [Float]) -> (name: String?, score: Float) {
        var best: (name: String?, score: Float) = (nil, 0)
        if let users = knownFaces?.users, let result = users.search(vector: embedding, k: 1).first,
           let name = users.getLocalIdentifier(result.0) {
            best = (name, result.1)
        }
        if let (user, similarity) = DBHelper.shared.findBestMatchingUser(for: embedding), Float(similarity) > best.score {
            best = (user.name, Float(similarity))
        }
        return best.score >= currentLiveMatchThreshold() ? best : (nil, best.score)
    }

    private static func topSaliencyPerson(in subjects: [DockAccessory.TrackedSubjectType]) -> DockAccessory.TrackedPerson? {
        subjects.compactMap { subject in
            if case .person(let person) = subject {
                return person
            }
            return nil
        }
        .min { lhs, rhs in
            (lhs.saliencyRank ?? Int.max) < (rhs.saliencyRank ?? Int.max)
        }
    }

    private static func biggestFace(in faces: [(bbox: CGRect, embedding: [Float], aligned: CGImage)]) -> (bbox: CGRect, embedding: [Float], aligned: CGImage)? {
        faces.max { lhs, rhs in
            lhs.bbox.width * lhs.bbox.height < rhs.bbox.width * rhs.bbox.height
        }
    }

    @MainActor
    private func updateSystemTrackingState() {
        isSystemTrackingEnabled = DockAccessoryManager.shared.isSystemTrackingEnabled
    }

    @MainActor
    private func updateCurrentFramingMode(_ framingMode: DockAccessory.FramingMode) {
        currentFramingMode = framingModeDescription(framingMode)
    }


    private func framingModeDescription(_ framingMode: DockAccessory.FramingMode) -> String {
        switch framingMode {
        case .automatic:
            return "automatic"
        case .center:
            return "center"
        case .left:
            return "left"
        case .right:
            return "right"
        @unknown default:
            return String(describing: framingMode)
        }
    }
    
    private func subscribeToTrackingUpdates(accessory: DockAccessory) {
        Task {
            do {
                for try await trackingState in try accessory.trackingStates {
                    // Process the tracking state
                    await processTrackingState(trackingState)
                }
            } catch {
                print("Error subscribing to tracking updates: \(error)")
            }
        }
    }

    @MainActor
    private func processTrackingState(_ trackingState: DockAccessory.TrackingState) {
        lastTrackingUpdateAt = Date()
        gimbalStandbySuspected = false
        let hadPerson = hasTrackedPerson
        trackedSubjects = trackingState.trackedSubjects
        if hadPerson || hasTrackedPerson { lastPersonSeenAt = Date() }
        if hasTrackedPerson { isWaitingForPerson = false }
        updateLiveConfidenceSamples(from: trackingState.trackedSubjects)
    }
    
    // Public accessors
    func getFrontPreviewLayer() -> AVCaptureVideoPreviewLayer? {
        return frontPreviewLayer
    }
    
    func getBackPreviewLayer() -> AVCaptureVideoPreviewLayer? {
        return backPreviewLayer
    }
    
    func getSession() -> AVCaptureMultiCamSession? {
        return multiCamSession
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // Store latest frame based on camera position
        if let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            frameBufferLock.lock()
            if connection.inputPorts.first?.sourceDevicePosition == .front {
                latestFrontFrame = imageBuffer
            } else {
                latestBackFrame = imageBuffer
            }
            hasNewFrame = true
            frameBufferLock.unlock()
        }
        
    }
    
    // Helper function to convert CVPixelBuffer to JPEG
    private func convertFrameToJPEG(_ pixelBuffer: CVPixelBuffer) -> Data? {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer).oriented(.right)
        guard let cgImage = imageContext.createCGImage(ciImage, from: ciImage.extent) else {
            return nil
        }

        let image = UIImage(cgImage: cgImage)
        return image.jpegData(compressionQuality: 0.8)
    }
    
    // Modified capture function to use cached frame
    func captureImage(from camera: String) async throws -> Data {
        guard camera == "front" || camera == "back" else { throw CameraSessionError.invalidCamera }
        // Convert outside the frame lock, which the cameras and the main thread also use.
        let frames = latestFrameSnapshot()
        guard let frame = camera == "front" ? frames.front : frames.back else {
            throw CameraSessionError.outputUnavailable
        }
        guard let data = convertFrameToJPEG(frame) else { throw CameraSessionError.captureFailed }
        return data
    }

    @MainActor
    private func show(_ look: Look) {
        self.look = look
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            if self?.look?.id == look.id { self?.look = nil }
        }
    }

    /// Takes a full-resolution photo and enlarges the part around the center point.
    /// The center is normalized from the top left. Uses the video frame if the photo fails.
    /// `part` is the visible part of the whole view, also from the top left.
    func capturePhoto(from camera: String, zoom: Double, center: CGPoint) async throws -> (data: Data, part: CGRect) {
        guard camera == "front" || camera == "back" else { throw CameraSessionError.invalidCamera }
        var image: CIImage
        do {
            guard let output = photoOutputs[camera == "front" ? .front : .back] else { throw CameraSessionError.outputUnavailable }
            image = CIImage(cgImage: try await withCheckedThrowingContinuation { continuation in
                cameraQueue.async { PhotoCapture.start(with: output, continuation: continuation) }
            })
        } catch {
            print("[Camera] Photo failed, using the video frame: \(error)")
            let frames = latestFrameSnapshot()
            guard let frame = camera == "front" ? frames.front : frames.back else { throw CameraSessionError.outputUnavailable }
            image = CIImage(cvPixelBuffer: frame)
        }
        image = image.oriented(.right)
        let full = image.extent

        let scale = min(max(zoom, 1), 8)
        let size = CGSize(width: full.width / scale, height: full.height / scale)
        let x = min(max(full.minX + full.width * center.x - size.width / 2, full.minX), full.maxX - size.width)
        let y = min(max(full.minY + full.height * (1 - center.y) - size.height / 2, full.minY), full.maxY - size.height)
        image = image.cropped(to: CGRect(origin: CGPoint(x: x, y: y), size: size).integral.intersection(full))
        let part = CGRect(
            x: (image.extent.minX - full.minX) / full.width,
            y: (full.maxY - image.extent.maxY) / full.height,
            width: image.extent.width / full.width,
            height: image.extent.height / full.height
        )

        // A larger image only makes the upload slower.
        let shrink = min(1, 2048 / max(image.extent.width, image.extent.height))
        image = image.transformed(by: CGAffineTransform(scaleX: shrink, y: shrink))
        guard let result = imageContext.createCGImage(image, from: image.extent) else { throw CameraSessionError.captureFailed }
        let photo = UIImage(cgImage: result)
        guard let data = photo.jpegData(compressionQuality: 0.8) else { throw CameraSessionError.captureFailed }
        await show(Look(camera: camera, image: photo, zoom: scale))
        print("[Camera] Look \(camera): photo \(Int(full.width))x\(Int(full.height)), zoom \(scale) at x \(center.x) y \(center.y), sent \(result.width)x\(result.height), \(data.count / 1024) KB")
        return (data, part)
    }
}

enum CameraSessionError: Error {
    case invalidCamera
    case outputUnavailable
    case captureFailed
}
