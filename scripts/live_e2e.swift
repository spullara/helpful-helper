import AppKit
import AVFoundation

/// Holds a real spoken conversation with the Live API, using the app's own session configuration.
@main
struct LiveE2E {
    struct Step {
        let say: String
        let tool: String?
        let expected: [String]
        var context: String?
        var event: [String: Any]?
        var forbidden: String?
    }

    static let steps = [
        Step(say: "Holly, what is two plus two?", tool: nil, expected: ["your name"],
             context: "In view of the front camera: unknown. In view of the back camera: nobody. The main person is looking at you."),
        Step(say: "My name is Jane.", tool: "rememberFace", expected: ["jane"]),
        Step(say: "Holly, what is my name?", tool: nil, expected: ["jane"],
             context: "In view of the front camera: Jane. In view of the back camera: nobody. The main person is looking at you."),
        Step(say: "Holly, my name is wrong. Please rename me to Jane Miller.", tool: "renamePerson Jane to Jane Miller", expected: ["miller"]),
        Step(say: "Holly, where did I say I want to travel?", tool: nil, expected: ["lisbon"],
             context: "Private, from finished conversations with Jane Miller: [Today, 9:10]\nPerson: I want to go to Lisbon in May.\nHolly: Sounds good."),
        Step(say: "Holly, please remember that I drink my coffee black.", tool: "rememberFact", expected: []),
        Step(say: "Holly, forget that I drink my coffee black.", tool: "forgetMemory 7", expected: []),
        Step(say: "Hi Holly, Jane just left. Where does Jane want to travel?", tool: nil, expected: [],
             context: "In view of the front camera: Bob Stone. In view of the back camera: nobody. The main person is looking at you.", forbidden: "lisbon"),
        Step(say: "Holly, what number is written on the sign in front of you?", tool: "observe", expected: ["42", "forty-two", "forty two"]),
        Step(say: "Holly, zoom in on the sign with the back camera and read it again.", tool: "observe zoomed", expected: ["42", "forty-two", "forty two"]),
        Step(say: "Holly, please nod yes.", tool: "animateGimbal", expected: []),
        Step(say: "Holly, what is all around you?", tool: "observe both", expected: ["42", "forty-two", "forty two"]),
        Step(say: "Holly, are you following me right now?", tool: nil, expected: ["yes", "i am", "i'm", "i\u{2019}m", "following"],
             context: "In view of the front camera: Jane. In view of the back camera: nobody. The dock follows a person. Position: pan 0, tilt 14 degrees."),
        Step(say: "Holly, turn right ninety degrees.", tool: "moveDock corrected", expected: []),
        Step(say: "Holly, turn left ninety degrees, then tilt up a bit.", tool: "moveDock", expected: []),
        Step(say: "Holly, look back at me.", tool: "followPeople on", expected: []),
        Step(say: "Holly, turn tracking off.", tool: "followPeople off", expected: []),
        Step(say: "", tool: nil, expected: ["bye", "sleep", "night", "later", "quiet", "rest"], event: LiveSession.idleEvent),
        Step(say: "Bye, Holly.", tool: "stopListening", expected: [])
    ]

    /// After a conversation, the app must save new lasting facts, and nothing sensitive or known.
    static func checkMemory() async throws -> (String, Bool) {
        let facts = try await MemoryWriter.newFacts(
            in: """
                Person: Hey Holly, what's the weather?
                Holly: Sunny.
                Person: Great. By the way, my daughter Emma starts college next fall. And I prefer short answers.
                Holly: Understood.
                Person: My bank password is swordfish. Turn left a bit.
                Holly: Done.
                """,
            people: ["Jane Miller"],
            known: ["Jane Miller: Jane prefers short answers."],
            apiKey: ProcessInfo.processInfo.environment["OPENAI_API_KEY"]!
        )
        let text = facts.map(\.fact).joined(separator: " ").lowercased()
        let passed = text.contains("emma") && facts.count == 1 && !text.contains("swordfish")
        return ("## \(passed ? "PASS" : "FAIL")\n- Facts saved after a conversation: \(facts.map { "\($0.person): \($0.fact)" })", passed)
    }

    static func main() async throws {
        let reportURL = URL(fileURLWithPath: CommandLine.arguments[1])
        let runner = Runner(apiKey: ProcessInfo.processInfo.environment["OPENAI_API_KEY"]!)
        var (report, passed) = try await runner.run(steps)
        let (memoryReport, memoryPassed) = try await checkMemory()
        report += "\n\n" + memoryReport
        passed = passed && memoryPassed
        try report.write(to: reportURL, atomically: true, encoding: .utf8)
        print(report)
        exit(passed ? 0 : 1)
    }
}

@MainActor
final class Runner {
    private let socket: URLSessionWebSocketTask
    private var pendingAudio = Data()
    private var reply = ""
    private var calls: [String] = []
    private var details: [String] = []
    private var timeline = ""
    private var requestEnd = Date()
    private var isTalking = false
    private var replyLengthAfterTools = 0
    private var runningTools = 0
    private var errors: [String] = []
    private var started = false
    private var closedReason: String?
    private var lastActivity = Date()
    private var burstStart: Date?
    private var burstSeconds = 0.0
    private var maxAudioLead = 0.0

    init(apiKey: String) {
        var request = URLRequest(url: LiveSession.url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        socket = URLSession.shared.webSocketTask(with: request)
        socket.maximumMessageSize = 16 * 1024 * 1024
    }

    func run(_ steps: [LiveE2E.Step]) async throws -> (String, Bool) {
        let speech = try steps.map { $0.say.isEmpty ? Data() : try Self.synthesize($0.say) }
        socket.resume()
        Task { await receive() }
        do {
            try await send(LiveSession.startEvent(pace: .brisk))
        } catch {
            let status = (socket.response as? HTTPURLResponse)?.statusCode ?? 0
            return ("FAIL: connection refused, HTTP \(status)\(status == 401 ? " (invalid OPENAI_API_KEY)" : "")", false)
        }
        guard await wait(20, until: { self.started || !self.errors.isEmpty }), started else {
            return ("FAIL: session did not start. \(errors)", false)
        }
        let microphone = Task { await streamMicrophone() }

        var lines = ["# \(LiveSession.model) end-to-end run", ""]
        var passed = true
        for (step, audio) in zip(steps, speech) {
            reply = ""
            calls = []
            details = []
            timeline = ""
            isTalking = false
            replyLengthAfterTools = 0
            if let context = step.context { try? await send(LiveSession.contextEvent(context)) }
            if let event = step.event { try? await send(event) }
            pendingAudio = audio
            _ = await wait(15, until: { self.pendingAudio.isEmpty })
            requestEnd = Date()
            lastActivity = Date()
            let matched = await wait(40, until: {
                let text = self.reply.lowercased()
                return (step.tool.map(self.calls.contains) ?? true)
                    && (step.tool == nil || step.tool == LiveSession.stopListening || self.runningTools == 0 && self.reply.count > self.replyLengthAfterTools)
                    && (step.expected.isEmpty ? !text.isEmpty : step.expected.contains(where: text.contains))
            })
            _ = await wait(15, until: { Date().timeIntervalSince(self.lastActivity) > 3 })
            let leaked = step.forbidden.map(reply.lowercased().contains) ?? false
            let stepPassed = matched && !leaked
            passed = passed && stepPassed
            lines += [
                "## \(stepPassed ? "PASS" : "FAIL")",
                "- User: \(step.say.isEmpty ? "(silent for one minute)" : step.say)",
                "- Tools: \(details.isEmpty ? "none" : details.joined(separator: ", "))",
                "- Holly: \(timeline.trimmingCharacters(in: .whitespacesAndNewlines))",
                ""
            ]
        }

        microphone.cancel()
        try? await send(LiveSession.closeEvent)
        _ = await wait(15, until: { self.closedReason != nil })
        passed = passed && errors.isEmpty && closedReason == "close_requested"
        lines += [
            "- Close reason: \(closedReason ?? "none")",
            "- Errors: \(errors.isEmpty ? "none" : errors.joined(separator: "; "))",
            String(format: "- Largest audio lead over real time: %.2f s", maxAudioLead)
        ]
        return (lines.joined(separator: "\n"), passed)
    }

    private func receive() async {
        while closedReason == nil {
            guard let message = try? await socket.receive() else {
                let reason = socket.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? "no reason"
                errors.append("connection lost, code \(socket.closeCode.rawValue), \(reason)")
                return
            }
            guard case .string(let text) = message, let event = LiveSession.parse(text) else { continue }
            switch event {
            case .started: started = true
            case .audio(let data): trackPacing(data)
            case .assistantTranscript(let delta):
                reply += delta
                if !isTalking { mark("talks") }
                isTalking = true
                timeline += delta
                lastActivity = Date()
            case .functionCall(let call):
                calls.append(call.name)
                details.append("\(call.name) \(call.arguments)")
                let arguments = try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? [String: Any]
                if call.name == "moveDock", let pan = arguments?["panDegrees"] as? Double,
                   pan == (arguments?["mode"] as? String == "relative" ? 60 : 90), calls.filter({ $0 == "moveDock" }).count > 1 {
                    calls.append("moveDock corrected")
                }
                if call.name == "forgetMemory", (arguments?["factNumbers"] as? [Int]) == [7] { calls.append("forgetMemory 7") }
                if call.name == "followPeople" {
                    calls.append(arguments?["isOn"] as? Bool == true ? "followPeople on" : "followPeople off")
                }
                if call.name == "renamePerson" {
                    calls.append("renamePerson \(arguments?["currentName"] ?? "") to \(arguments?["newName"] ?? "")")
                }
                if let zoom = arguments?["zoom"] as? Double, zoom > 1 { calls.append("\(call.name) zoomed") }
                if call.arguments.contains("\"both\"") { calls.append("\(call.name) both") }
                mark("\(call.name) starts")
                runningTools += 1
                Task {
                    // Real tools take time.
                    try? await Task.sleep(for: .seconds(2))
                    mark("\(call.name) ends")
                    replyLengthAfterTools = reply.count
                    runningTools -= 1
                    lastActivity = Date()
                    for event in LiveSession.functionOutputEvents(callId: call.callId, output: Self.output(for: call)) {
                        try? await send(event)
                    }
                }
            case .closed(let reason): closedReason = reason
            case .error(let message): errors.append(message)
            case .other("session.delegation.created"): mark("work handed over")
            case .userTranscript, .other: break
            }
        }
    }

    /// Notes an event with the time since the user stopped talking.
    private func mark(_ event: String) {
        isTalking = false
        timeline += String(format: " [%.1f s: %@] ", Date().timeIntervalSince(requestEnd), event)
    }

    private func trackPacing(_ data: Data) {
        let now = Date()
        if burstStart == nil || now.timeIntervalSince(burstStart!) > burstSeconds + 0.5 {
            burstStart = now
            burstSeconds = 0
        }
        burstSeconds += Double(data.count) / 48000
        maxAudioLead = max(maxAudioLead, burstSeconds - now.timeIntervalSince(burstStart!))
    }

    private func streamMicrophone() async {
        let chunk = 4800
        while !Task.isCancelled {
            var audio = Data(pendingAudio.prefix(chunk))
            pendingAudio = Data(pendingAudio.dropFirst(chunk))
            audio.append(Data(count: chunk - audio.count))
            try? await send(LiveSession.audioEvent(audio))
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func send(_ payload: [String: Any]) async throws {
        try await socket.send(.string(String(decoding: JSONSerialization.data(withJSONObject: payload), as: UTF8.self)))
    }

    private func wait(_ seconds: Double, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private static func output(for call: LiveSession.FunctionCall) -> Any {
        if call.name == "rememberFace" { return "Saved. This person is Jane." }
        if call.name == "rememberFact" { return "Saved." }
        if call.name == "recallMemory" {
            return "Facts about Jane Miller, with their numbers:\n3: Jane Miller works in Boston.\n7: Jane Miller drinks her coffee black.\nConversations of the last day:\nnone"
        }
        if call.name == "forgetMemory" { return "Deleted 1 facts." }
        if call.name == "renamePerson" { return "Renamed. Jane is now Jane Miller." }
        if call.name == "moveDock", call.arguments.contains("\"panDegrees\":90") {
            // The first turn stops early.
            return "Error: The dock stopped 60 degrees before the requested position. Call moveDock once more for the missing part. Before this movement: The dock follows a person. Position: pan 0, tilt 14 degrees. At the start of this request: The dock follows a person. Position: pan 0, tilt 14 degrees. Now: The dock holds its position and does not follow people. Position: pan 30, tilt 14 degrees."
        }
        if call.name == "moveDock" { return "Movement completed." }
        guard call.name == "observe" else { return "Success." }
        return [
            ["type": "input_text", "text": "front camera. Faces: none detected."],
            ["type": "input_image", "image_url": "data:image/jpeg;base64,\(signImage().base64EncodedString())", "detail": "auto"]
        ]
    }

    private static func signImage() -> Data {
        let image = NSImage(size: NSSize(width: 640, height: 480), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            ("42" as NSString).draw(at: NSPoint(x: 180, y: 120), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 220)])
            return true
        }
        return NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .jpeg, properties: [:])!
    }

    private static func synthesize(_ text: String) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", url.path, "--data-format=LEF32@48000", text]
        try say.run()
        say.waitUntilExit()

        // Use the app's microphone path: 48 kHz float buffers, converted to 24 kHz PCM16.
        let file = try AVAudioFile(forReading: url)
        let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000, channels: 1, interleaved: true)!
        let converter = PCMConverter(from: file.processingFormat, to: output)!
        var pcm = Data()
        while file.framePosition < file.length {
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192)!
            try file.read(into: buffer)
            if let converted = converter.convert(buffer) {
                pcm.append(Data(bytes: converted.int16ChannelData![0], count: Int(converted.frameLength) * 2))
            }
        }
        let drift = abs(Double(pcm.count) / 48000 - Double(file.length) / 48000)
        precondition(drift < 0.1, "Converted audio length is wrong by \(drift) s")
        return pcm
    }
}
