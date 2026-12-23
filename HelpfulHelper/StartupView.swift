import SwiftUI

struct KnownFaces {
    let faces = EmbeddingIndex(name: "FaceEmbeddings", dim: 512)
    let users = EmbeddingIndex(name: "UserEmbeddings", dim: 512)

    init() {
        for (embedding, identifier) in DBHelper.shared.getAllFaceEmbeddings() {
            faces.add(vector: embedding, localIdentifier: identifier)
        }
        print("Loaded \(faces.getCount()) face embeddings into the index")
        reloadUsers()
    }

    func reloadUsers() {
        users.clear()
        for (user, averageEmbedding) in DBHelper.shared.getUsersWithAverageEmbeddings() {
            users.add(vector: averageEmbedding, localIdentifier: user.name)
        }
        print("Updated user embedding index with \(users.getCount()) users")
    }
}

/// Shows progress while the slow startup work runs off the main thread.
struct StartupView: View {
    private enum Step: String {
        case faceModel = "Preparing face recognition"
        case people = "Loading people"
    }

    @State private var step = Step.faceModel
    @State private var knownFaces: KnownFaces?

    var body: some View {
        ZStack {
            if let knownFaces {
                ContentView(knownFaces: knownFaces)
            } else {
                splash
                    .transition(.opacity)
                    .task { await start() }
            }
        }
        .animation(.easeOut(duration: 0.35), value: knownFaces == nil)
    }

    /// Holly has the same size and position as on the launch screen, so the change is not visible.
    private var splash: some View {
        ZStack {
            Color(.hollyGreen)
            Image(.holly)
                .accessibilityHidden(true)
                .overlay(alignment: .top) {
                    VStack(spacing: 4) {
                        Text("Holly")
                            .font(.system(size: 52, weight: .bold, design: .rounded))
                        Text("the Helpful Helper")
                            .font(.system(.title3, design: .rounded, weight: .medium))
                            .opacity(0.85)
                    }
                    .fixedSize()
                    .alignmentGuide(.top) { $0[.bottom] + 24 }
                }
                .overlay(alignment: .bottom) {
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(.white)
                        Text(step.rawValue)
                            .font(.system(.subheadline, design: .rounded, weight: .medium))
                            .opacity(0.85)
                    }
                    .fixedSize()
                    .alignmentGuide(.bottom) { $0[.top] - 48 }
                }
        }
        .foregroundStyle(.white)
        .ignoresSafeArea()
    }

    private func start() async {
        let startedAt = Date()
        await Task.detached(priority: .userInitiated) { Faces.loadModel() }.value
        print("[Startup] Face model ready after \(Date().timeIntervalSince(startedAt))s")
        step = .people
        knownFaces = await Task.detached(priority: .userInitiated) { KnownFaces() }.value
        print("[Startup] Ready after \(Date().timeIntervalSince(startedAt))s")
    }
}
