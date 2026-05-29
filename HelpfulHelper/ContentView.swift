import SwiftUI
import AVFoundation
import DockKit
import Vision
import CoreFoundation
import UIKit

extension Notification.Name {
    static let sampleFacesReimported = Notification.Name("sampleFacesReimported")
}

struct ContentView: View {
    @State private var selectedTab = 0
    @State private var userEmbeddingIndex: EmbeddingIndex?

    init() {
        _userEmbeddingIndex = State(initialValue: EmbeddingIndex(name: "UserEmbeddings", dim: 512))
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            MainView()
                .tabItem {
                    Image(systemName: "house")
                    Text("Main")
                }
                .tag(0)

            SettingsView()
                .tabItem {
                    Image(systemName: "gear")
                    Text("Settings")
                }
                .tag(1)
        }
    }
}

struct MainView: View {
    @State private var isSessionActive = false
    @State private var transcripts: [String] = []
    @State private var lastCapturedImage: UIImage?
    private var faceIdentifier = Faces()

    @StateObject private var sessionCoordinator: CameraSessionCoordinator
    @StateObject private var audioCoordinator: AudioStreamCoordinator

    // New state variables for face embedding collection
    @State private var faceEmbeddings: [[Float]] = []
    @State private var embeddingTimer: Timer?
    @State private var averageFaceEmbedding: [Float]?
    @State private var firstEmbeddingCaptured = false

    // Add a new property for the EmbeddingIndex
    @State private var embeddingIndex = EmbeddingIndex(name: "FaceEmbeddings", dim: 512)
    @State private var embeddingMatchLog: [(String, Float, UIImage?)] = []

    // Add a new property for the user embedding index
    @State private var userEmbeddingIndex = EmbeddingIndex(name: "UserEmbeddings", dim: 512)

    // Add a new state variable for the probable user
    @State private var probableUser: String = "Unknown"

    // Add these new properties
    @State private var backCameraFaceTimer: Timer?
    @State private var bestMatchName: String = "No face detected"
    @AppStorage("showFaceLandmarks") private var showFaceLandmarks: Bool = false

    init() {
        let cameraCoordinator = CameraSessionCoordinator()
        _sessionCoordinator = StateObject(wrappedValue: cameraCoordinator)
        _audioCoordinator = StateObject(wrappedValue: AudioStreamCoordinator(cameraCoordinator: cameraCoordinator))
    }

    var body: some View {
        GeometryReader { geometry in
            VStack {
                HStack {
                    Button(action: toggleSession) {
                        Text(isSessionActive ? "Sleep" : "Wake")
                            .font(.headline)
                            .padding()
                            .background(isSessionActive ? Color.red : Color.green)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }

                    Button(action: resetDatabase) {
                        Text("Reset")
                            .font(.headline)
                            .padding()
                            .background(Color.orange)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }
                }

                if let image = lastCapturedImage {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: geometry.size.width - 30, maxHeight: 300)
                        .cornerRadius(12)
                        .padding()
                        .background(Color.gray.opacity(0.1))
                }

                HStack(spacing: 10) {
                    // Front camera preview
                    VStack {
                        Text("Front Camera (Face Detection)")
                            .font(.caption)
                        if let session = sessionCoordinator.getSession(),
                           let layer = sessionCoordinator.getFrontPreviewLayer() {
                            ZStack {
                                CameraPreviewView(session: session, videoLayer: layer)
                                    .aspectRatio(3/4, contentMode: .fit)
                                    .frame(width: geometry.size.width / 2 - 15)
                                    .cornerRadius(12)
                                FaceDetectionOverlayView(
                                    observations: sessionCoordinator.frontFaceObservations,
                                    mirrored: true,
                                    showLandmarks: showFaceLandmarks,
                                    dockSubject: mostSalientDockPerson
                                )
                                    .aspectRatio(3/4, contentMode: .fit)
                                    .frame(width: geometry.size.width / 2 - 15)
                            }
                        } else {
                            Text("Front camera unavailable")
                                .frame(width: geometry.size.width / 2 - 15, height: (geometry.size.width / 2 - 15) * 4/3)
                                .background(Color.gray.opacity(0.3))
                                .cornerRadius(12)
                        }
                    }

                    // Back camera preview
                    VStack {
                        Text("Back Camera")
                            .font(.caption)
                        if let session = sessionCoordinator.getSession(),
                           let layer = sessionCoordinator.getBackPreviewLayer() {
                            ZStack {
                                CameraPreviewView(session: session, videoLayer: layer)
                                    .aspectRatio(3/4, contentMode: .fit)
                                    .frame(width: geometry.size.width / 2 - 15)
                                    .cornerRadius(12)
                                FaceDetectionOverlayView(
                                    observations: sessionCoordinator.backFaceObservations,
                                    mirrored: false,
                                    showLandmarks: showFaceLandmarks,
                                    dockSubject: nil
                                )
                                    .aspectRatio(3/4, contentMode: .fit)
                                    .frame(width: geometry.size.width / 2 - 15)
                            }
                        } else {
                            Text("Back camera unavailable")
                                .frame(width: geometry.size.width / 2 - 15, height: (geometry.size.width / 2 - 15) * 4/3)
                                .background(Color.gray.opacity(0.3))
                                .cornerRadius(12)
                        }
                    }
                }

                dockKitStatusPanel

                // Transcription Log
                VStack {
                    Text("Transcription Log")
                        .font(.headline)
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(transcripts.reversed(), id: \.self) { transcript in
                                Text(transcript)
                                    .padding(.vertical, 2)
                            }
                        }
                    }
                    .frame(height: 150)
                    .background(Color.gray.opacity(0.1))
                    .cornerRadius(12)
                }
                .padding()

                VStack {
                    Text("Speaking: \(sessionCoordinator.liveSpeakingConfidence, specifier: "%.2f")")
                    Text("Looking: \(sessionCoordinator.liveLookingConfidence, specifier: "%.2f")")
                    Text("Face Captured: \(sessionCoordinator.liveFaceDetected ? "true" : "false")")
                    Text("Probable User: \(sessionCoordinator.liveProbableUser) (\(sessionCoordinator.liveProbableUserScore, specifier: "%.2f"))")
                    if let aligned = sessionCoordinator.lastAlignedFace {
                        Image(uiImage: aligned)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 112, height: 112)
                            .border(Color.gray)
                    }
                }
                .padding()
                .background(Color.gray.opacity(0.1))
                .cornerRadius(12)

                // Add this new Text view to display the best match name
                Text("Back Camera Face: \(bestMatchName)")
                    .padding()
                    .background(Color.gray.opacity(0.1))
                    .cornerRadius(12)
            }
            .padding()

        }
        .padding()
        .onReceive(audioCoordinator.$latestTranscript) { newTranscript in
            if !newTranscript.isEmpty {
                transcripts.append(newTranscript)
            }
        }
        .onReceive(audioCoordinator.$isSpeechActive) { isSpeechActive in
            if isSpeechActive {
                startCollectingEmbeddings()
            } else {
                stopCollectingEmbeddings()
            }
        }
        .onReceive(sessionCoordinator.$sessionToggleRequestedAt) { requestedAt in
            guard requestedAt != nil else { return }
            toggleSession()
        }
        .onReceive(NotificationCenter.default.publisher(for: .sampleFacesReimported)) { _ in
            resetFaceMatchingState()
            loadFaceEmbeddings()
            print("Sample faces re-imported; embedding indexes reloaded")
        }
        .onAppear {
            loadFaceEmbeddings()

            // Start the back camera face detection timer
            startBackCameraFaceDetection()
        }
        .onDisappear {
            // Stop the timer when the view disappears
            backCameraFaceTimer?.invalidate()
        }
    }

    private var mostSalientDockPerson: DockAccessory.TrackedPerson? {
        sessionCoordinator.trackedSubjects.compactMap { subject in
            if case .person(let person) = subject {
                return person
            }
            return nil
        }
        .min { lhs, rhs in
            (lhs.saliencyRank ?? Int.max) < (rhs.saliencyRank ?? Int.max)
        }
    }

    private var dockKitStatusPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Circle()
                    .fill(dockStatusColor)
                    .frame(width: 12, height: 12)
                Text("DockKit")
                    .font(.headline)
                Spacer()
            }

            Text(dockAccessorySummary)
                .font(.subheadline)

            Text("Tracking button: \(sessionCoordinator.trackingButtonEnabled ? "On" : "Off")")
            Text("System tracking: \(sessionCoordinator.isSystemTrackingEnabled ? "On" : "Off")")
            Text("Framing: \(sessionCoordinator.currentFramingMode)")

            if sessionCoordinator.gimbalStandbySuspected {
                TimelineView(.periodic(from: Date(), by: 1.0)) { context in
                    Text("⚠️ Gimbal standby suspected — press a button on the dock to wake (\(gimbalStandbyAgeText(at: context.date)))")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }

            if let lastDockKitError = sessionCoordinator.lastDockKitError {
                Text(lastDockKitError)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.gray.opacity(0.1))
        .cornerRadius(12)
        .padding(.horizontal)
    }

    private var dockStatusColor: Color {
        if sessionCoordinator.lastDockKitError != nil {
            return .orange
        }

        switch sessionCoordinator.dockState {
        case .docked:
            return .green
        case .undocked, .unknown:
            return .gray
        }
    }

    private var dockAccessorySummary: String {
        guard sessionCoordinator.dockState == .docked else {
            return "No dock connected"
        }

        let name = sessionCoordinator.accessoryName ?? "Dock connected"
        if let firmwareVersion = sessionCoordinator.firmwareVersion, !firmwareVersion.isEmpty {
            return "\(name) • Firmware \(firmwareVersion)"
        }
        return name
    }

    private func gimbalStandbyAgeText(at date: Date) -> String {
        guard let lastTrackingUpdateAt = sessionCoordinator.lastTrackingUpdateAt else {
            return "no tracking updates yet"
        }

        let age = max(0, Int(date.timeIntervalSince(lastTrackingUpdateAt)))
        return "no updates for \(age)s"
    }

    private func toggleSession() {
        if isSessionActive {
            audioCoordinator.endSession()
        } else {
            audioCoordinator.startSession()
        }
        isSessionActive.toggle()
    }

    private func resetDatabase() {
        DBHelper.shared.resetAndReimport()

        resetFaceMatchingState()
        loadFaceEmbeddings()

        print("Database reset completed")
    }

    private func resetFaceMatchingState() {
        // Reset state variables
        faceEmbeddings = []
        averageFaceEmbedding = nil
        firstEmbeddingCaptured = false
        embeddingMatchLog = []
    }

    private func startCollectingEmbeddings() {
        faceEmbeddings = []
        embeddingTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            Task {
                await collectFaceEmbedding()
            }
        }
        print("Started collecting face embeddings.")
    }

    private func stopCollectingEmbeddings() {
        embeddingTimer?.invalidate()
        embeddingTimer = nil
        calculateAverageFaceEmbedding()
        print("Stopped collecting face embeddings.")
    }

    private func collectFaceEmbedding() async {
        do {
            let capturedImage = try await sessionCoordinator.captureFace()

            // Check if there's a tracked person with looking confidence > 0.8
            if let _ = sessionCoordinator.trackedSubjects.first(where: { subject in
                if case .person(let person) = subject,
                   let lookingConfidence = person.lookingAtCameraConfidence,
                   lookingConfidence > 0.8 {
                    return true
                }
                return false
            }) {
                if let embedding = Self.biggestFace(in: faceIdentifier.findFaces(image: capturedImage)) {
                    DispatchQueue.main.async {
                        self.faceEmbeddings.append(embedding.embedding)
                        
                        // If this is the first embedding captured during this speech session
                        if !self.firstEmbeddingCaptured {
                            self.firstEmbeddingCaptured = true
                            if let matchedUser = self.matchFaceToUser(embedding.embedding) {
                                self.audioCoordinator.sendProbableUserMessage(matchedUser)
                            } else {
                                self.audioCoordinator.sendProbableUserMessage(nil)
                            }
                        }
                    }
                }
            }
        } catch {
            print("Face capture error: \(error)")
        }
    }

    private func calculateAverageFaceEmbedding() {
        guard !faceEmbeddings.isEmpty else { return }

        averageFaceEmbedding = averageEmbeddings(faceEmbeddings)

        // Use captureFace instead of getLatestFrame
        Task {
            do {
                let capturedFaceImage = try await sessionCoordinator.captureFace()
                if let fileName = DBHelper.shared.saveFrameAsImage(capturedFaceImage),
                   let averageEmbedding = averageFaceEmbedding {
                    // Store the average embedding and filename in the database
                    if let embeddingId = DBHelper.shared.storeFaceEmbedding(averageEmbedding, filename: fileName) {
                        print("Stored average face embedding with ID: \(embeddingId)")

                        // Add the new embedding to the EmbeddingIndex
                        embeddingIndex.add(vector: averageEmbedding, localIdentifier: fileName)
                        print("Added new embedding to the index")
                    }

                    // Match the face to a user
                    if let matchedUser = matchFaceToUser(averageEmbedding) {
                        DispatchQueue.main.async {
                            self.probableUser = matchedUser.name
                        }
                    }
                    firstEmbeddingCaptured = false
                }
            } catch {
                print("Error capturing face image: \(error)")
            }
        }

        print("Average Face Embedding calculated and stored. Total embeddings: \(faceEmbeddings.count)")
    }

    private func loadImage(for identifier: String) -> UIImage? {
        let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let fileURL = documentsDirectory.appendingPathComponent(identifier)
        return UIImage(contentsOfFile: fileURL.path)
    }

    private static func biggestFace(in faces: [(bbox: CGRect, embedding: [Float], aligned: CGImage)]) -> (bbox: CGRect, embedding: [Float], aligned: CGImage)? {
        faces.max { lhs, rhs in
            lhs.bbox.width * lhs.bbox.height < rhs.bbox.width * rhs.bbox.height
        }
    }

    private func loadFaceEmbeddings() {
        // Initialize the EmbeddingIndexes
        embeddingIndex = EmbeddingIndex(name: "FaceEmbeddings", dim: 512)
        userEmbeddingIndex = EmbeddingIndex(name: "UserEmbeddings", dim: 512)

        // Load existing embeddings from the database
        let embeddings = DBHelper.shared.getAllFaceEmbeddings()
        for (embedding, identifier) in embeddings {
            embeddingIndex.add(vector: embedding, localIdentifier: identifier)
        }

        print("Loaded \(embeddings.count) face embeddings into the index")
        updateUserEmbeddingIndex()
        sessionCoordinator.attachEmbeddingIndexes(face: embeddingIndex, user: userEmbeddingIndex)
    }

    // Add a new function to update the user embedding index
    private func updateUserEmbeddingIndex() {
        // Clear the existing index
        userEmbeddingIndex.clear()

        // Get all users with their average embeddings
        let usersWithEmbeddings = DBHelper.shared.getUsersWithAverageEmbeddings()

        // Add each user's average embedding to the index
        for (user, averageEmbedding) in usersWithEmbeddings {
            userEmbeddingIndex.add(vector: averageEmbedding, localIdentifier: user.name)
            let search = userEmbeddingIndex.search(vector: averageEmbedding, k: 1)
            print("Found \(search.map(\.1)) for \(user.name)")
        }
        
        print("Updated user embedding index with \(usersWithEmbeddings.count) users")
    }

    // Add a function to match a face to a user name
    private func matchFaceToUser(_ faceEmbedding: [Float]) -> (name: String, similarity: Double)? {
        if let (matchedUser, similarity) = DBHelper.shared.findBestMatchingUser(for: faceEmbedding) {
            print("Matched face to user: \(matchedUser.name), similarity: \(similarity)")
            DispatchQueue.main.async {
                self.probableUser = matchedUser.name
            }
            return (name: matchedUser.name, similarity: similarity)
        }
        DispatchQueue.main.async {
            self.probableUser = "Unknown"
        }
        return nil
    }

    // Add this new function to start the back camera face detection
    private func startBackCameraFaceDetection() {
        backCameraFaceTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task {
                await findBackCameraFace()
            }
        }
    }

    // Add this new function to find faces in the back camera image
    private func findBackCameraFace() async {
        do {
            let capturedImage = try await sessionCoordinator.captureImage(from: "back")
            if let image = UIImage(data: capturedImage),
               let embedding = Self.biggestFace(in: faceIdentifier.findFaces(image: image)) {
                if let matchedUser = matchFaceToUser(embedding.embedding) {
                    DispatchQueue.main.async {
                        self.bestMatchName = matchedUser.name
                    }
                } else {
                    DispatchQueue.main.async {
                        self.bestMatchName = "Unknown face"
                    }
                }
            } else {
                DispatchQueue.main.async {
                    self.bestMatchName = "No face detected"
                }
            }
        } catch {
            print("Error capturing back camera image: \(error)")
        }
    }
}

#Preview {
    ContentView()
}
