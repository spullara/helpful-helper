//
//  AudioManager.swift
//  audioexperiments
//
//  Created by Sam Pullara on 10/29/24.
//

import AVFAudio

enum AudioManagerError: LocalizedError {
    case hardwareUnavailable
    case playerFailed(String)

    var errorDescription: String? {
        switch self {
        case .hardwareUnavailable: return "Audio hardware is not available"
        case .playerFailed(let reason): return "Player did not start: \(reason)"
        }
    }
}

class AudioManager {
    private let engine: AVAudioEngine
    private let playerNode: AVAudioPlayerNode
    private let mixerNode: AVAudioMixerNode
    private let converterNode: AVAudioMixerNode
    private let inputNode: AVAudioInputNode
    
    // Processing format: 24kHz, mono, Int16
    private let processingFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 24000,
        channels: 1,
        interleaved: true)!
    
    private var playbackConverter: PCMConverter?
    /// When the scheduled voice audio runs out.
    private(set) var playbackEnd: Date?
    private(set) var voiceEnvelope = VoiceEnvelope()
    private let playbackBuffer: TimeInterval = 0.25
    private var wantsRecording = false
    private var isRecording = false
    private var isConnected = false
    
    // Activity logging
    @Published var activityLog: [(timestamp: Date, message: String)] = []
    
    // Callback for processing recorded audio
    typealias AudioProcessingCallback = ([Int16]) -> Void
    private let processingCallback: AudioProcessingCallback
    
    init(processingCallback: @escaping AudioProcessingCallback) {
        self.processingCallback = processingCallback
        
        // Initialize audio engine and nodes
        engine = AVAudioEngine()
        playerNode = AVAudioPlayerNode()
        mixerNode = AVAudioMixerNode()
        converterNode = AVAudioMixerNode()
        inputNode = engine.inputNode
        
        // Add nodes to engine
        engine.attach(playerNode)
        engine.attach(mixerNode)
        engine.attach(converterNode)
        
        // Set volume for format conversion nodes
        mixerNode.volume = 0.7
        converterNode.volume = 1.0
        
        // Set up the audio session
        setupAudioSession()
        
        // Register for route change notifications
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleConfigurationChange),
            name: .AVAudioEngineConfigurationChange,
            object: engine
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification,
            object: nil
        )
        
        try? connectNodes()
        
        logActivity("Audio Manager initialized")
    }
    
    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord,
                                  mode: .voiceChat,
                                  options: [.defaultToSpeaker, .allowBluetoothA2DP, .allowBluetooth, .allowAirPlay, .mixWithOthers])
            try session.setPreferredSampleRate(24000)
            try session.setPreferredInputNumberOfChannels(1)
            try session.setPreferredIOBufferDuration(0.005) // 5ms buffer for lower latency
            
            // Enable AGC and echo cancellation
            try session.setMode(.voiceChat)
        
            try session.setActive(true)
            
            logActivity("Audio Session Configuration:")
            logActivity("Sample Rate: \(session.sampleRate)")
            logActivity("IO Buffer Duration: \(session.ioBufferDuration)")
            logActivity("Input Channels: \(session.inputNumberOfChannels)")
            logActivity("Output Channels: \(session.outputNumberOfChannels)")
            logActivity("Mode: \(session.mode.rawValue)")
            
            // Log current audio route
            updateRouteInfo()
            
        } catch {
            logActivity("Failed to set up audio session: \(error.localizedDescription)")
        }
    }
    
    private func connectNodes() throws {
        print("Connecting nodes...")
        isConnected = false

        // Get the hardware formats
        let hardwareInputFormat = inputNode.inputFormat(forBus: 0)
        let hardwareOutputFormat = engine.outputNode.outputFormat(forBus: 0)

        guard hardwareInputFormat.channelCount > 0, hardwareInputFormat.sampleRate > 0,
              hardwareOutputFormat.channelCount > 0, hardwareOutputFormat.sampleRate > 0 else {
            print("Audio hardware is not available yet.")
            return
        }

        // Disconnect any existing connections
        engine.disconnectNodeInput(mixerNode)
        engine.disconnectNodeInput(converterNode)
        engine.disconnectNodeInput(engine.mainMixerNode)
        
        // Enable voice processing
        try? inputNode.setVoiceProcessingEnabled(true)
        try? engine.outputNode.setVoiceProcessingEnabled(true)

        logActivity("Hardware Input Format: \(formatDescription(hardwareInputFormat))")
        logActivity("Hardware Output Format: \(formatDescription(hardwareOutputFormat))")
        logActivity("Processing Format: \(formatDescription(processingFormat))")
        
        // RECORDING PATH:
        engine.connect(inputNode, to: converterNode, format: hardwareInputFormat)

        // PLAYBACK PATH:
        engine.connect(playerNode, to: mixerNode, format: hardwareInputFormat)

        // FINAL OUTPUT:
        engine.connect(mixerNode, to: engine.mainMixerNode, format: hardwareOutputFormat)

        engine.prepare()

        logActivity("Audio nodes connected")
        isConnected = true
    }
    
    func startRecording() {
        wantsRecording = true
        guard !isRecording else { return }
        // Connecting fails until the user allows the microphone.
        if !isConnected { try? connectNodes() }
        do {
            try beginRecording()
        } catch {
            logActivity("Failed to start recording: \(error.localizedDescription)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.wantsRecording else { return }
                self.startRecording()
            }
        }
    }

    private func beginRecording() throws {
        guard isConnected else { throw AudioManagerError.hardwareUnavailable }

        logActivity("Starting recording...")
        
        let hardwareInputFormat = inputNode.inputFormat(forBus: 0)
        if (hardwareInputFormat.channelCount < 1) {
            print("Error: Input format must have at least one channel.")
            return
        }
        
        guard let converter = PCMConverter(from: hardwareInputFormat, to: processingFormat) else { return }
        converterNode.installTap(onBus: 0, bufferSize: 8192, format: hardwareInputFormat) { [weak self] buffer, _ in
            guard let self, let convertedBuffer = converter.convert(buffer) else { return }
            guard let int16ChannelData = convertedBuffer.int16ChannelData else { return }
            let numFrames = Int(convertedBuffer.frameLength)
            let samples = Array(UnsafeBufferPointer(start: int16ChannelData[0], count: numFrames))
            self.processingCallback(samples)
        }
        
        do {
            try engine.start()
        } catch {
            converterNode.removeTap(onBus: 0)
            throw error
        }
        if let reason = PlayerNodeStarter.start(playerNode) {
            converterNode.removeTap(onBus: 0)
            engine.stop()
            isConnected = false
            throw AudioManagerError.playerFailed(reason)
        }
        isRecording = true
        logActivity("Recording started")
    }
    
    func stopRecording() {
        wantsRecording = false
        endRecording()
    }

    private func endRecording() {
        guard isRecording else { return }
        
        logActivity("Stopping recording...")
        converterNode.removeTap(onBus: 0)
        engine.stop()
        isRecording = false
        playbackEnd = nil
        logActivity("Recording stopped")
    }
    
    func play(samples: [Int16]) throws {
        guard isConnected else { return }
        let hardwareOutputFormat = engine.outputNode.outputFormat(forBus: 0)
        if playbackConverter?.outputFormat != hardwareOutputFormat {
            playbackConverter = PCMConverter(from: processingFormat, to: hardwareOutputFormat)
        }
        
        // Start behind a short silence, so that late network audio does not make a gap.
        let now = Date()
        let isEmpty = playbackEnd.map { $0 <= now } ?? true
        let silence = isEmpty ? Int(playbackBuffer * processingFormat.sampleRate) : 0
        let samples = [Int16](repeating: 0, count: silence) + samples

        guard let buffer = createBuffer(from: samples) else {
            logActivity("Failed to create buffer from samples")
            return
        }
        
        guard let convertedBuffer = playbackConverter?.convert(buffer) else { return }
        playerNode.scheduleBuffer(convertedBuffer)
        let start = max(now, playbackEnd ?? now)
        voiceEnvelope.add(samples, sampleRate: processingFormat.sampleRate, startingAt: start)
        playbackEnd = start.addingTimeInterval(Double(samples.count) / processingFormat.sampleRate)
    }
    
    private func createBuffer(from samples: [Int16]) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: processingFormat, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return nil
        }
        
        buffer.frameLength = buffer.frameCapacity
        
        let channelData = buffer.int16ChannelData!
        samples.withUnsafeBufferPointer { samplesPtr in
            channelData[0].initialize(from: samplesPtr.baseAddress!, count: samples.count)
        }
        
        return buffer
    }

    @objc private func handleRouteChange(notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else {
            return
        }
        
        logActivity("Audio route changed: \(routeChangeReason(reason))")
        
        // Log new route
        DispatchQueue.main.async { [weak self] in
            self?.updateRouteInfo()
        }
        
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .categoryChange, .override:
            DispatchQueue.main.async { [weak self] in self?.reconnect() }
        default:
            break
        }
    }
    
    private func updateRouteInfo() {
        let session = AVAudioSession.sharedInstance()
        let currentRoute = session.currentRoute
        var routeDescription = "Current audio route:"
        
        for port in currentRoute.inputs {
            routeDescription += "\nInput: \(port.portName) (Port Type: \(port.portType.rawValue))"
        }
        for port in currentRoute.outputs {
            routeDescription += "\nOutput: \(port.portName) (Port Type: \(port.portType.rawValue))"
        }
        
        logActivity(routeDescription)
        
    }
    
    @objc private func handleConfigurationChange(notification: Notification) {
        DispatchQueue.main.async { [weak self] in self?.reconnect() }
    }

    @objc private func handleInterruption(notification: Notification) {
        guard let value = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: value) == .ended else { return }
        DispatchQueue.main.async { [weak self] in
            try? AVAudioSession.sharedInstance().setActive(true)
            self?.reconnect()
        }
    }

    private func reconnect() {
        if isRecording && engine.isRunning { return }
        restart()
    }

    private func restart() {
        endRecording()
        // The next start connects the nodes with the current hardware format.
        isConnected = false
        if wantsRecording { startRecording() }
    }
    
    private func logActivity(_ message: String) {
        let logEntry = (timestamp: Date(), message: message)
        activityLog.insert(logEntry, at: 0)
        print(message)
    }
    
    private func formatDescription(_ format: AVAudioFormat) -> String {
        return "[\(format.sampleRate)Hz, \(format.channelCount)ch, \(format.commonFormat.description)]"
    }
    
    private func routeChangeReason(_ reason: AVAudioSession.RouteChangeReason) -> String {
        switch reason {
        case .unknown: return "Unknown"
        case .newDeviceAvailable: return "New Device Available"
        case .oldDeviceUnavailable: return "Old Device Unavailable"
        case .categoryChange: return "Category Change"
        case .override: return "Override"
        case .wakeFromSleep: return "Wake From Sleep"
        case .noSuitableRouteForCategory: return "No Suitable Route"
        case .routeConfigurationChange: return "Configuration Change"
        @unknown default: return "Unknown"
        }
    }

    func clearPlaybackBuffers() {
        playbackEnd = nil
        voiceEnvelope.clear()
        playerNode.stop()
        playerNode.reset()
        guard isRecording, engine.isRunning else { return }
        if let reason = PlayerNodeStarter.start(playerNode) {
            logActivity("Playback failed to restart: \(reason)")
            restart()
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        logActivity("Audio Manager deinitialized")
    }
}

// Extension to provide description for common formats
extension AVAudioCommonFormat {
    var description: String {
        switch self {
        case .pcmFormatFloat32: return "Float32"
        case .pcmFormatFloat64: return "Float64"
        case .pcmFormatInt16: return "Int16"
        case .pcmFormatInt32: return "Int32"
        case .otherFormat: return "Unknown"
        @unknown default: return "Unknown"
        }
    }
}
