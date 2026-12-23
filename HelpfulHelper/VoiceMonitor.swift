import Foundation

/// Logs voice problems during a session. Use it on the main thread.
final class VoiceMonitor {
    private let sampleRate = 24000.0
    private var windowStart = Date()
    private var playbackEnd: Date?
    private var gaps: [TimeInterval] = []
    private var longestVoiceDelay: TimeInterval = 0
    private var longestMicrophoneDelay: TimeInterval = 0
    private var mutedSpeech: TimeInterval = 0
    private var sentSpeech: TimeInterval = 0
    private var lastUserSpeech: Date?

    func start() {
        playbackEnd = nil
        lastUserSpeech = nil
        resetWindow()
    }

    func userSpoke() {
        lastUserSpeech = Date()
    }

    func voiceArrived(at arrival: Date, samples: Int) {
        let now = Date()
        longestVoiceDelay = max(longestVoiceDelay, now.timeIntervalSince(arrival))
        if let playbackEnd {
            let gap = now.timeIntervalSince(playbackEnd)
            // A longer gap is a pause between replies.
            if gap > 0.02 && gap < 1 { gaps.append(gap) }
        }
        if let lastUserSpeech {
            print("[Voice] Reply started \(seconds(now.timeIntervalSince(lastUserSpeech))) after the last user words")
            self.lastUserSpeech = nil
        }
        playbackEnd = max(now, playbackEnd ?? now).addingTimeInterval(Double(samples) / sampleRate)
    }

    func microphoneArrived(at arrival: Date, samples: [Int16], isMuted: Bool) {
        longestMicrophoneDelay = max(longestMicrophoneDelay, Date().timeIntervalSince(arrival))
        let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        if (energy / Double(max(1, samples.count))).squareRoot() > 500 {
            let duration = Double(samples.count) / sampleRate
            if isMuted { mutedSpeech += duration } else { sentSpeech += duration }
        }
        if Date().timeIntervalSince(windowStart) >= 5 { report() }
    }

    private func report() {
        print("[Voice] \(Date()): gaps \(gaps.count), longest \(seconds(gaps.max() ?? 0)); main thread delay: voice \(seconds(longestVoiceDelay)), microphone \(seconds(longestMicrophoneDelay)); loud sound: sent \(seconds(sentSpeech)), muted \(seconds(mutedSpeech)); phone heat \(ProcessInfo.processInfo.thermalState.rawValue) of 3")
        resetWindow()
    }

    private func resetWindow() {
        windowStart = Date()
        gaps = []
        longestVoiceDelay = 0
        longestMicrophoneDelay = 0
        mutedSpeech = 0
        sentSpeech = 0
    }

    private func seconds(_ value: TimeInterval) -> String {
        String(format: "%.2fs", value)
    }
}
