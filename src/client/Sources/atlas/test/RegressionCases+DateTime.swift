/// The time as it was earlier in the conversation.
private let earlier = [
    Message(role: "user", content: "What time is it?"),
    Message(role: "assistant", content: "It's 1:34 PM on Sunday."),
    Message(role: "user", content: "Thanks."),
    Message(role: "assistant", content: "You're welcome."),
]

extension RegressionCase {
    static let dateTimeCases: [RegressionCase] = [
        .init(
            name: "Current time",
            prompt: "What time is it?",
            maximumCallCount: 0,
            replyContains: ["2:24"]
        ),

        .init(
            name: "Current date",
            prompt: "What is today's date?",
            maximumCallCount: 0,
            replyContains: ["August 3"]
        ),

        .init(
            name: "Current day of week",
            prompt: "What day of the week is it?",
            maximumCallCount: 0,
            replyContains: ["Monday"]
        ),

        .init(
            name: "Relative day query",
            kind: .edgeCase,
            prompt: "What's tomorrow's date?",
            maximumCallCount: 0,
            replyContains: ["August 4"]
        ),

        .init(
            name: "Current time after an older one",
            kind: .edgeCase,
            prompt: "What time is it now?",
            history: earlier,
            maximumCallCount: 0,
            replyContains: ["2:24"],
            replyOmits: ["1:34"]
        ),

        .init(
            name: "Current day after an older one",
            kind: .edgeCase,
            prompt: "And what day is it?",
            history: earlier,
            maximumCallCount: 0,
            replyContains: ["Monday"],
            replyOmits: ["Sunday"]
        ),
    ]
}
