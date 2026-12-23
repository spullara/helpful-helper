import Foundation

class ToolHandler {
    private let cameraCoordinator: CameraSessionCoordinator

    init(cameraCoordinator: CameraSessionCoordinator) {
        self.cameraCoordinator = cameraCoordinator
    }

    /// Always returns an output, because the backend cannot continue until every call has a result.
    func output(for call: LiveSession.FunctionCall) async -> Any {
        let arguments = (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) as? [String: Any] ?? [:]
        do {
            switch call.name {
            case "observe":
                return try await observe(arguments)
            case "associateLastFaceWithUser":
                return try associateLastFace(arguments)
            case "animateGimbal":
                return try await animateGimbal(arguments)
            case "moveDock":
                return try await moveDock(arguments)
            case "followPeople":
                await cameraCoordinator.followPeople()
                return "The dock follows people again."
            default:
                throw ToolHandlerError.unknownFunction(call.name)
            }
        } catch {
            print("[ToolHandler] \(call.name) failed: \(error)")
            return "Error: \(error.localizedDescription)"
        }
    }

    private func observe(_ arguments: [String: Any]) async throws -> Any {
        let camera = try requiredString("camera", in: arguments)
        guard camera == "both" else { return try await look(through: camera) }

        var content: [[String: Any]] = []
        for camera in ["front", "back"] {
            do {
                content += try await look(through: camera)
            } catch {
                content.append(["type": "input_text", "text": "\(camera) camera. Error: no image is available."])
            }
        }
        return content
    }

    private func look(through camera: String) async throws -> [[String: Any]] {
        let imageData = try await cameraCoordinator.captureImage(from: camera)
        let faces = cameraCoordinator.identifyFaces(in: imageData).map { face in
            let box = face.bbox
            return String(format: "%@ (match %.2f) at x=%.2f, y=%.2f, w=%.2f, h=%.2f",
                          face.name, face.score, box.minX, 1 - box.maxY, box.width, box.height)
        }

        return [
            [
                "type": "input_text",
                "text": """
                \(camera) camera. Faces: \(faces.isEmpty ? "none detected" : faces.joined(separator: "; ")).
                Positions are normalized 0-1 from the top left.
                """
            ],
            [
                "type": "input_image",
                "image_url": "data:image/jpeg;base64,\(imageData.base64EncodedString())",
                "detail": "auto"
            ]
        ]
    }

    private func associateLastFace(_ arguments: [String: Any]) throws -> String {
        let userName = try requiredString("userName", in: arguments)
        return DBHelper.shared.associateLastEmbeddingWithUser(userName: userName)
            ? "Successfully associated the last face with user: \(userName)"
            : "Failed to associate the last face with user: \(userName)"
    }

    private func animateGimbal(_ arguments: [String: Any]) async throws -> String {
        let animation = try requiredString("animation", in: arguments)
        return describe(await cameraCoordinator.performGimbalAnimation(animation))
    }

    private func moveDock(_ arguments: [String: Any]) async throws -> String {
        guard let pan = arguments["panDegrees"] as? Double, let tilt = arguments["tiltDegrees"] as? Double else {
            throw ToolHandlerError.missingArgument("panDegrees or tiltDegrees")
        }
        let speeds = ["slow": 20.0, "normal": 60.0, "fast": 120.0]
        return describe(await cameraCoordinator.moveDock(
            panDegrees: pan,
            tiltDegrees: tilt,
            isRelative: try requiredString("mode", in: arguments) == "relative",
            degreesPerSecond: speeds[try requiredString("speed", in: arguments)] ?? 60
        ))
    }

    private func describe(_ result: DockCommandResult) -> String {
        switch result {
        case .success:
            return "Movement completed."
        case .limited:
            return "The dock moved as far as it can, but not the full amount."
        case .noGimbal:
            return "Error: no dock is connected."
        case .error(let message):
            return "Error: \(message)"
        }
    }

    private func requiredString(_ key: String, in arguments: [String: Any]) throws -> String {
        guard let value = arguments[key] as? String, !value.isEmpty else {
            throw ToolHandlerError.missingArgument(key)
        }
        return value
    }
}

enum ToolHandlerError: LocalizedError {
    case unknownFunction(String)
    case missingArgument(String)

    var errorDescription: String? {
        switch self {
        case .unknownFunction(let name): return "Unknown function \(name)"
        case .missingArgument(let name): return "Missing argument \(name)"
        }
    }
}
