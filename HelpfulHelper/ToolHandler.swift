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
            case "rememberFace":
                return await cameraCoordinator.rememberFace(
                    as: try requiredString("name", in: arguments).trimmingCharacters(in: .whitespacesAndNewlines),
                    isSamePerson: arguments["isSamePerson"] as? Bool ?? false
                )
            case "renamePerson":
                return cameraCoordinator.renamePerson(
                    from: try requiredString("currentName", in: arguments).trimmingCharacters(in: .whitespacesAndNewlines),
                    to: try requiredString("newName", in: arguments).trimmingCharacters(in: .whitespacesAndNewlines)
                )
            case "animateGimbal":
                return try await animateGimbal(arguments)
            case "moveDock":
                return try await moveDock(arguments)
            case "followPeople":
                guard let isOn = arguments["isOn"] as? Bool else { throw ToolHandlerError.missingArgument("isOn") }
                await cameraCoordinator.setFollowing(isOn)
                return await dockReport()
            case "dockStatus":
                return await dockReport()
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
        let zoom = arguments["zoom"] as? Double ?? 1
        let center = CGPoint(x: arguments["centerX"] as? Double ?? 0.5, y: arguments["centerY"] as? Double ?? 0.5)
        guard camera == "both" else { return try await look(through: camera, zoom: zoom, center: center) }

        var content: [[String: Any]] = []
        for camera in ["front", "back"] {
            do {
                content += try await look(through: camera, zoom: 1, center: center)
            } catch {
                content.append(["type": "input_text", "text": "\(camera) camera. Error: no image is available."])
            }
        }
        return content
    }

    private func look(through camera: String, zoom: Double, center: CGPoint) async throws -> [[String: Any]] {
        let (imageData, part) = try await cameraCoordinator.capturePhoto(from: camera, zoom: zoom, center: center)
        let faces = cameraCoordinator.identifyFaces(in: imageData).map { face in
            let box = face.bbox
            return String(format: "%@ (match %.2f) at x=%.2f, y=%.2f, w=%.2f, h=%.2f",
                          face.name, face.score, box.minX, 1 - box.maxY, box.width, box.height)
        }

        let enlarged = String(
            format: " This image shows only x %.2f to %.2f and y %.2f to %.2f of the whole view. To zoom again, convert the new center to the whole view.",
            part.minX, part.maxX, part.minY, part.maxY
        )

        return [
            [
                "type": "input_text",
                "text": """
                \(camera) camera. Faces: \(faces.isEmpty ? "none detected" : faces.joined(separator: "; ")).
                Positions are normalized 0-1 from the top left of this image.\(zoom > 1 ? enlarged : "")
                """
            ],
            [
                "type": "input_image",
                "image_url": "data:image/jpeg;base64,\(imageData.base64EncodedString())",
                "detail": "auto"
            ]
        ]
    }

    private func animateGimbal(_ arguments: [String: Any]) async throws -> String {
        let animation = try requiredString("animation", in: arguments)
        return describe(await cameraCoordinator.performGimbalAnimation(animation))
    }

    private func moveDock(_ arguments: [String: Any]) async throws -> String {
        guard let pan = arguments["panDegrees"] as? Double, let tilt = arguments["tiltDegrees"] as? Double else {
            throw ToolHandlerError.missingArgument("panDegrees or tiltDegrees")
        }
        let speeds = ["slow": 15.0, "normal": 30.0, "fast": 60.0]
        let before = await cameraCoordinator.dockDescription
        let result = describe(await cameraCoordinator.moveDock(
            panDegrees: pan,
            tiltDegrees: tilt,
            isRelative: try requiredString("mode", in: arguments) == "relative",
            degreesPerSecond: speeds[try requiredString("speed", in: arguments)] ?? 30
        ))
        return "\(result) Before this movement: \(before) \(await dockReport())"
    }

    @MainActor
    private func dockReport() -> String {
        "At the start of this request: \(cameraCoordinator.dockDescriptionAtRequest) Now: \(cameraCoordinator.dockDescription)"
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
            return "Error: \(message)."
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
