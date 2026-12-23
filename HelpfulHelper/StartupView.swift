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
        if let knownFaces {
            ContentView(knownFaces: knownFaces)
        } else {
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                Text(step.rawValue)
                    .font(.headline)
                if step == .faceModel {
                    Text("This takes longer after an update.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .padding()
            .task { await start() }
        }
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
