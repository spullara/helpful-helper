import Foundation
import AVFAudio
import Speech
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
    @Published var isSessionActive = false
    private var isSpeechActive = false
    @Published var wakeWordProblem: String?

    private var audioManager: AudioManager?
    private let cameraCoordinator: CameraSessionCoordinator
    private let toolHandler: ToolHandler
    private let session = URLSession(configuration: .default)
    private let apiKey: String
    private var websocket: URLSessionWebSocketTask?
    private let wakeWord = WakeWordListener()
    private let voiceMonitor = VoiceMonitor()
    private let memory: ConversationMemory
    private var isStarted = false
    private var isStopRequested = false
    private var isGoingToSleep = false
    private let idleLimit: TimeInterval = 60
    private var idleTimer: DispatchWorkItem?
    private var goodbyeLimit: DispatchWorkItem?
    private var isInForeground = true
    private var hasPermissions = false

    // Speech around the wake word, sent when the session starts. The Live API accepts bursts of up to 5 seconds.
    private var wakeAudio: [Int16] = []
    private let sampleRate = 24000

    // The Live API has no turn events, so a pause in transcript fragments ends a turn.
    private let turnGap: TimeInterval = 1.5
    private var userTurnEnd: DispatchWorkItem?
    private var assistantTurnEnd: DispatchWorkItem?
    private var assistantTranscript = ""
    private var assistantTurnStart = Date()
    private var userTranscript = ""
    private var userTurnStart = Date()
    private var lastPresence = ""

    init(cameraCoordinator: CameraSessionCoordinator) {
        self.apiKey = Env.getValue(forKey: "OPENAI_API_KEY")!
        self.cameraCoordinator = cameraCoordinator
        self.memory = ConversationMemory(apiKey: apiKey)
        self.toolHandler = ToolHandler(cameraCoordinator: cameraCoordinator, memory: memory)

        super.init()

        self.audioManager = AudioManager { [weak self] samples in
            let arrival = Date()
            DispatchQueue.main.async { self?.processAudioSamples(samples, arrival: arrival) }
        }
        wakeWord.onWake = { [weak self] in self?.startSession(afterWakeWord: true) }
        observeListeningConditions()
    }

    // MARK: - Session

    func startSession(afterWakeWord: Bool = false) {
        guard !isSessionActive else { return }
        isSessionActive = true
        isStarted = false
        isStopRequested = false
        isGoingToSleep = false
        cameraCoordinator.isConversationActive = true
        lastPresence = ""
        voiceMonitor.start()
        memory.start()
        cameraCoordinator.listenUntilPersonIsSeen()
        if !afterWakeWord { wakeAudio = [] }

        var request = URLRequest(url: LiveSession.url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = 16 * 1024 * 1024
        websocket = socket
        socket.resume()

        send(LiveSession.startEvent(pace: .current), on: socket)
        receiveMessages(from: socket)
        updateListening()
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
        isStarted = false
        idleTimer?.cancel()
        goodbyeLimit?.cancel()
        cameraCoordinator.isConversationActive = false
        wakeAudio = []
        audioManager?.clearPlaybackBuffers()
        finishUserTurn()
        finishAssistantTurn()
        memory.finish()
        updateListening()
        Task { [cameraCoordinator] in await cameraCoordinator.followPeople() }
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
            let arrival = Date()
            DispatchQueue.main.async {
                guard let self else {
                    socket.cancel(with: .goingAway, reason: nil)
                    return
                }
                switch result {
                case .success(let message):
                    if case .string(let text) = message, let event = LiveSession.parse(text) {
                        self.handle(event, from: socket, arrival: arrival)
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

    private func handle(_ event: LiveSession.Event, from socket: URLSessionWebSocketTask, arrival: Date) {
        if case .closed(let reason) = event {
            print("Live session closed: \(reason)")
            releaseSession(socket)
            socket.cancel(with: .normalClosure, reason: nil)
            return
        }
        guard websocket === socket else { return }

        switch event {
        case .started:
            isStarted = true
            restartIdleTimer(on: socket)
            sendWakeAudio(on: socket)
            sendPresence(on: socket)
        case .audio(let data):
            voiceMonitor.voiceArrived(at: arrival, playbackEnd: audioManager?.playbackEnd)
            play(data)
        case .userTranscript(let text):
            if userTranscript.isEmpty { userTurnStart = arrival }
            userTranscript += text
            voiceMonitor.userSpoke()
            stayAwake()
            restartIdleTimer(on: socket)
            userSpoke(on: socket)
        case .assistantTranscript(let text):
            voiceMonitor.assistantSpoke()
            if assistantTranscript.isEmpty { assistantTurnStart = arrival }
            assistantTranscript += text
            restartIdleTimer(on: socket)
            assistantTurnEnd = schedule(replacing: assistantTurnEnd, after: turnGap) { [weak self] in self?.finishAssistantTurn() }
        case .functionCall(let call):
            run(call, on: socket)
        case .error(let message):
            print("Live error: \(message)")
        case .other("session.delegation.created"):
            voiceMonitor.log("work handed over")
        case .closed, .other:
            break
        }
    }

    private func run(_ call: LiveSession.FunctionCall, on socket: URLSessionWebSocketTask) {
        restartIdleTimer(on: socket)
        if call.name == LiveSession.stopListening {
            sendOutput("Listening stops now.", for: call, on: socket)
            stopAfterGoodbye(on: socket)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.voiceMonitor.log("\(call.name) starts")
            let output = await self.toolHandler.output(for: call)
            self.voiceMonitor.log("\(call.name) ends")
            guard self.websocket === socket else { return }
            self.sendOutput(output, for: call, on: socket)
            self.restartIdleTimer(on: socket)
        }
    }

    private func sendOutput(_ output: Any, for call: LiveSession.FunctionCall, on socket: URLSessionWebSocketTask) {
        for event in LiveSession.functionOutputEvents(callId: call.callId, output: output) {
            send(event, on: socket)
        }
    }

    private func stopAfterGoodbye(on socket: URLSessionWebSocketTask) {
        isStopRequested = true
        isGoingToSleep = false
        goodbyeLimit = schedule(replacing: goodbyeLimit, after: 6) { [weak self] in
            guard let self, self.websocket === socket else { return }
            self.endSession()
        }
    }

    // MARK: - Idle

    private func restartIdleTimer(on socket: URLSessionWebSocketTask) {
        guard !isStopRequested else { return }
        idleTimer = schedule(replacing: idleTimer, after: idleLimit) { [weak self] in
            guard let self, self.websocket === socket else { return }
            print("[Idle] Nobody talked for \(Int(self.idleLimit))s. Going to sleep.")
            self.stopAfterGoodbye(on: socket)
            self.isGoingToSleep = true
            self.send(LiveSession.idleEvent, on: socket)
        }
    }

    /// Someone talked during the idle goodbye, so the conversation continues.
    private func stayAwake() {
        guard isGoingToSleep else { return }
        isGoingToSleep = false
        isStopRequested = false
        goodbyeLimit?.cancel()
    }

    // MARK: - Turns

    private func userSpoke(on socket: URLSessionWebSocketTask) {
        if !isSpeechActive {
            isSpeechActive = true
            sendPresence(on: socket)
        }
        userTurnEnd = schedule(replacing: userTurnEnd, after: turnGap) { [weak self] in self?.finishUserTurn() }
    }

    private func finishUserTurn() {
        userTurnEnd?.cancel()
        isSpeechActive = false
        memory.add(userTranscript.trimmingCharacters(in: .whitespacesAndNewlines), by: "Person", at: userTurnStart)
        userTranscript = ""
    }

    private func finishAssistantTurn() {
        assistantTurnEnd?.cancel()
        voiceMonitor.assistantStopped()
        let transcript = assistantTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        assistantTranscript = ""
        if !transcript.isEmpty { TranscriptLog.shared.add(transcript) }
        memory.add(transcript, by: "Holly", at: assistantTurnStart)
        if isStopRequested {
            isStopRequested = false
            endSession()
        }
    }

    private func schedule(
        replacing previous: DispatchWorkItem?,
        after delay: TimeInterval,
        _ action: @escaping () -> Void
    ) -> DispatchWorkItem {
        previous?.cancel()
        let item = DispatchWorkItem(block: action)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return item
    }

    // MARK: - Presence

    private func sendPresence(on socket: URLSessionWebSocketTask) {
        Task { @MainActor [cameraCoordinator] in cameraCoordinator.noteDockAtRequest() }
        let isLooking = cameraCoordinator.isTrackingPeople ? cameraCoordinator.liveLookingConfidence >= 0.5 : nil
        Task.detached { [weak self, cameraCoordinator] in
            var facts: [String] = []
            var people: Set<String> = []
            for camera in ["front", "back"] {
                guard let image = try? await cameraCoordinator.captureImage(from: camera) else { continue }
                let names = cameraCoordinator.identifyFaces(in: image).map(\.name).sorted()
                people.formUnion(names.filter { $0 != "unknown" })
                facts.append("In view of the \(camera) camera: \(names.isEmpty ? "nobody" : names.joined(separator: ", ")).")
            }
            if let isLooking {
                facts.append("The main person is \(isLooking ? "" : "not ")looking at you.")
            }
            // Each silent update cancels a reply that Holly is about to give, so leave out angles that always change.
            facts.append(await cameraCoordinator.isTrackingPeople ? "The dock follows people." : cameraCoordinator.dockDescription)
            await self?.sendPresence(facts.joined(separator: " "), people: people, on: socket)
        }
    }

    @MainActor
    private func sendPresence(_ presence: String, people: Set<String>, on socket: URLSessionWebSocketTask) {
        guard websocket === socket else { return }
        for note in memory.saw(people) { send(LiveSession.contextEvent(note), on: socket) }
        guard presence != lastPresence else { return }
        lastPresence = presence
        send(LiveSession.contextEvent(presence), on: socket)
    }

    // MARK: - Audio

    private func processAudioSamples(_ samples: [Int16], arrival: Date) {
        guard let websocket else {
            keepWakeAudio(samples, seconds: 2)
            wakeWord.append(samples)
            return
        }
        guard isStarted else {
            keepWakeAudio(samples, seconds: 4.5)
            return
        }

        // When the person leaves, send silence to keep the stream continuous.
        let isAudible = cameraCoordinator.shouldListen
        voiceMonitor.microphoneArrived(at: arrival, samples: samples, isMuted: !isAudible)
        send(LiveSession.audioEvent(pcmData(isAudible ? samples[...] : Array(repeating: 0, count: samples.count)[...])), on: websocket)
    }

    private func keepWakeAudio(_ samples: [Int16], seconds: Double) {
        wakeAudio += samples
        wakeAudio.removeFirst(max(0, wakeAudio.count - Int(seconds * Double(sampleRate))))
    }

    private func sendWakeAudio(on socket: URLSessionWebSocketTask) {
        for start in stride(from: 0, to: wakeAudio.count, by: sampleRate / 2) {
            let end = min(start + sampleRate / 2, wakeAudio.count)
            send(LiveSession.audioEvent(pcmData(wakeAudio[start..<end])), on: socket)
        }
        wakeAudio = []
    }

    private func pcmData(_ samples: ArraySlice<Int16>) -> Data {
        samples.withUnsafeBytes { Data($0) }
    }

    private func play(_ audioData: Data) {
        let samples = audioData.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        try? audioManager?.play(samples: samples)
    }

    func voiceLevel(at date: Date) -> Double {
        audioManager?.voiceEnvelope.level(at: date) ?? 0
    }

    // MARK: - Listening

    private func observeListeningConditions() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(settingsChanged), name: UserDefaults.didChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(enteredBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(enteringForeground), name: UIApplication.willEnterForegroundNotification, object: nil)

        Task { @MainActor [weak self] in
            _ = await AVAudioApplication.requestRecordPermission()
            await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
            }
            self?.hasPermissions = true
            self?.updateListening()
        }
    }

    @objc private func settingsChanged() {
        DispatchQueue.main.async { [weak self] in self?.updateListening() }
    }

    @objc private func enteredBackground() {
        isInForeground = false
        if isSessionActive {
            // Allow time to close the session, so that it does not stay open and billed.
            var task = UIBackgroundTaskIdentifier.invalid
            let finish = {
                guard task != .invalid else { return }
                UIApplication.shared.endBackgroundTask(task)
                task = .invalid
            }
            task = UIApplication.shared.beginBackgroundTask(expirationHandler: finish)
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: finish)
            endSession()
        }
        updateListening()
    }

    @objc private func enteringForeground() {
        isInForeground = true
        updateListening()
    }

    private func updateListening() {
        let isWakeWordOn = hasPermissions && WakeWordListener.isEnabled
        let problem = isWakeWordOn ? wakeWord.problem : nil
        if wakeWordProblem != problem { wakeWordProblem = problem }

        let isWaiting = isWakeWordOn && problem == nil && isInForeground && !isSessionActive
        let needsMicrophone = isSessionActive || isWaiting
        UIApplication.shared.isIdleTimerDisabled = needsMicrophone
        if needsMicrophone {
            audioManager?.startRecording()
        } else {
            audioManager?.stopRecording()
        }
        if isWaiting {
            wakeWord.start()
        } else {
            wakeWord.stop()
        }
    }
}
