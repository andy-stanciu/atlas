import Foundation
import QuartzCore

struct ConversationResult: Sendable {
    let reply: String
    let toolCalls: [ToolCall]
    let toolResults: [String]
    let attemptedToolNames: [String]
    let successfulToolNames: [String]
    let finalMessages: [Message]
}

enum ConversationEngineError: LocalizedError, Equatable {
    case emptyResponse
    case toolLoopExceeded
    case toolRequiredButNotInvoked(
        expected: Set<String>,
        observed: Set<String>
    )

    var errorDescription: String? {
        switch self {
        case .emptyResponse:
            return "LLM returned neither tool calls nor spoken text."

        case .toolLoopExceeded:
            return "Tool loop exceeded its maximum number of steps."

        case .toolRequiredButNotInvoked(let expected, let observed):
            return """
                Expected one of \(expected.sorted()) but observed \
                \(observed.sorted()).
                """

        }
    }
}

final class ConversationEngine: @unchecked Sendable {
    private let llm: any LLMServing
    private let toolServer: any ToolServing
    private let speakerSession: String?
    private let preloadedTools: [ToolDefinition]?
    private let maxSteps: Int
    private let systemPrompt: String
    private let normalize: (String) -> String
    private let onToolBatch: @Sendable ([ToolCall]) async throws -> Void
    private let onTextDelta: (String) -> Void
    private let onMessage: (Message) -> Void

    init(
        llm: any LLMServing,
        toolServer: any ToolServing,
        speakerSession: String? = nil,
        preloadedTools: [ToolDefinition]? = nil,
        maxSteps: Int = Config.maxToolLoopSteps,
        systemPrompt: String = SystemPrompts.mainSystemPrompt,
        normalize: @escaping (String) -> String = {
            $0.lowercased()
                .replacingOccurrences(
                    of: "'",
                    with: ""
                )
                .replacingOccurrences(
                    of: "’",
                    with: ""
                )
                .replacingOccurrences(
                    of: #"[^a-z\s]"#,
                    with: " ",
                    options: .regularExpression
                )
                .replacingOccurrences(
                    of: #"\s+"#,
                    with: " ",
                    options: .regularExpression
                )
                .trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
        },
        onToolBatch: @escaping @Sendable ([ToolCall]) async throws -> Void = { _ in },
        onTextDelta: @escaping (String) -> Void = { _ in },
        onMessage: @escaping (Message) -> Void = { _ in }
    ) {
        self.llm = llm
        self.toolServer = toolServer
        self.speakerSession = speakerSession
        self.preloadedTools = preloadedTools
        self.maxSteps = maxSteps
        self.systemPrompt = systemPrompt
        self.normalize = normalize
        self.onToolBatch = onToolBatch
        self.onTextDelta = onTextDelta
        self.onMessage = onMessage
    }

    func respond(
        to userText: String,
        history: [Message] = [
            Message(role: "system", content: SystemPrompts.mainSystemPrompt)
        ],
        activeReminderText: String? = nil,
        speakers: SpeakerReport = .unrecognized,
        trailingInstructions: [String] = [],
        now: Date = Date()
    ) async throws -> ConversationResult {
        var messages = history
        var durableMessages = history
        let userMessage = Message(role: "user", content: userText)
        // Only the latest message says what time it is, so an old time can't be
        // mistaken for the current one.
        messages.append(
            Message(role: "user", content: userText + "\n\n" + CurrentDateTime.json(now)))
        durableMessages.append(userMessage)
        onMessage(userMessage)
        messages.append(contentsOf: speakers.toolMessages(repeatingReminder: activeReminderText))

        if !trailingInstructions.isEmpty {
            messages.append(
                Message(role: "user", content: trailingInstructions.joined(separator: "\n\n"))
            )
        }

        let tools: [ToolDefinition]
        if let preloadedTools {
            tools = preloadedTools
        } else {
            tools = try await toolServer.availableTools()
        }

        var attemptedToolNames: [String] = []
        var successfulToolNames: [String] = []
        var toolCalls: [ToolCall] = []
        var toolResults: [String] = []

        for step in 0..<maxSteps {
            try Task.checkCancellation()
            let passStart = CACurrentMediaTime()
            var firstTokenLogged = false
            let assistantMessage = try await llm.chatStream(
                messages: messages,
                tools: tools,
                toolChoice: nil,
                onDelta: { delta in
                    if !firstTokenLogged {
                        firstTokenLogged = true
                        Log.timing(
                            "LLM prefill: "
                                + String(
                                    format: "%.3f",
                                    CACurrentMediaTime() - passStart
                                ) + "s"
                        )
                    }
                    onTextDelta(delta)
                }
            )

            let calls = assistantMessage.toolCalls ?? []

            let assistantHistoryMessage = Message(
                role: "assistant",
                content: assistantMessage.content,
                toolCalls: calls
            )
            messages.append(assistantHistoryMessage)
            durableMessages.append(assistantHistoryMessage)
            onMessage(assistantHistoryMessage)

            if !calls.isEmpty {
                Log.toolLoop("step \(step + 1)")
                Log.toolLoop(
                    "tool calls: "
                        + String(
                            describing: calls.map(\.function.name)
                        )
                )
                // May wait (the turn is on hold) or throw (it was superseded).
                try await onToolBatch(calls)
                for call in calls {
                    try Task.checkCancellation()
                    attemptedToolNames.append(call.function.name)
                    toolCalls.append(call)

                    let result: String
                    do {
                        if call.function.name == SpeakerReport.toolName {
                            // Not a real tool, but the model has seen it used.
                            result = speakers.toolResult(
                                repeatingReminder: activeReminderText)
                        } else {
                            result = try await toolServer.runTool(
                                call, speakerSession: speakerSession)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        result = Self.toolFailureResult(call, error)
                    }
                    // The tool ran; report it even if the turn was cancelled
                    // meanwhile, so its effect isn't lost from the record.
                    let toolHistoryMessage = Message(
                        role: "tool",
                        content: result
                    )
                    onMessage(toolHistoryMessage)
                    try Task.checkCancellation()
                    toolResults.append(result)
                    Log.toolResult(call.function.name, result)
                    if toolSucceeded(result) {
                        successfulToolNames.append(call.function.name)
                    }
                    messages.append(toolHistoryMessage)
                    durableMessages.append(toolHistoryMessage)
                }

                continue
            }

            let reply = assistantMessage.content.trimmingCharacters(
                in: .whitespacesAndNewlines
            )

            if reply.isEmpty {
                let retryMessage = Message(
                    role: "user",
                    content: """
                        You returned neither a tool call nor spoken text.
                        Return one short natural spoken response, or invoke the
                        required native tool now.
                        """
                )
                messages.append(retryMessage)
                durableMessages.append(retryMessage)
                onMessage(retryMessage)
                continue
            }

            return ConversationResult(
                reply: reply,
                toolCalls: toolCalls,
                toolResults: toolResults,
                attemptedToolNames: attemptedToolNames,
                successfulToolNames: successfulToolNames,
                finalMessages: durableMessages
            )
        }

        throw ConversationEngineError.toolLoopExceeded
    }

    private func toolSucceeded(_ result: String) -> Bool {
        (try? JSONDecoder().decode(
            ToolSuccessResponse.self,
            from: Data(result.utf8)
        ))?.ok == true
    }

    private static func toolFailureResult(
        _ call: ToolCall,
        _ error: Error
    ) -> String {
        let payload: [String: Any] = [
            "ok": false,
            "error": "Tool '\(call.function.name)' failed: "
                + "\(error.localizedDescription)",
        ]
        guard
            let data = try? JSONSerialization.data(
                withJSONObject: payload
            )
        else {
            return #"{"ok":false,"error":"tool failed"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}
