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
    private var isDockCommandRunning = false
    private var isWaitingForPerson = true
    private var lastPersonSeenAt = Date.distantPast
    private var dockPosition: Vector3D?
    private var motionStatesTask: Task<Void, Never>?
    private var batteryStatesTask: Task<Void, Never>?
    private var dockBattery: String?
    /// True after a requested turn, until someone asks the dock to follow people again.
    private(set) var isHoldingDockPosition = false
    private var lastLiveFaceDetectedAt: Date?
    private var lastTop3LogAt: Date?
    private var didLogOrientation = false
    private let livePresenceFaces = Faces()
    private let liveConfidenceWindowSize = 3
    private var liveSpeakingSamples: [Double] = []
    private var liveLookingSamples: [Double] = []
    private weak var faceEmbeddingIndex: EmbeddingIndex?
    private weak var userEmbeddingIndex: EmbeddingIndex?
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
    @Published var lastDockKitError: String?
    @Published var sessionToggleRequestedAt: Date?
    
    static let shared = CameraSessionCoordinator()

    private override init() {
        super.init()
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
        
        session.commitConfiguration()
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

    @objc private func cameraFailed(_ notification: Notification) {
        print("[Camera] Failed at \(Date()): \(String(describing: notification.userInfo?[AVCaptureSessionErrorKey]))")
        DispatchQueue.main.async { [weak self] in self?.restartCameras() }
    }

    /// The camera service can stop without an error, so this also looks for missing frames. It runs each second.
    private func checkCameras() {
        guard let multiCamSession, !multiCamSession.isInterrupted else {
            secondsWithoutFrames = 0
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

    private func restartCameras() {
        guard let session = multiCamSession else { return }
        secondsWithoutFrames = 0
        frameBufferLock.lock()
        latestFrontFrame = nil
        latestBackFrame = nil
        frameBufferLock.unlock()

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
            self.faceDetectionTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                self?.detectFacesInLatestFrames()
            }
        }
    }

    private func detectFacesInLatestFrames() {
        guard !faceDetectionInFlight else { return }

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
                try await DockAccessoryManager.shared.setSystemTrackingEnabled(systemTracking)
                await updateSystemTrackingState()
                print("System tracking \(systemTracking ? "enabled" : "disabled")")
                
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
                                await updateDockKitError(error)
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
                        dockBattery = nil
                        await followPeople()

                    @unknown default:
                        print("Unhandled dock accessory state: \(stateChange.state)")
                    }
                }
            } catch {
                await updateDockKitError(error)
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

    var isTrackingPeople: Bool {
        dockState == .docked && !isHoldingDockPosition && !isDockCommandRunning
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

        let result = await runDockCommand("move pan \(panDegrees) tilt \(tiltDegrees) relative \(isRelative)") { [weak self] accessory in
            let limits = try? accessory.limits
            let position = self?.dockPosition
            let pitch = Self.limited(requested.x, by: limits?.pitch, from: position?.x, isRelative: isRelative)
            let yaw = Self.limited(requested.y, by: limits?.yaw, from: position?.y, isRelative: isRelative)
            isLimited = abs(pitch - requested.x) > 0.02 || abs(yaw - requested.y) > 0.02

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

        switch result {
        case .success:
            return isLimited ? .limited : .success
        case .limited, .noGimbal, .error:
            if !wasHolding { await followPeople() }
            return result
        }
    }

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
            if currentDockAccessory == nil {
                result = .error("The dock disconnected during the movement")
                print("[DockKit] \(name) interrupted: the dock disconnected")
            } else {
                result = .success
                print("[DockKit] \(name) finished")
            }
        } catch {
            updateDockKitError(error)
            print("[DockKit] \(name) failed: \(error)")
            result = .error(String(describing: error))
        }

        isDockCommandRunning = false
        if !isHoldingDockPosition { await restoreTracking() }
        return result
    }

    @MainActor
    private func restoreTracking() async {
        trackedSubjects = []
        listenUntilPersonIsSeen()
        do {
            try await DockAccessoryManager.shared.setSystemTrackingEnabled(systemTracking)
        } catch {
            updateDockKitError(error)
            print("[DockKit] Could not restore tracking: \(error)")
        }
        lastTrackingUpdateAt = Date()
        updateSystemTrackingState()
        print("[DockKit] Tracking on: \(isSystemTrackingEnabled)")
    }

    private func subscribeToMotionStates(accessory: DockAccessory) {
        motionStatesTask?.cancel()
        motionStatesTask = Task { @MainActor [weak self] in
            do {
                for await state in try accessory.motionStates {
                    self?.dockPosition = state.angularPositions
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
                await self?.updateDockKitError(error)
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

    func attachEmbeddingIndexes(face: EmbeddingIndex, user: EmbeddingIndex) {
        faceEmbeddingIndex = face
        userEmbeddingIndex = user
    }

    func identifyFaces(in jpegData: Data) -> [(name: String, score: Float, bbox: CGRect)] {
        guard let image = UIImage(data: jpegData) else { return [] }

        let threshold = currentLiveMatchThreshold()
        return livePresenceFaces.findFaces(image: image).map { face in
            guard let bestMatch = bestLiveIdentityMatch(for: face.embedding) else {
                return (name: "unknown", score: 0, bbox: face.bbox)
            }

            let name = bestMatch.score >= threshold ? (bestMatch.name ?? "unknown") : "unknown"
            return (name: name, score: bestMatch.score, bbox: face.bbox)
        }
    }

    private func tickLivePresence() {
        guard !livePresenceInFlight else { return }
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
                let match = matchLiveFaceToUser(face.embedding)
                let alignedImage = UIImage(cgImage: face.aligned)

                if !didLogOrientation {
                    let alignedSize = CGSize(width: CGFloat(face.aligned.width), height: CGFloat(face.aligned.height))
                    print("[FaceDebug] uiImage.orientation=\(image.imageOrientation.rawValue), image.size=\(image.size), alignedSize=\(alignedSize)")
                    didLogOrientation = true
                }

                await MainActor.run {
                    lastLiveFaceDetectedAt = Date()
                    liveFaceDetected = true
                    liveProbableUser = match?.name ?? "Unknown"
                    liveProbableUserScore = match?.score ?? 0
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

    private func matchLiveFaceToUser(_ faceEmbedding: [Float]) -> (name: String, score: Float)? {
        logTop3MatchesIfNeeded(for: faceEmbedding)

        guard let bestMatch = bestLiveIdentityMatch(for: faceEmbedding) else {
            return nil
        }

        if bestMatch.score >= currentLiveMatchThreshold(), let name = bestMatch.name {
            return (name: name, score: bestMatch.score)
        }

        return (name: "Unknown", score: bestMatch.score)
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
        let userMatches = formattedTopMatches(in: userEmbeddingIndex, for: embedding)
        let faceMatches = formattedTopMatches(in: faceEmbeddingIndex, for: embedding)
        print("[FaceMatch] top3 user=[\(userMatches)] face=[\(faceMatches)]")
    }

    private func formattedTopMatches(in index: EmbeddingIndex?, for embedding: [Float]) -> String {
        guard let index, index.getCount() > 0 else { return "" }
        let matches = index.search(vector: embedding, k: 3).compactMap { result -> (String, Float)? in
            guard result.0 >= 0, result.0 < index.getCount() else { return nil }
            return (index.getLocalIdentifier(result.0), result.1)
        }

        return matches.map { "(\($0.0), \(String(format: "%.3f", Double($0.1))))" }.joined(separator: ", ")
    }

    private func bestLiveIdentityMatch(for faceEmbedding: [Float]) -> (name: String?, score: Float)? {
        var matches: [(name: String?, score: Float)] = []

        if let userMatch = bestEmbeddingIndexMatch(in: userEmbeddingIndex, for: faceEmbedding) {
            matches.append((name: userMatch.identifier, score: userMatch.score))
        }

        if let faceMatch = bestEmbeddingIndexMatch(in: faceEmbeddingIndex, for: faceEmbedding) {
            let resolvedName = DBHelper.shared.findBestMatchingUser(for: faceEmbedding)?.0.name
            matches.append((name: resolvedName, score: faceMatch.score))
        }

        return matches.max { $0.score < $1.score }
    }

    private func bestEmbeddingIndexMatch(in index: EmbeddingIndex?, for embedding: [Float]) -> (identifier: String, score: Float)? {
        guard let index, index.getCount() > 0,
              let result = index.search(vector: embedding, k: 1).first,
              result.0 >= 0,
              result.0 < index.getCount() else {
            return nil
        }

        return (index.getLocalIdentifier(result.0), result.1)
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

    @MainActor
    private func updateDockKitError(_ error: Error) {
        lastDockKitError = String(describing: error)
        isSystemTrackingEnabled = DockAccessoryManager.shared.isSystemTrackingEnabled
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
                Task { @MainActor in
                    self.lastDockKitError = String(describing: error)
                }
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

    private var captureCompletion: ((Result<Data, CameraSessionError>) -> Void)?
    private var captureTimer: Timer?
    private var isCapturing = false
    private var capturingCamera: AVCaptureDevice.Position?
    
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
        
        // Only process capture request if we're explicitly capturing
        guard isCapturing, 
              let captureCompletion = self.captureCompletion,
              let capturingCamera = self.capturingCamera,
              connection.inputPorts.first?.sourceDevicePosition == capturingCamera else { return }
        
        print("Converting frame to JPEG for camera: \(connection.inputPorts.first?.sourceDevicePosition == .front ? "front" : "back")")
        
        if let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) {
            let jpegData = convertFrameToJPEG(imageBuffer)
            if let data = jpegData {
                captureCompletion(.success(data))
            } else {
                captureCompletion(.failure(.captureFailed))
            }
        } else {
            captureCompletion(.failure(.captureFailed))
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

    // Add function to access latest frames for ML processing
    func getLatestFrame(camera: AVCaptureDevice.Position) -> CVPixelBuffer? {
        frameBufferLock.lock()
        defer { frameBufferLock.unlock() }
        return camera == .front ? latestFrontFrame : latestBackFrame
    }

    func captureFace() async throws -> UIImage {
        let imageData = try await captureImage(from: "front")
        guard let image = UIImage(data: imageData) else {
            throw CameraSessionError.captureFailed
        }

        if let firstPerson = trackedSubjects.first(where: { 
            if case .person = $0 { return true } 
            return false 
        }), case .person(let person) = firstPerson {
            let centerX = person.rect.midX * image.size.width
            let centerY = person.rect.midY * image.size.height
            let originalWidth = person.rect.width * image.size.width
            let originalHeight = person.rect.height * image.size.height
            
            let newWidth = min(originalWidth * 2, image.size.width)
            let newHeight = min(originalHeight * 2, image.size.height)
            
            let x = max(0, centerX - newWidth / 2)
            let y = max(0, centerY - newHeight / 2)
            
            let width = min(newWidth, image.size.width - x)
            let height = min(newHeight, image.size.height - y)
            
            // the crop needs to be rotated
            let cropRect = CGRect(
                x: y,
                y: x,
                width: height,
                height: width
            )
            
            if cropRect.width > 0 && cropRect.height > 0,
               let cgImage = image.cgImage,
               let croppedCGImage = cgImage.cropping(to: cropRect) {
                return UIImage(cgImage: croppedCGImage, scale: image.scale, orientation: image.imageOrientation)
            }
        }
        
        return image
    }
}

enum CameraSessionError: Error {
    case invalidCamera
    case outputUnavailable
    case captureFailed
    case captureTimeout
}
