import Foundation
import UIKit
import DockKit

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
    @Published var isSessionActive = false
    @Published var isSpeechActive: Bool = false

    private var audioManager: AudioManager?
    private let cameraCoordinator: CameraSessionCoordinator
    private let toolHandler: ToolHandler
    private let session = URLSession(configuration: .default)
    private let apiKey: String
    private var websocket: URLSessionWebSocketTask?
    private var isRecording = false

    // The Live API has no turn events, so a pause in transcript fragments ends a turn.
    private let turnGap: TimeInterval = 1.5
    private var userTurnEnd: DispatchWorkItem?
    private var assistantTurnEnd: DispatchWorkItem?
    private var assistantTranscript = ""
    private var lastPresence = ""

    init(cameraCoordinator: CameraSessionCoordinator) {
        self.apiKey = Env.getValue(forKey: "OPENAI_API_KEY")!
        self.cameraCoordinator = cameraCoordinator
        self.toolHandler = ToolHandler(cameraCoordinator: cameraCoordinator)

        super.init()

        self.audioManager = AudioManager { [weak self] samples in
            self?.processAudioSamples(samples)
        }
    }

    // MARK: - Session

    func startSession() {
        guard !isSessionActive else { return }
        isSessionActive = true
        lastPresence = ""

        var request = URLRequest(url: LiveSession.url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 16 * 1024 * 1024
        websocket = socket
        socket.resume()

        send(LiveSession.startEvent(pace: .current), on: socket)
        receiveMessages(from: socket)
    }

    func endSession() {
        guard isSessionActive, let socket = websocket else { return }
        send(LiveSession.closeEvent, on: socket)
        releaseSession(socket)

        // The receive loop closes the socket after session.closed. This is the fallback.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    private func releaseSession(_ socket: URLSessionWebSocketTask) {
        guard websocket === socket else { return }
        websocket = nil
        isSessionActive = false
        stopRecording()
        audioManager?.clearPlaybackBuffers()
        finishUserTurn()
        finishAssistantTurn()
    }

    private func send(_ payload: [String: Any], on socket: URLSessionWebSocketTask) {
        do {
            let data = try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
            socket.send(.string(String(decoding: data, as: UTF8.self))) { error in
                if let error {
                    print("Failed to send \(payload["type"] ?? "message"): \(error)")
                }
            }
        } catch {
            print("Failed to serialize message: \(error)")
        }
    }

    private func receiveMessages(from socket: URLSessionWebSocketTask) {
        socket.receive { [weak self] result in
            DispatchQueue.main.async {
                guard let self else {
                    socket.cancel(with: .goingAway, reason: nil)
                    return
                }
                switch result {
                case .success(let message):
                    if case .string(let text) = message, let event = LiveSession.parse(text) {
                        self.handle(event, from: socket)
                    }
                    if socket.closeCode == .invalid {
                        self.receiveMessages(from: socket)
                    }
                case .failure(let error):
                    if self.websocket === socket {
                        print("Live connection lost: \(error)")
                    }
                    self.releaseSession(socket)
                }
            }
        }
    }

    private func handle(_ event: LiveSession.Event, from socket: URLSessionWebSocketTask) {
        if case .closed(let reason) = event {
            print("Live session closed: \(reason)")
            releaseSession(socket)
            socket.cancel(with: .normalClosure, reason: nil)
            return
        }
        guard websocket === socket else { return }

        switch event {
        case .started:
            startRecording()
            sendPresence(on: socket)
        case .audio(let data):
            play(data)
        case .userTranscript:
            userSpoke(on: socket)
        case .assistantTranscript(let text):
            assistantTranscript += text
            assistantTurnEnd = schedule(replacing: assistantTurnEnd) { [weak self] in self?.finishAssistantTurn() }
        case .functionCall(let call):
            run(call, on: socket)
        case .error(let message):
            print("Live error: \(message)")
        case .closed, .other:
            break
        }
    }

    private func run(_ call: LiveSession.FunctionCall, on socket: URLSessionWebSocketTask) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let output = await self.toolHandler.output(for: call)
            guard self.websocket === socket else { return }
            for event in LiveSession.functionOutputEvents(callId: call.callId, output: output) {
                self.send(event, on: socket)
            }
        }
    }

    // MARK: - Turns

    private func userSpoke(on socket: URLSessionWebSocketTask) {
        if !isSpeechActive {
            isSpeechActive = true
            sendPresence(on: socket)
        }
        userTurnEnd = schedule(replacing: userTurnEnd) { [weak self] in self?.finishUserTurn() }
    }

    private func finishUserTurn() {
        userTurnEnd?.cancel()
        if isSpeechActive { isSpeechActive = false }
    }

    private func finishAssistantTurn() {
        assistantTurnEnd?.cancel()
        let transcript = assistantTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        assistantTranscript = ""
        if !transcript.isEmpty { latestTranscript = transcript }
    }

    private func schedule(replacing previous: DispatchWorkItem?, _ action: @escaping () -> Void) -> DispatchWorkItem {
        previous?.cancel()
        let item = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + turnGap, execute: item)
        return item
    }

    // MARK: - Presence

    private func sendPresence(on socket: URLSessionWebSocketTask) {
        let isLooking = cameraCoordinator.dockState == .docked ? cameraCoordinator.liveLookingConfidence >= 0.5 : nil
        Task.detached { [weak self, cameraCoordinator] in
            var facts: [String] = []
            for camera in ["front", "back"] {
                guard let image = try? await cameraCoordinator.captureImage(from: camera) else { continue }
                let names = cameraCoordinator.identifyFaces(in: image).map(\.name).sorted()
                facts.append("In view of the \(camera) camera: \(names.isEmpty ? "nobody" : names.joined(separator: ", ")).")
            }
            if let isLooking {
                facts.append("The main person is \(isLooking ? "" : "not ")looking at you.")
            }
            await self?.sendPresence(facts.joined(separator: " "), on: socket)
        }
    }

    @MainActor
    private func sendPresence(_ presence: String, on socket: URLSessionWebSocketTask) {
        guard websocket === socket, presence != lastPresence else { return }
        lastPresence = presence
        send(LiveSession.contextEvent(presence), on: socket)
    }

    // MARK: - Audio

    private func processAudioSamples(_ samples: [Int16]) {
        guard isRecording, let websocket else { return }

        // Only the dock tracks people. While docked with nobody in view, send silence to keep the stream continuous.
        let isAudible = cameraCoordinator.dockState != .docked || cameraCoordinator.trackedSubjects.contains { subject in
            if case .person = subject { return true }
            return false
        }
        let byteCount = samples.count * MemoryLayout<Int16>.size
        let pcm = isAudible ? samples.withUnsafeBytes { Data($0) } : Data(count: byteCount)
        send(LiveSession.audioEvent(pcm), on: websocket)
    }

    private func play(_ audioData: Data) {
        let samples = audioData.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        try? audioManager?.play(samples: samples)
    }

    private func startRecording() {
        guard !isRecording else { return }
        isRecording = true
        UIApplication.shared.isIdleTimerDisabled = true
        try? audioManager?.startRecording()
    }

    private func stopRecording() {
        guard isRecording else { return }
        isRecording = false
        UIApplication.shared.isIdleTimerDisabled = false
        audioManager?.stopRecording()
    }
}
