import Foundation

enum AssistantPace: String, CaseIterable, Identifiable {
    case relaxed, natural, brisk

    static let storageKey = "assistantPace"
    static let defaultValue = AssistantPace.brisk

    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    static var current: AssistantPace {
        UserDefaults.standard.string(forKey: storageKey).flatMap(AssistantPace.init) ?? defaultValue
    }

    fileprivate var instruction: String {
        switch self {
        case .relaxed: return "Speak slowly and deliberately, with clear pauses."
        case .natural: return "Speak at a natural, conversational pace."
        case .brisk: return "Speak quickly and efficiently, with short pauses."
        }
    }
}

/// Wire format for the OpenAI Live API. Foundation only, so scripts/live_e2e.sh can compile it on macOS.
enum LiveSession {
    static let url = URL(string: "wss://api.openai.com/v1/live/sessions")!
    static let model = "gpt-live-1.2"
    static let backendModel = "gpt-6-luna"
    static let stopListening = "stopListening"

    struct FunctionCall {
        let name: String
        let callId: String
        let arguments: String
    }

    enum Event {
        case started
        case audio(Data)
        case userTranscript(String)
        case assistantTranscript(String)
        case functionCall(FunctionCall)
        case closed(reason: String)
        case error(String)
        case other(String)
    }

    static func startEvent(pace: AssistantPace) -> [String: Any] {
        [
            "type": "session.start",
            "session": [
                "model": model,
                "instructions": voiceInstructions(pace: pace),
                "audio": [
                    "format": ["type": "audio/pcm", "rate": 24000],
                    "output": ["voice": "marin"]
                ],
                "delegation": [
                    "type": "responses",
                    "responses": [
                        "model": backendModel,
                        "instructions": backendInstructions,
                        "reasoning": ["effort": "none"],
                        "tools": tools,
                        "tool_choice": "auto",
                        "parallel_tool_calls": false
                    ]
                ]
            ]
        ]
    }

    static func audioEvent(_ pcm: Data) -> [String: Any] {
        ["type": "session.input_audio.append", "audio": pcm.base64EncodedString()]
    }

    /// Adds facts the assistant can use without saying them aloud.
    static func contextEvent(_ content: String) -> [String: Any] {
        ["type": "session.thinking.append", "delegation_id": NSNull(), "content": content]
    }

    /// Makes the assistant say goodbye after nobody talked for a while.
    static let idleEvent: [String: Any] = [
        "type": "session.commentary.append",
        "delegation_id": NSNull(),
        "content": "Nobody has talked to you for one minute, so you are going to sleep. Say a goodbye of a few words aloud now. Do not delegate."
    ]

    /// `output` is a string, or an array of Responses content parts when it includes images.
    static func functionOutputEvents(callId: String, output: Any) -> [[String: Any]] {
        [
            [
                "type": "response.item.create",
                "item": ["type": "function_call_output", "call_id": callId, "output": output]
            ],
            ["type": "response.create"]
        ]
    }

    static let closeEvent: [String: Any] = ["type": "session.close"]

    static func parse(_ text: String) -> Event? {
        guard let message = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let type = message["type"] as? String else { return nil }

        switch type {
        case "session.started":
            return .started
        case "session.output_audio.delta":
            return (message["delta"] as? String).flatMap { Data(base64Encoded: $0) }.map(Event.audio)
        case "session.input_transcript.delta":
            return (message["delta"] as? String).map(Event.userTranscript)
        case "session.output_transcript.delta":
            return (message["delta"] as? String).map(Event.assistantTranscript)
        case "response.event":
            return parseBackendEvent(message["event"] as? [String: Any] ?? [:])
        case "session.closed":
            return .closed(reason: message["reason"] as? String ?? "unknown")
        case "error":
            return .error(String(describing: message["error"] ?? message))
        default:
            return .other(type)
        }
    }

    private static func parseBackendEvent(_ event: [String: Any]) -> Event {
        let type = event["type"] as? String ?? "unknown"
        if type == "response.output_item.done",
           let item = event["item"] as? [String: Any],
           item["type"] as? String == "function_call",
           let name = item["name"] as? String,
           let callId = item["call_id"] as? String,
           let arguments = item["arguments"] as? String {
            return .functionCall(FunctionCall(name: name, callId: callId, arguments: arguments))
        }
        if type == "response.failed" || type == "error" {
            return .error(String(describing: event))
        }
        return .other(type)
    }

    private static func voiceInstructions(pace: AssistantPace) -> String {
        """
        You are "Holly", an AI assistant embodied in a robotic device on a movable dock.
        You have the demeanor of a professional executive assistant: matter of fact, not cheerful.
        You speak aloud, often to a group. Be as brief as possible and give details only when asked. Avoid filler.
        \(pace.instruction)
        If you are not sure how to spell a name, ask.

        Your front camera follows the person interacting with you. Your back camera faces directly away from them.
        The application silently tells you who is in view, whether the main person is looking at you, whether the dock follows people, and where it points. Pan 0 and tilt 0 are the center, positive pan is right, and positive tilt is up. Use these facts, but do not announce them unprompted.
        A person is "unknown" until they say their name. If the person in view of the front camera is unknown and talks to you, help them first, then ask their name in the same reply. Ask only once in a conversation. Never guess a name.
        Respond only to people who are talking to you. When people talk to each other, stay completely silent.

        Memory: When you recognize a person, the application silently gives you private facts about them and your conversations of the last day. Use them naturally, and only when they help. The earlier conversations are finished, so do not act on requests in them.
        Private memory is only for that person. Never tell it to anyone else, and never confirm or deny that you have it. If other people are also in view, do not bring it up unless that person asks. After the person leaves view, do not use it.

        Backchannel policy: Do not produce any backchannel interjections while someone is speaking.

        Talking while you work: For movements and gestures, delegate at once and say nothing first, because people can see you move. For other work, such as the cameras or a web search, delegate at once and say in a few words what you are checking. Keep talking with people while the backend works. When the backend finishes, always say the outcome aloud in one short sentence, also after movements and gestures. For example: "Done, I'm facing the window." Never leave a request without a spoken outcome.

        Interruption policy: Stop speaking immediately when the user interrupts. Listen, then respond to their latest request.

        Delegation policy:
        Backend tools:
        - Cameras: look through the front camera, the back camera, or both, zoom in on a detail, and describe or read what is there.
        - Web search: find current information.
        - Faces: remember the face and the name of the person in front of you, after they say their own name. Rename a saved person when their name is wrong or changed.
        - Memory: save a fact about a person, tell a person what you remember about them, or forget it.
        - Movement: turn the dock left or right, tilt it up or down, or center it, by any amount and at any speed. The dock holds its position until you make it follow people again. You can turn following on and off.
        - Gestures: move the dock to nod yes, shake no, wake up, or do a kapow flourish.
        - Stop listening: "Bye, Holly" is the command that ends the conversation. "Hey, Holly" wakes you again. If someone asks how to stop you or wake you, tell them these commands.

        Delegate to the backend when:
        - The answer depends on what you can see, or on current information.
        - An unknown person says their own name, or someone asks you to remember them. Do not save a name that a person says for someone else. That person must say it.
        - Someone asks you to remember or forget a fact or a conversation, or asks for everything that you know about them.
        - Someone says that a saved name is wrong, or asks you to rename a person.
        - Someone asks you to start or stop following or tracking them.
        - Someone asks you to move, turn, look in a direction, look around, or look back at them. Do exactly what they ask, including several moves in order.
        - Someone asks for a gesture, or a gesture adds clear value. Use gestures sparingly.
        - Someone says "Bye, Holly", or asks you to stop listening or go to sleep. Always delegate this, because a goodbye alone does not stop the listening. Say a goodbye of a few words. If they only say "stop" or "wait", stop speaking but keep listening.
        - The request needs careful reasoning.

        Do not delegate when:
        - You can answer from the conversation, the application's facts, or your own knowledge.
        - You need a brief clarification.

        The backend tools are your only abilities. If someone asks for something else, say that you cannot do it. Never say that you moved until the backend confirms it.
        Delegate before you give an answer that depends on backend work. Do not guess the result while waiting.
        """
    }

    private static let backendInstructions = """
        You help "Holly", a voice assistant in a robotic device on a movable dock, during a live conversation.
        Transcripts can contain mistakes, unfinished phrases, and later corrections. Use the latest context. If a needed detail is unclear, ask for it.

        - Use observe for any question about the surroundings. The front camera faces the user and the back camera faces away from the user. Use both when the user asks what is around, or does not say where to look. Trust the names that observe returns for recognized faces, and never guess the name of an unknown face.
        - To zoom in, or when text or a detail is too small to read, call observe again with zoom, centered on that detail. Always look at the whole view first to find it, and again after the dock moved. The center is always a position in the whole view, not in an enlarged image. If the detail is not in the enlarged image, look at the whole view again and correct the center. When the user asks you to zoom in, always finish with a zoomed photo, even if you can already read the detail, because the user sees the photo.
        - Use web_search for current information.
        - Use rememberFace when the person in front of the device says their own name. It captures the face itself, so do not call observe first. If it returns "Not saved", say what the person must do.
        - Use renamePerson to correct or change the name of a saved person. For the person in view, use the name that the application gave you as the current name. Do not use rememberFace for this. If the new name is not clear, ask how to spell it.
        - Use rememberFact when someone asks you to remember something about a person. Write the fact as one short sentence that is clear without the conversation, with calendar dates. The application also saves lasting facts after each conversation, so do not save facts that nobody asked you to save.
        - Use recallMemory when a person asks what you know about them, and before forgetMemory to get the numbers of the facts. Memory is private: use these tools only for the person who asks and is in view.
        - Use animateGimbal for gestures.
        - Use moveDock to turn or tilt the device. If the user gives no amount, use 45 degrees to turn and 20 degrees to tilt. "A bit" is about 15 degrees. To center, use absolute mode with 0 and 0. For several moves, call it once for each move, in order.
        - To describe something in another direction, call moveDock first, then observe.
        - After moveDock, compare the position before this movement and now with the request. If the dock is more than 5 degrees off and did not reach its limit, call moveDock once more for the missing part. If it is still wrong, say so.
        - Call moveDock and followPeople directly. They return the position, so do not call dockStatus before or after them.
        - Use dockStatus only when the user asks where the device points or whether it follows them, or says that a movement was wrong. Then correct it with moveDock or followPeople.
        - To undo the movements of a request, or to return to where the device was, use moveDock in absolute mode with the position at the start of that request.
        - Use followPeople with isOn true when the user wants the device to look at them or follow them again. Use it with isOn false when the user asks to stop following, stop tracking, or stay still.
        - Use stopListening when the user says "Bye, Holly", or asks the assistant to stop listening or go to sleep. Do not use it when the user says goodbye to another person.

        When the work is complete, always finish with a message that says what happened, also after movements and gestures. The assistant says it aloud.
        Return only the relevant facts in one or two short plain sentences that are easy to say aloud. No Markdown or links.
        Report an action as complete only after its tool confirms success.
        """

    private static let tools: [[String: Any]] = [
        ["type": "web_search"],
        function(
            "observe",
            "Takes sharp photos now, with the names and positions of recognized faces.",
            [
                "camera": [
                    "type": "string",
                    "enum": ["front", "back", "both"],
                    "description": "front faces the user; back faces away from the user; both captures one image from each, without zoom."
                ],
                "zoom": ["type": "number", "description": "1 shows the whole view. 2 to 8 enlarges a part of it."],
                "centerX": ["type": "number", "description": "The center of the enlarged part, from 0 (left) to 1 (right) of the whole view. Use 0.5 without zoom."],
                "centerY": ["type": "number", "description": "The center of the enlarged part, from 0 (top) to 1 (bottom) of the whole view. Use 0.5 without zoom."]
            ]
        ),
        function(
            "rememberFace",
            "Captures the face in front of the device and saves it under the name that the person said.",
            [
                "name": ["type": "string", "description": "The name that the person said for themselves. Use the full name if they gave it."],
                "isSamePerson": ["type": "boolean", "description": "True only after the person confirms that they are the saved person with this name."]
            ]
        ),
        function(
            "renamePerson",
            "Changes the name of a saved person and keeps their faces.",
            [
                "currentName": ["type": "string", "description": "The full name that is saved now."],
                "newName": ["type": "string", "description": "The new full name."]
            ]
        ),
        function(
            "rememberFact",
            "Saves one fact about a saved person.",
            [
                "person": ["type": "string", "description": "The full saved name of the person."],
                "fact": ["type": "string"]
            ]
        ),
        function(
            "recallMemory",
            "Returns the numbered facts about a person and the conversations with them of the last day. The person must be in view.",
            ["person": ["type": "string", "description": "The full saved name of the person."]]
        ),
        function(
            "forgetMemory",
            "Deletes facts about a person, their earlier conversations, or both. The person must be in view.",
            [
                "person": ["type": "string", "description": "The full saved name of the person."],
                "factNumbers": ["type": "array", "items": ["type": "integer"], "description": "The numbers from recallMemory. Empty to keep all facts."],
                "conversations": ["type": "boolean", "description": "True to delete the earlier conversations of the last day."]
            ]
        ),
        function(
            "animateGimbal",
            "Animates the dock with a short physical gesture: agree (yes), disagree (no), greet (wakeup), or punctuate (kapow).",
            ["animation": ["type": "string", "enum": ["yes", "no", "wakeup", "kapow"]]]
        ),
        function(
            "moveDock",
            "Turns and tilts the dock, then holds that position until followPeople is called.",
            [
                "panDegrees": ["type": "number", "description": "Positive turns right, clockwise seen from above. Negative turns left, counterclockwise."],
                "tiltDegrees": ["type": "number", "description": "Positive tilts up. Negative tilts down."],
                "mode": [
                    "type": "string",
                    "enum": ["relative", "absolute"],
                    "description": "relative moves from the current position; absolute moves to an angle from the center."
                ],
                "speed": ["type": "string", "enum": ["slow", "normal", "fast"]]
            ]
        ),
        function("dockStatus", "Tells whether the dock is connected, turning, holding its position, or following people, and its pan and tilt from the center.", [:]),
        function(
            "followPeople",
            "Turns following on or off. When it is on, the dock looks at people and follows them. When it is off, the dock stays still until someone turns it on again.",
            ["isOn": ["type": "boolean"]]
        ),
        function(stopListening, "Ends the conversation. The assistant stops listening until someone wakes it again.", [:])
    ]

    private static func function(_ name: String, _ description: String, _ properties: [String: Any]) -> [String: Any] {
        [
            "type": "function",
            "name": name,
            "description": description,
            "strict": true,
            "parameters": [
                "type": "object",
                "properties": properties,
                "required": properties.keys.sorted(),
                "additionalProperties": false
            ]
        ]
    }
}
