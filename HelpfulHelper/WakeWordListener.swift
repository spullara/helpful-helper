import AVFAudio
import Speech

/// Listens for "Hey Holly" with on-device speech recognition. Use it from the main thread.
final class WakeWordListener {
    static let enabledKey = "wakeWordEnabled"
    static var isEnabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    var onWake: (() -> Void)?

    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!
    private var converter: PCMConverter?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var isListening = false

    /// The reason the wake word cannot work, or nil when it can.
    var problem: String? {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            return "Allow Speech Recognition in iOS Settings to use \u{201C}Hey Holly\u{201D}."
        }
        guard recognizer?.supportsOnDeviceRecognition == true else {
            return "\u{201C}Hey Holly\u{201D} needs on-device English speech recognition."
        }
        return nil
    }

    static func matches(_ transcript: String) -> Bool {
        let words = transcript.lowercased().components(separatedBy: CharacterSet.letters.inverted).filter { !$0.isEmpty }
        return zip(words, words.dropFirst()).contains { greeting, name in
            ["hey", "hay"].contains(greeting) && ["holly", "hollie", "holley", "holli"].contains(name)
        }
    }

    func start() {
        guard !isListening else { return }
        isListening = true
        beginTask()
    }

    func stop() {
        isListening = false
        endTask()
    }

    func append(_ samples: [Int16]) {
        guard let request,
              let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.int16ChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        if let converted = converter?.convert(buffer) {
            request.append(converted)
        }
    }

    private func beginTask() {
        guard isListening, let recognizer else { return }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.contextualStrings = ["Hey Holly"]
        self.request = request
        converter = PCMConverter(from: inputFormat, to: request.nativeAudioFormat)

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.request === request else { return }
                let transcript = result?.bestTranscription.formattedString ?? ""
                if Self.matches(transcript) {
                    print("[WakeWord] Heard the wake word")
                    self.stop()
                    self.onWake?()
                } else if error != nil || result?.isFinal == true {
                    // Recognition ends by itself, for example after long silence.
                    self.endTask()
                    DispatchQueue.main.asyncAfter(deadline: .now() + (error == nil ? 0 : 0.5)) {
                        if self.request == nil { self.beginTask() }
                    }
                } else if transcript.count > 300 {
                    self.endTask()
                    self.beginTask()
                }
            }
        }
    }

    private func endTask() {
        let finishedTask = task
        request?.endAudio()
        request = nil
        task = nil
        converter = nil
        finishedTask?.cancel()
    }
}
