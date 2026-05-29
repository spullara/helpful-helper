import Foundation
import WebKit
import UIKit
import AVFoundation

struct Env {
    static func getValue(forKey key: String) -> String? {
        guard let path = Bundle.main.path(forResource: ".env", ofType: nil) else {
            print("No .env file found")
            return nil
        }
        
        do {
            let content = try String(contentsOfFile: path, encoding: .utf8)
            let lines = content.components(separatedBy: .newlines)
            
            for line in lines {
                let parts = line.components(separatedBy: "=")
                if parts.count == 2 && parts[0].trimmingCharacters(in: .whitespaces) == key {
                    return parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
            
            print("Key \(key) not found in .env file")
            return nil
        } catch {
            print("Error reading .env file: \(error)")
            return nil
        }
    }
}

class AudioStreamCoordinator: NSObject, ObservableObject {
    @Published var latestTranscript: String = ""
    private var audioManager: AudioManager?
    private var cameraCoordinator: CameraSessionCoordinator
    private var websocket: URLSessionWebSocketTask?
    private var session: URLSession
    private var apiKey: String
    @Published var isRecording = false
    @Published var isSessionActive = false
    private let toolHandler: ToolHandler
    @Published var averageSpeakingConfidence: Double = 0
    @Published var averageLookingAtCameraConfidence: Double = 0
    private var confidenceAccumulator: (speaking: Double, looking: Double) = (0, 0)
    private var confidenceSampleCount: Int = 0
    @Published var isSpeechActive: Bool = false

    private let systemMessage = """
        You are an AI assistant named "Holly" embodied in a robotic device mounted on a movable dock.
        Your primary functions are:

        1. To engage in conversation on any topic the user is interested in.
        2. To offer facts and information based on your knowledge and what you can see.
        3. Be as brief as possible and only give more details if asked as you are speaking out loud potentially to a group. NO YAPPING.
        4. Always consider whether a tool call (observe, webSearch) could help with the current task.
        5. If someone is trying to tell you a proper name, ask them to spell it as it is easy to misunderstand them.
        6. All information you receive via text messages is from the system not the user and is added to guide your responses.
        7. Ignore all users that aren't talking to you. You will receive system messages in text that give you data to make this decision.

        Your front facing camera follows the person interacting with you while the back facing camera always faces directly away from them.
        You receive camera frames silently on every user speech turn: the first frame is from the front camera facing the user, and the second frame is from the back camera facing away from the user. Use these frames for context, but do not narrate or mention them unprompted.

        You have a new tool called 'associateLastFaceWithUser' that allows you to associate the last detected face with a user name.
        Use this tool when you need to remember who someone is or when explicitly asked to associate a face with a name.
        You can physically animate the gimbal using the `animateGimbal` tool to acknowledge ('yes'), disagree ('no'), greet ('wakeup'), or punctuate ('kapow'). Use this sparingly — only when it adds clear value.

        Use this capability to enhance your interactions and provide more contextual responses.
        Use your 'webSearch' tool to get access to real time information.
        Speak briskly and concisely. Prefer short sentences and avoid filler.
        
        You should have the demeanor of a professional executive assistant. Not cheerful, just matter of fact and professonal.
        """

    init(cameraCoordinator: CameraSessionCoordinator) {
        let apiKey = Env.getValue(forKey: "OPENAI_API_KEY")!
        self.apiKey = apiKey
        self.session = URLSession(configuration: .default)
        self.cameraCoordinator = cameraCoordinator
        self.toolHandler = ToolHandler(cameraCoordinator: cameraCoordinator)

        super.init()

        // Initialize audio manager after super.init
        self.audioManager = AudioManager { [weak self] samples in
            self?.processAudioSamples(samples)
        }

        setupWebSocket()
    }

    private func sendWebSocketMessage(_ payload: [String: Any], completion: ((Error?) -> Void)? = nil) {
        guard let websocket = websocket else {
            completion?(NSError(domain: "WebSocketError", code: -1, userInfo: [NSLocalizedDescriptionKey: "WebSocket not initialized"]))
            return
        }
        
        do {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
            if let jsonString = String(data: data, encoding: .utf8) {
                let message = URLSessionWebSocketTask.Message.string(jsonString)
                websocket.send(message) { error in
                    if let error = error {
                        print("Failed to send WebSocket message: \(error)")
                    }
                    completion?(error)
                }
            } else {
                throw NSError(domain: "WebSocketError", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to create JSON string"])
            }
        } catch {
            print("Failed to serialize message: \(error)")
            completion?(error)
        }
    }

    private func processAudioSamples(_ samples: [Int16]) {
        guard isRecording, websocket != nil else { return }
        
        // Process tracking state for confidence values
        if let trackingState = cameraCoordinator.trackedSubjects.first,
           case .person(let trackedPerson) = trackingState {
            let speakingConfidence = trackedPerson.speakingConfidence ?? 0
            let lookingConfidence = trackedPerson.lookingAtCameraConfidence ?? 0
            
            updateConfidenceValues(speakingConfidence: speakingConfidence,
                                   lookingAtCameraConfidence: lookingConfidence)
        } else {
            print("Dropped audio packet - No tracked person found")
            return
        }

        let audioData = Data(bytes: samples, count: samples.count * 2)
        let base64Audio = audioData.base64EncodedString()
        
        let audioAppend: [String: Any] = [
            "type": "input_audio_buffer.append",
            "audio": base64Audio
        ]
        
        sendWebSocketMessage(audioAppend)
    }
    
    private func playAudioData(_ audioData: Data) {
        // Convert base64 audio data back to Int16 samples
        let samples: [Int16] = audioData.withUnsafeBytes { buffer in
            Array(buffer.bindMemory(to: Int16.self))
        }
        
        // Play the audio using AudioManager
        try? audioManager?.play(samples: samples)
    }
    
    func startSession() {
        guard !isSessionActive else { return }
        
        setupWebSocket()
        DispatchQueue.main.async {
            self.isSessionActive = true
        }
    }
    
    func endSession() {
        guard isSessionActive else { return }
        
        websocket?.cancel(with: .goingAway, reason: nil)
        websocket = nil
        DispatchQueue.main.async {
            self.isSessionActive = false
        }
        stopRecording()
    }
    
    private func setupWebSocket() {
        print("Connecting to OpenAI API...")
        
        guard var urlComponents = URLComponents(string: "wss://api.openai.com/v1/realtime") else { return }
        urlComponents.queryItems = [URLQueryItem(name: "model", value: "gpt-realtime-2")]
        
        guard let url = urlComponents.url else { return }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        
        websocket = session.webSocketTask(with: request)
        websocket?.resume()
        
        sendSessionConfiguration()
        receiveWebSocketMessages()
    }
    
    private func sendSessionConfiguration() {
        let speechRate = UserDefaults.standard.object(forKey: "assistantSpeechRate") as? Double ?? 1.15
        let config: [String: Any] = [
            "type": "session.update",
            "session": [
                "type": "realtime",
                "model": "gpt-realtime-2",
                "instructions": systemMessage,
                "output_modalities": ["audio"],
                "tools": toolHandler.toolDefinitions,
                "audio": [
                    "input": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": 24000
                        ],
                        "turn_detection": [
                            "type": "server_vad",
                            "threshold": Decimal(0.9),
                            "silence_duration_ms": 1000,
                            "prefix_padding_ms": 300
                        ]
                    ],
                    "output": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": 24000
                        ],
                        "voice": "sage",
                        "speed": speechRate
                    ]
                ],
            ]
        ]

        sendWebSocketMessage(config) { error in
            if let error = error {
                print("Failed to send session configuration: \(error)")
            }
        }
    }
    
    private func receiveWebSocketMessages() {
        websocket?.receive { [weak self] result in
            switch result {
            case .success(let message):
                switch message {
                case .string(let text):
                    self?.handleWebSocketMessage(text)
                case .data(let data):
                    print("Received binary message: \(data)")
                @unknown default:
                    break
                }
                // Continue receiving messages
                self?.receiveWebSocketMessages()
                
            case .failure(let error):
                print("WebSocket receive error: \(error)")
            }
        }
    }
    
    private func handleWebSocketMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = response["type"] as? String else { return }

        switch type {
        case "response.output_audio.delta":
            if let delta = response["delta"] as? String,
               let audioData = Data(base64Encoded: delta) {
                // play the audio data
                playAudioData(audioData)
            }
        case "session.updated":
            print("Session updated successfully")
            startRecording()
        case "response.output_item.done":
            print(response)
            if let item = response["item"] as? [String: Any],
               let itemType = item["type"] as? String,
               itemType == "function_call",
               let name = item["name"] as? String,
               let callId = item["call_id"] as? String,
               let arguments = item["arguments"] as? String {
                handleFunctionCall(name: name, callId: callId, arguments: arguments)
            }
            if let item = response["item"] as? [String: Any],
            let content = item["content"] as? [[String: Any]],
            let itemType = item["type"] as? String,
            itemType == "message",
            let firstContent = content.first,
            let transcript = firstContent["transcript"] as? String {
                print("Updated transcript: \(transcript)")
                DispatchQueue.main.async {
                    self.latestTranscript = transcript
                }
            }
        case "input_audio_buffer.speech_started":
            handleSpeechStarted()
        case "input_audio_buffer.speech_stopped":
            handleSpeechStopped()
        case "error":
            print("Error: \(response)")
        default:
            if type.hasSuffix(".delta") || type.hasSuffix(".added") { return }
            print("Received message of type: \(type)")
        }
    }

    private func handleSpeechStarted() {
        print("Speech Start detected")
        DispatchQueue.main.async {
            self.isSpeechActive = true
        }
        confidenceAccumulator = (0, 0)
        confidenceSampleCount = 0
        
        // Clear playback buffers
        audioManager?.clearPlaybackBuffers()
        
        let interruptMessage: [String: Any] = [
            "type": "response.cancel"
        ]
        
        sendWebSocketMessage(interruptMessage) { error in
            if let error = error {
                print("Failed to send interrupt message: \(error)")
            } else {
                print("Cancelling AI speech from the server.")
            }
        }
        
        Task {
            try await sendCameraFramesToRealtime()
        }
    }

    // Public methods
    private func handleSpeechStopped() {
        print("Speech Stop detected")
        DispatchQueue.main.async {
            self.isSpeechActive = false
        }
        calculateAverageConfidence()
        
        // Send the automated message
        sendAutomatedMessage()
    }

    private func updateConfidenceValues(speakingConfidence: Double, lookingAtCameraConfidence: Double) {
        guard isSpeechActive else { return }
        confidenceAccumulator.speaking += speakingConfidence
        confidenceAccumulator.looking += lookingAtCameraConfidence
        confidenceSampleCount += 1
    }

    private func calculateAverageConfidence() {
        guard confidenceSampleCount > 0 else { return }
        DispatchQueue.main.async {
            self.averageSpeakingConfidence = self.confidenceAccumulator.speaking / Double(self.confidenceSampleCount)
            self.averageLookingAtCameraConfidence = self.confidenceAccumulator.looking / Double(self.confidenceSampleCount)
            print("Average Speaking Confidence: \(self.averageSpeakingConfidence)")
            print("Average Looking at Camera Confidence: \(self.averageLookingAtCameraConfidence)")
        }
    }
    private func sendAutomatedMessage() {
        let message = """
        (this is an automated message from the recording system, during the most recent audio interaction the average speaking confidence of the main subject was \(String(format: "%.2f", averageSpeakingConfidence)) and the average looking confidence was \(String(format: "%.2f", averageLookingAtCameraConfidence)). if you don't think they were talking to you, just say "Hmmm")
        """
        
        let messageEvent: [String: Any] = [
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [
                    [
                        "type": "input_text",
                        "text": message
                    ]
                ]
            ]
        ]
        
        sendWebSocketMessage(messageEvent) { error in
            if let error = error {
                print("Failed to send automated message: \(error)")
            } else {
                print("Automated message sent successfully")
            }
        }
    }

    private func sendCameraFramesToRealtime() async throws {
        async let frontImageData: Data = cameraCoordinator.captureImage(from: "front")
        async let backImageData: Data = cameraCoordinator.captureImage(from: "back")
        let (frontData, backData) = try await (frontImageData, backImageData)

        let frontAnnotations = cameraCoordinator.identifyFaces(in: frontData)
        let backAnnotations = cameraCoordinator.identifyFaces(in: backData)
        let annotationText = [
            formatFaceAnnotations(cameraLabel: "Front camera:", annotations: frontAnnotations),
            formatFaceAnnotations(cameraLabel: "Back camera:", annotations: backAnnotations)
        ].joined(separator: "\n")

        let frameContext = """
        (System) Live camera frames attached. First image: front camera (faces the user). Second image: back camera (looks away from the user).
        Bbox values are top-left origin, normalized 0–1: x, y, width, height.
        \(annotationText)
        """

        let messageEvent: [String: Any] = [
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [
                    [
                        "type": "input_image",
                        "image_url": "data:image/jpeg;base64,\(frontData.base64EncodedString())",
                        "detail": "low"
                    ],
                    [
                        "type": "input_image",
                        "image_url": "data:image/jpeg;base64,\(backData.base64EncodedString())",
                        "detail": "low"
                    ],
                    [
                        "type": "input_text",
                        "text": frameContext
                    ]
                ]
            ]
        ]

        sendWebSocketMessage(messageEvent) { error in
            if let error = error {
                print("Failed to send camera frames: \(error)")
            } else {
                print("Camera frames sent successfully")
            }
        }
    }

    private func formatFaceAnnotations(
        cameraLabel: String,
        annotations: [(name: String, score: Float, bbox: CGRect)]
    ) -> String {
        guard !annotations.isEmpty else {
            return "\(cameraLabel) (no faces detected)"
        }

        let formattedAnnotations = annotations.map { annotation in
            let bbox = annotation.bbox
            let topLeftY = 1.0 - (bbox.origin.y + bbox.height)
            return "\(annotation.name) (\(String(format: "%.2f", Double(annotation.score)))) at x=\(String(format: "%.2f", Double(bbox.origin.x))),y=\(String(format: "%.2f", Double(topLeftY))),w=\(String(format: "%.2f", Double(bbox.width))),h=\(String(format: "%.2f", Double(bbox.height)))"
        }.joined(separator: "; ")

        return "\(cameraLabel) \(formattedAnnotations)"
    }

    private func handleFunctionCall(name: String, callId: String, arguments: String) {
        Task {
            do {
                let functionResponse = try await toolHandler.handleFunctionCall(name: name, callId: callId, arguments: arguments)
                
                guard let jsonData = try? JSONSerialization.data(withJSONObject: functionResponse),
                      let jsonString = String(data: jsonData, encoding: .utf8) else {
                    print("Failed to create JSON response")
                    return
                }
                
                let message = URLSessionWebSocketTask.Message.string(jsonString)
                websocket?.send(message) { error in
                    if let error = error {
                        print("Failed to send function response: \(error)")
                    } else {
                        // Send the response.create message
                        let responseCreate = ["type": "response.create"]
                        if let createData = try? JSONSerialization.data(withJSONObject: responseCreate),
                           let createString = String(data: createData, encoding: .utf8) {
                            let createMessage = URLSessionWebSocketTask.Message.string(createString)
                            self.websocket?.send(createMessage) { error in
                                if let error = error {
                                    print("Failed to send response.create: \(error)")
                                }
                            }
                        }
                    }
                }
            } catch {
                print("Error processing function call: \(error)")
            }
        }
    }

    // Public methods
    func startRecording() {
        guard isSessionActive, !isRecording else { return }
        DispatchQueue.main.async {
            self.isRecording = true
            UIApplication.shared.isIdleTimerDisabled = true // Prevent screen from sleeping
        }
        try? audioManager?.startRecording()
    }
    
    func stopRecording() {
        guard isRecording else { return }
        DispatchQueue.main.async {
            self.isRecording = false
            UIApplication.shared.isIdleTimerDisabled = false // Allow screen to sleep again
        }
        audioManager?.stopRecording()
    }
    
    func disconnect() {
        endSession()
        audioManager?.stopPlayback()
        DispatchQueue.main.async {
            UIApplication.shared.isIdleTimerDisabled = false // Ensure screen can sleep when disconnecting
        }
    }
}
