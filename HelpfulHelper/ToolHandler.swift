import Foundation
import UIKit

class ToolHandler {
    private let cameraCoordinator: CameraSessionCoordinator
    
    init(cameraCoordinator: CameraSessionCoordinator) {
        self.cameraCoordinator = cameraCoordinator
    }
    
    var toolDefinitions: [[String: Any]] {
        return [
//            [
//                "type": "function",
//                "name": "observe",
//                "description": """
//                Allows the AI to visually perceive its surroundings using the mounted camera.
//                The AI can use this to gather information about the environment, recognize people or objects,
//                and provide more contextual responses. The observation is private to the AI,
//                so it must describe what it sees to the user if asked about the environment.
//                """,
//                "parameters": [
//                    "type": "object",
//                    "properties": [
//                        "query": [
//                            "description": """
//                            The specific aspect or question about the environment that the AI wants to observe.
//                            This can range from general scene description to specific object or person identification.
//                            """,
//                            "type": "string"
//                        ],
//                        "camera": [
//                            "description": """
//                            The camera direction to use for observation, either 'front' or 'back'.
//                            Use 'front' for self-view or when interacting directly with users,
//                            and 'back' for observing the broader environment.
//                            """,
//                            "type": "string"
//                        ]
//                    ],
//                    "required": ["query", "camera"]
//                ]
//            ],
            [
                "type": "function",
                "name": "webSearch",
                "description": "Performs a web search using the Bing Search API and returns the results.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "query": [
                            "description": "The search query to be used.",
                            "type": "string"
                        ]
                    ],
                    "required": ["query"]
                ]
            ],
            [
                "type": "function",
                "name": "associateLastFaceWithUser",
                "description": "Associates the last detected face with a users's name.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "userName": [
                            "type": "string",
                            "description": "The name of the user to associate with the face of the user."
                        ]
                    ],
                    "required": ["userName"]
                ]
            ],
            [
                "type": "function",
                "name": "animateGimbal",
                "description": "Animates the dock gimbal with a short physical gesture.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "animation": [
                            "type": "string",
                            "enum": ["yes", "no", "wakeup", "kapow"],
                            "description": "The gimbal animation to perform."
                        ],
                        "reason": [
                            "type": "string",
                            "description": "Optional reason for logging why the animation was requested."
                        ]
                    ],
                    "required": ["animation"]
                ]
            ]
        ]
    }
    
    func handleFunctionCall(name: String, callId: String, arguments: String) async throws -> [String: Any] {
        guard let argsData = arguments.data(using: .utf8),
              let argsJson = try? JSONSerialization.jsonObject(with: argsData) as? [String: Any] else {
            throw ToolHandlerError.invalidFunctionCall
        }
        
        switch name {
        case "observe":
            return try await handleObserve(callId: callId, arguments: argsJson)
        case "webSearch":
            return try await handleWebSearch(callId: callId, arguments: argsJson)
        case "associateLastFaceWithUser":
            return try await handleAssociateLastFaceWithUser(callId: callId, arguments: argsJson)
        case "animateGimbal":
            return await handleAnimateGimbal(callId: callId, arguments: argsJson)
        default:
            throw ToolHandlerError.unknownFunction
        }
    }
    
    private func handleObserve(callId: String, arguments: [String: Any]) async throws -> [String: Any] {
        throw ToolHandlerError.unknownFunction
    }
        
    private func handleWebSearch(callId: String, arguments: [String: Any]) async throws -> [String: Any] {
        guard let query = arguments["query"] as? String else {
            throw ToolHandlerError.invalidArguments
        }
        
        let searchResults = try await performWebSearch(query: query)
        
        return [
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": callId,
                "output": searchResults
            ]
        ]
    }
    
    private func performWebSearch(query: String) async throws -> String {
        let apiKey = Env.getValue(forKey: "BING_API_KEY")!
        let encodedQuery = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
        let urlString = "https://api.bing.microsoft.com/v7.0/search?q=\(encodedQuery)"
        
        guard let url = URL(string: urlString) else {
            throw ToolHandlerError.invalidURL
        }
        
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        
        let (data, _) = try await URLSession.shared.data(for: request)
        
        guard let json = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any],
              let webPages = json["webPages"] as? [String: Any],
              let value = webPages["value"] as? [[String: Any]] else {
            throw ToolHandlerError.invalidResponse
        }
        
        let results = value.map { result -> [String: String] in
            return [
                "name": result["name"] as? String ?? "",
                "url": result["url"] as? String ?? "",
                "date": result["datePublishedDisplayText"] as? String ?? "",
                "snippet": result["snippet"] as? String ?? ""
            ]
        }
        
        return try JSONSerialization.data(withJSONObject: results).toString()
    }
    private func handleAssociateLastFaceWithUser(callId: String, arguments: [String: Any]) async throws -> [String: Any] {
        guard let userName = arguments["userName"] as? String else {
            throw ToolHandlerError.invalidArguments
        }
        
        let success = DBHelper.shared.associateLastEmbeddingWithUser(userName: userName)
        
        let resultMessage = success ? "Successfully associated the last face with user: \(userName)" : "Failed to associate the last face with user: \(userName)"
        
        return [
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": callId,
                "output": resultMessage
            ]
        ]
    }

    private func handleAnimateGimbal(callId: String, arguments: [String: Any]) async -> [String: Any] {
        guard let animation = arguments["animation"] as? String else {
            return functionCallOutput(callId: callId, output: gimbalStatusJSON(status: "error", message: "Missing required animation"))
        }

        let animationName = animation.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard CameraSessionCoordinator.dockAccessoryAnimation(named: animationName) != nil else {
            return functionCallOutput(callId: callId, output: gimbalStatusJSON(status: "error", message: "Unsupported gimbal animation: \(animation)"))
        }

        if let reason = arguments["reason"] as? String, !reason.isEmpty {
            print("[ToolHandler] animateGimbal requested: \(animationName), reason: \(reason)")
        } else {
            print("[ToolHandler] animateGimbal requested: \(animationName)")
        }

        let result = await cameraCoordinator.performGimbalAnimation(animationName)
        switch result {
        case .success:
            return functionCallOutput(callId: callId, output: "{\"status\":\"ok\"}")
        case .noGimbal:
            return functionCallOutput(callId: callId, output: "{\"status\":\"no_gimbal\"}")
        case .error(let message):
            return functionCallOutput(callId: callId, output: gimbalStatusJSON(status: "error", message: message))
        }
    }

    private func functionCallOutput(callId: String, output: String) -> [String: Any] {
        return [
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": callId,
                "output": output
            ]
        ]
    }

    private func gimbalStatusJSON(status: String, message: String? = nil) -> String {
        var payload = ["status": status]
        if let message {
            payload["message"] = message
        }

        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let string = String(data: data, encoding: .utf8) else {
            return "{\"status\":\"error\",\"message\":\"Failed to encode gimbal status\"}"
        }
        return string
    }
}

enum ToolHandlerError: Error {
    case invalidFunctionCall
    case unknownFunction
    case invalidArguments
    case invalidResponse
    case missingContent
    case invalidURL
}

extension Data {
    func toString() throws -> String {
        guard let str = String(data: self, encoding: .utf8) else {
            throw ToolHandlerError.invalidResponse
        }
        return str
    }
}