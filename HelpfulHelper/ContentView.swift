import SwiftUI
import AVFoundation
import DockKit
import Vision
import CoreFoundation
import UIKit

struct ContentView: View {
    let knownFaces: KnownFaces
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            MainView(knownFaces: knownFaces)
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

    @StateObject private var sessionCoordinator: CameraSessionCoordinator
    @StateObject private var audioCoordinator: AudioStreamCoordinator

    private let knownFaces: KnownFaces
    @State private var hasAppeared = false

    // Add these new properties
    @State private var backCameraFaceTimer: Timer?
    @State private var bestMatchName: String = "No face detected"
    @AppStorage("showFaceLandmarks") private var showFaceLandmarks: Bool = false

    init(knownFaces: KnownFaces) {
        self.knownFaces = knownFaces
        _sessionCoordinator = StateObject(wrappedValue: .shared)
        _audioCoordinator = StateObject(wrappedValue: AudioStreamCoordinator(cameraCoordinator: .shared))
    }

    var body: some View {
        GeometryReader { geometry in
            VStack {
                HollyFaceView(isAwake: audioCoordinator.isSessionActive, voiceLevel: audioCoordinator.voiceLevel)
                    .frame(maxWidth: .infinity, maxHeight: 210)

                Button(action: toggleSession) {
                    Text(audioCoordinator.isSessionActive ? "Bye, Holly" : "Hey, Holly")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(audioCoordinator.isSessionActive ? Color.red : Color.green)
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }

                if let problem = audioCoordinator.wakeWordProblem {
                    Text(problem)
                        .font(.caption)
                        .foregroundColor(.secondary)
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
                                lookOverlay(for: "front")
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
                                lookOverlay(for: "back")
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

                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading) {
                        Text("Speaking: \(sessionCoordinator.liveSpeakingConfidence, specifier: "%.2f")")
                        Text("Looking: \(sessionCoordinator.liveLookingConfidence, specifier: "%.2f")")
                        Text("Face Captured: \(sessionCoordinator.liveFaceDetected ? "true" : "false")")
                        Text("Probable User: \(sessionCoordinator.liveProbableUser) (\(sessionCoordinator.liveProbableUserScore, specifier: "%.2f"))")
                    }

                    if let aligned = sessionCoordinator.lastAlignedFace {
                        Image(uiImage: aligned)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 112, height: 112)
                            .border(Color.gray)
                    } else {
                        Color.gray.opacity(0.2)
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
            .padding([.horizontal, .bottom])
            .padding(.top, 4)
        }
        .padding([.horizontal, .bottom])
        .onReceive(sessionCoordinator.$sessionToggleRequestedAt) { requestedAt in
            guard requestedAt != nil else { return }
            toggleSession()
        }
        .onAppear {
            if hasAppeared {
                // Settings can change people.
                knownFaces.reloadUsers()
            } else {
                hasAppeared = true
                sessionCoordinator.knownFaces = knownFaces
            }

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

    /// What Holly sees, on top of the live picture.
    private func lookOverlay(for camera: String) -> some View {
        ZStack {
            if let look = sessionCoordinator.look, look.camera == camera {
                Color.black
                    .overlay { Image(uiImage: look.image).resizable().scaledToFit() }
                    .overlay(alignment: .bottomTrailing) {
                        if look.zoom > 1 {
                            Text("\(look.zoom.formatted(.number.precision(.fractionLength(0...1))))\u{00D7}")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.black.opacity(0.6), in: Capsule())
                                .padding(8)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: sessionCoordinator.look)
    }

    private var dockKitStatusPanel: some View {
        let (text, symbol, color) = dockStatus
        let isFollowing = Binding(
            get: { sessionCoordinator.isFollowingEnabled },
            set: { isOn in Task { await sessionCoordinator.setFollowing(isOn) } }
        )
        return Toggle(isOn: isFollowing) {
            Label(text, systemImage: symbol)
                .font(.headline)
                .foregroundStyle(color)
                .contentTransition(.opacity)
                .animation(.easeInOut(duration: 0.25), value: text)
        }
            .accessibilityHint("Turns following on or off")
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(Color.gray.opacity(0.1))
            .cornerRadius(12)
            .padding(.horizontal)
    }

    private var dockStatus: (text: String, symbol: String, color: Color) {
        switch sessionCoordinator.dockActivity {
        case .following: return ("Following you", "person.fill.viewfinder", .green)
        case .looking: return ("Looking for you", "viewfinder", .orange)
        case .turning: return ("Not following: turning", "arrow.triangle.2.circlepath", .blue)
        case .holding: return ("Not following: holding still", "pause.circle.fill", .blue)
        case .off: return ("Following is off", "person.slash.fill", .secondary)
        case .notResponding: return ("Not following: no response", "exclamationmark.triangle.fill", .red)
        case .disconnected: return ("Dock disconnected", "xmark.circle.fill", .red)
        }
    }

    private func toggleSession() {
        if audioCoordinator.isSessionActive {
            audioCoordinator.endSession()
        } else {
            audioCoordinator.startSession()
        }
    }

    // Add this new function to start the back camera face detection
    private func startBackCameraFaceDetection() {
        backCameraFaceTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
            Task {
                await findBackCameraFace()
            }
        }
    }

    private func findBackCameraFace() async {
        do {
            let image = try await sessionCoordinator.captureImage(from: "back")
            // Face recognition must stay off the main thread, which handles audio.
            let faces = await Task.detached(priority: .utility) { [sessionCoordinator] in
                sessionCoordinator.identifyFaces(in: image)
            }.value
            bestMatchName = faces.max { $0.bbox.width < $1.bbox.width }?.name ?? "No face detected"
        } catch {
            print("Error capturing back camera image: \(error)")
        }
    }
}

#Preview {
    StartupView()
}
