import Foundation

struct Message: Codable, Sendable {
    let role: String
    let content: String
    let toolCalls: [ToolCall]?
    let toolCallID: String?

    enum CodingKeys: String, CodingKey {
        case role
        case content
        case toolCalls = "tool_calls"
        case toolCallID = "tool_call_id"
    }

    init(
        role: String,
        content: String,
        toolCalls: [ToolCall]? = nil,
        toolCallID: String? = nil
    ) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
    }
}

struct ToolCall: Codable, Sendable {
    let id: String?
    let type: String?
    let function: ToolFunctionCall

    init(
        id: String? = nil,
        type: String? = "function",
        function: ToolFunctionCall
    ) {
        self.id = id
        self.type = type
        self.function = function
    }
}

struct ToolFunctionCall: Codable, Sendable {
    let index: Int?
    let name: String
    let arguments: [String: JSONValue]
}

struct ToolDefinition: Codable, Sendable {
    let type: String
    let function: ToolFunctionDefinition
}

struct ToolFunctionDefinition: Codable, Sendable {
    let name: String
    let description: String
    let parameters: ToolParameters
}

struct ToolParameters: Codable, Sendable {
    let type: String
    let required: [String]
    let properties: [String: ToolProperty]

    enum CodingKeys: String, CodingKey {
        case type
        case required
        case properties
    }

    init(
        type: String,
        required: [String] = [],
        properties: [String: ToolProperty] = [:]
    ) {
        self.type = type
        self.required = required
        self.properties = properties
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(
            keyedBy: CodingKeys.self
        )

        type = try container.decode(String.self, forKey: .type)

        required =
            try container.decodeIfPresent(
                [String].self,
                forKey: .required
            ) ?? []

        properties =
            try container.decodeIfPresent(
                [String: ToolProperty].self,
                forKey: .properties
            ) ?? [:]
    }
}

struct ToolProperty: Codable, Sendable {
    let type: String?
    let description: String?
    let enumValues: [String]?
    let items: JSONValue?

    enum CodingKeys: String, CodingKey {
        case type
        case description
        case enumValues = "enum"
        case items
    }
}

struct ToolSuccessResponse: Decodable, Sendable {
    let ok: Bool
}

struct ToolListResponse: Codable, Sendable {
    let tools: [ToolDefinition]
}

struct ToolExecutionRequest: Codable {
    let name: String
    let arguments: [String: JSONValue]
    let speakerSession: String?

    enum CodingKeys: String, CodingKey {
        case name
        case arguments
        case speakerSession = "speaker_session"
    }
}

enum AssistantState: Equatable {
    case listening
    case recording
    case processing
    case speaking
}

/// Who spoke in a turn, most speech first.
struct SpeakerReport: Decodable, Sendable {
    struct Speaker: Decodable, Sendable {
        /// What Atlas calls them: a name, "Guest", or "Andy #2".
        let label: String
        let name: String?
        let confidence: String
    }

    let speakers: [Speaker]
    /// A familiar voice we've never asked for a name, if now's a good time.
    let askNameProfileID: Int?
    /// The full response, for the logs.
    var raw = Data()

    enum CodingKeys: String, CodingKey {
        case speakers
        case askNameProfileID = "ask_name_profile_id"
    }
}

extension SpeakerReport {
    static let toolName = "identify_speaker"

    /// For turns where speaker ID failed or heard nobody.
    static let unrecognized = SpeakerReport(speakers: [], askNameProfileID: nil)

    /// What the LLM is told. A repeating reminder rides along, so it can be
    /// turned off, asked about, or ignored like anything else.
    func toolResult(repeatingReminder: String? = nil) -> String {
        var result: [String: JSONValue] = [
            "ok": .bool(true),
            "next": .string(
                "To save or change a name you must call set_user_name."
                    + (speakers.contains { $0.name != nil }
                        ? " Voices can be matched wrongly, so if the user gives a different name "
                            + "for themselves, call set_user_name with it now."
                        : "")),
        ]
        if let repeatingReminder {
            result["repeating_reminder"] = .string(repeatingReminder)
            result["next_reminder"] = .string(
                "If the user did it or wants it to stop, call address_reminder now. "
                    + "Thanks or okay does not mean they did it. For anything else, call the "
                    + "tools their message needs and answer as usual.")
            // Right after a reminder, the model otherwise makes up the time.
            result["current_time"] = .string("unknown, call get_current_datetime")
        }
        if speakers.count <= 1 {
            let known = speakers.first.flatMap { $0.name == nil ? nil : $0.label }
            result["voice_recognized"] = .bool(known != nil)
            result["name"] = known.map(JSONValue.string) ?? .null
        } else {
            result["speakers"] = .array(
                speakers.map { .string($0.name == nil ? "unrecognized voice" : $0.label) })
        }
        guard let data = try? makeCanonicalJSONEncoder().encode(result) else {
            return #"{"ok":true,"voice_recognized":false}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The per-turn messages that tell the LLM who is talking. They're shaped
    /// as a finished tool call because the model trusts tool results over its
    /// own earlier replies, which it doesn't do for a note. Every turn has
    /// them: without the result the prompt describes, it skips real tools too.
    func toolMessages(repeatingReminder: String? = nil) -> [Message] {
        let call = ToolCall(
            id: "identify_speaker",
            function: ToolFunctionCall(index: 0, name: Self.toolName, arguments: [:]))
        return [
            Message(role: "assistant", content: "", toolCalls: [call]),
            Message(role: "tool", content: toolResult(repeatingReminder: repeatingReminder)),
        ]
    }
}

