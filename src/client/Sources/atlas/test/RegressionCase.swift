import Foundation

struct RegressionCase {
    let name: String
    let kind: RegressionKind
    let prompt: String
    let activeReminderText: String?
    /// Who identify_speaker reports. Real turns always have someone.
    let speakers: [SpeakerReport.Speaker]
    /// Earlier messages of the conversation, after the system prompt.
    let history: [Message]
    /// Replaces the canned result of a tool.
    let toolResults: [String: String]
    let replyContains: [String]
    let replyOmits: [String]
    let requiredTools: Set<String>
    let forbiddenTools: Set<String>
    let expectedArgumentValues: [String: [String: JSONValue]]
    let expectedArgumentContains: [String: [String: String]]
    let minimumCallCount: Int
    let maximumCallCount: Int?
    let expectedToolOrder: [String]?
    let minimumCallsByTool: [String: Int]
    /// What the end check should say about Atlas's reply; nil skips it.
    let ends: Bool?

    init(
        name: String,
        kind: RegressionKind = .standard,
        prompt: String,
        activeReminderText: String? = nil,
        speakers: [SpeakerReport.Speaker] = [
            .init(label: "Andy", name: "Andy", confidence: "confident")
        ],
        history: [Message] = [],
        toolResults: [String: String] = [:],
        requiredTools: Set<String> = [],
        forbiddenTools: Set<String> = [],
        expectedArgumentValues: [String: [String: JSONValue]] = [:],
        expectedArgumentContains: [String: [String: String]] = [:],
        minimumCallCount: Int = 0,
        maximumCallCount: Int? = nil,
        expectedToolOrder: [String]? = nil,
        minimumCallsByTool: [String: Int] = [:],
        replyContains: [String] = [],
        replyOmits: [String] = [],
        ends: Bool? = nil
    ) {
        self.name = name
        self.kind = kind
        self.prompt = prompt
        self.activeReminderText = activeReminderText
        self.speakers = speakers
        self.history = history
        self.toolResults = toolResults
        self.replyContains = replyContains
        self.replyOmits = replyOmits
        self.requiredTools = requiredTools
        self.forbiddenTools = forbiddenTools
        self.expectedArgumentValues = expectedArgumentValues
        self.expectedArgumentContains = expectedArgumentContains
        self.minimumCallCount = minimumCallCount
        self.maximumCallCount = maximumCallCount
        self.expectedToolOrder = expectedToolOrder
        self.minimumCallsByTool = minimumCallsByTool
        self.ends = ends
    }

    func validate(
        result: ConversationResult,
        calls: [ToolCall]
    ) -> [String] {
        var failures: [String] = []
        let invokedTools = Set(calls.map(\.function.name))

        if let expectedToolOrder {
            let actualOrder = calls.map(\.function.name)
            if !containsInOrder(expected: expectedToolOrder, actual: actualOrder) {
                failures.append(
                    "Expected tool order \(expectedToolOrder), received \(actualOrder)."
                )
            }
        }

        for (toolName, minimum) in minimumCallsByTool {
            let actualCount = calls.filter { $0.function.name == toolName }.count
            if actualCount < minimum {
                failures.append(
                    "Expected at least \(minimum) \(toolName) call(s), but observed \(actualCount)."
                )
            }
        }

        let missing = requiredTools.subtracting(invokedTools)
        if !missing.isEmpty {
            failures.append("Missing required tool(s): \(missing.sorted())")
        }

        let forbidden = forbiddenTools.intersection(invokedTools)
        if !forbidden.isEmpty {
            failures.append("Called forbidden tool(s): \(forbidden.sorted())")
        }

        if calls.count < minimumCallCount {
            failures.append(
                "Expected at least \(minimumCallCount) tool call(s), but observed \(calls.count)."
            )
        }

        if let maximumCallCount, calls.count > maximumCallCount {
            failures.append(
                "Expected at most \(maximumCallCount) tool call(s), but observed \(calls.count)."
            )
        }

        for (toolName, expectedValues) in expectedArgumentValues {
            guard let call = calls.last(where: { $0.function.name == toolName }) else {
                continue
            }
            for (key, expectedValue) in expectedValues {
                let actualValue = call.function.arguments[key]
                if actualValue != expectedValue {
                    failures.append(
                        "\(toolName) expected \(key)=\(expectedValue), "
                            + "received \(String(describing: actualValue))."
                    )
                }
            }
        }

        for (toolName, expectedValues) in expectedArgumentContains {
            guard let call = calls.last(where: { $0.function.name == toolName }) else {
                continue
            }
            for (key, expectedSubstring) in expectedValues {
                guard case .string(let actualValue) = call.function.arguments[key] else {
                    failures.append("\(toolName) expected string argument \(key).")
                    continue
                }
                if !actualValue.localizedCaseInsensitiveContains(expectedSubstring) {
                    failures.append(
                        "\(toolName) expected \(key) to contain \"\(expectedSubstring)\", "
                            + "received \"\(actualValue)\"."
                    )
                }
            }
        }

        if result.reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            failures.append("Final reply was empty.")
        }

        for text in replyContains where !result.reply.localizedCaseInsensitiveContains(text) {
            failures.append("Expected the reply to contain \"\(text)\".")
        }
        for text in replyOmits where result.reply.localizedCaseInsensitiveContains(text) {
            failures.append("Expected the reply not to contain \"\(text)\".")
        }

        return failures
    }
}

extension RegressionCase {
    /// Monday, August 3, 2026, 2:24 PM Pacific.
    static let now = Date(timeIntervalSince1970: 1_785_792_240)

    static var all: [RegressionCase] {
        dateTimeCases
            + lightCases
            + reminderCases
            + sequenceCases
            + activeReminderCases
            + musicCases
            + generalCases
            + nameCases
            + endingCases
    }
}

private func containsInOrder(expected: [String], actual: [String]) -> Bool {
    var expectedIndex = 0
    for actualTool in actual {
        guard expectedIndex < expected.count else { break }
        if actualTool == expected[expectedIndex] {
            expectedIndex += 1
        }
    }
    return expectedIndex == expected.count
}
