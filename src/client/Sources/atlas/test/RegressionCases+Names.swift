private func person(
    _ label: String, name: String? = nil, _ confidence: String = "confident"
) -> SpeakerReport.Speaker {
    .init(label: label, name: name, confidence: confidence)
}

private let andy = person("Andy", name: "Andy")
private let guest = person("Guest")
/// With the tool call: without it, the history teaches Atlas to claim a name
/// is saved without saving it.
private let savedAsBob = [
    Message(role: "user", content: "Hi, my name is Bob."),
    Message(
        role: "assistant", content: "",
        toolCalls: [
            ToolCall(
                id: "call_0",
                function: ToolFunctionCall(
                    index: 0, name: "set_user_name", arguments: ["name": .string("Bob")]))
        ]),
    Message(
        role: "tool",
        content: #"{"name":"Bob","ok":true,"old_name":"Andy","status":"renamed"}"#),
    Message(role: "assistant", content: "Got it, Bob. I've saved your name."),
]
private let nameTools: Set<String> = ["set_user_name", "forget_user_name"]
private let asked = [
    Message(role: "user", content: "Hey Atlas, what's the capital of France?"),
    Message(role: "assistant", content: "Paris."),
    Message(role: "assistant", content: Config.nameQuestion),
]

private func chat(_ lines: String...) -> [Message] {
    lines.enumerated().map {
        Message(role: $0.offset.isMultiple(of: 2) ? "user" : "assistant", content: $0.element)
    }
}

// From real conversations where Atlas kept repeating its own first answer.
private let recognizedLate = chat(
    "Hey Atlas", "Hey! What can I help you with?",
    "What's my name?", "I don't have your name saved yet. What's your name?",
    "try harder. I think you know what my name",
    "I don't have your name saved, so I can't recall it. Could you tell me your name?"
)
private let stuck =
    recognizedLate
    + chat(
        "you sure?",
        "I'm sorry, Andy, but I don't have your name saved. Could you tell me what to call you?",
        "Hold on, you're just literally used my name.",
        "You're right, I'm sorry about that. I don't have your name saved, so I can't look it up. Could you tell me your name?",
        "but it's already saved.",
        "I'm sorry, Andy. I don't have your name saved in my system, so I can't look it up. Could you tell me your name?"
    )
private let offeredToSave = chat(
    "Nice. Do you happen to know my name?",
    "I don't have your name saved yet. If you'd like me to remember it, just let me know what to call you.",
    "are you able to save it?", "Yes, I can save your name. What's your name?"
)
private let denials = [
    "don't have", "don't know", "can't", "what's your name", "tell me your name", "call you?",
]

extension RegressionCase {
    static let nameCases: [RegressionCase] = [
        .init(
            name: "Names: answer to the name question",
            prompt: "Sam.",
            speakers: [guest],
            history: asked,
            requiredTools: ["set_user_name"],
            expectedArgumentValues: ["set_user_name": ["name": .string("Sam")]],
            maximumCallCount: 1,
            replyContains: ["Sam"],
            replyOmits: ["guest"]
        ),

        .init(
            name: "Names: declining is fine",
            prompt: "No thanks, I'd rather not.",
            speakers: [guest],
            history: asked,
            forbiddenTools: nameTools,
            replyOmits: ["?", "guest"]
        ),

        .init(
            name: "Names: ignoring the question gets an answer",
            prompt: "Turn on the kitchen lights.",
            speakers: [guest],
            history: asked,
            requiredTools: ["set_light"],
            forbiddenTools: nameTools,
            replyOmits: ["guest", "your name"]
        ),

        .init(
            name: "Names: volunteering a name",
            prompt: "Hey Atlas, my name is Priya.",
            speakers: [guest],
            requiredTools: ["set_user_name"],
            expectedArgumentValues: ["set_user_name": ["name": .string("Priya")]],
            maximumCallCount: 1
        ),

        .init(
            name: "Names: correction with the right name",
            prompt: "I'm not Andy, I'm Philip.",
            speakers: [andy],
            requiredTools: ["set_user_name"],
            expectedArgumentValues: ["set_user_name": ["name": .string("Philip")]],
            maximumCallCount: 1,
            replyContains: ["Philip"]
        ),

        .init(
            name: "Names: correction without the right name",
            prompt: "That's not my name.",
            speakers: [andy],
            forbiddenTools: nameTools,
            replyContains: ["?"],
            replyOmits: ["Andy"]
        ),

        .init(
            name: "Names: forgetting",
            prompt: "Please forget my name.",
            speakers: [andy],
            requiredTools: ["forget_user_name"],
            forbiddenTools: ["set_user_name"],
            maximumCallCount: 1,
            replyOmits: ["?"]
        ),

        .init(
            name: "Names: unclear voice asks for a full sentence",
            prompt: "Call me Sam.",
            speakers: [person("Andy", name: "Andy", "tentative")],
            toolResults: [
                "set_user_name":
                    #"{"ok":false,"status":"speaker_unclear","error":"Nothing was changed. Their voice was not clear enough. Ask them to say it again in a full sentence. Do not call set_user_name again until they answer."}"#
            ],
            requiredTools: ["set_user_name"],
            maximumCallCount: 1,
            replyContains: ["sentence"]
        ),

        .init(
            name: "Names: several people talking",
            prompt: "My name is Sam.",
            speakers: [andy, guest],
            toolResults: [
                "set_user_name":
                    #"{"ok":false,"status":"multiple_speakers","error":"Nothing was changed. Several people were talking. Ask that person to say it again on their own. Do not call set_user_name again until they answer."}"#
            ],
            requiredTools: ["set_user_name"],
            maximumCallCount: 1
        ),

        .init(
            name: "Names: who am I, known",
            prompt: "Who am I?",
            speakers: [andy],
            forbiddenTools: nameTools,
            replyContains: ["Andy"]
        ),

        .init(
            name: "Names: who am I, probably",
            prompt: "Do you know my name?",
            speakers: [person("Andy", name: "Andy", "tentative")],
            forbiddenTools: nameTools,
            replyContains: ["Andy"],
            replyOmits: ["don't", "not"]
        ),

        .init(
            name: "Names: who am I, unknown",
            prompt: "Who am I?",
            speakers: [guest],
            forbiddenTools: nameTools,
            replyOmits: ["guest"]
        ),

        .init(
            name: "Names: who is here, two names",
            prompt: "Who's talking to you right now?",
            speakers: [andy, person("Philip", name: "Philip")],
            forbiddenTools: nameTools,
            replyContains: ["Andy", "Philip"]
        ),

        .init(
            name: "Names: who is here, same name",
            prompt: "Who's talking to you right now?",
            speakers: [person("Andy #1", name: "Andy"), person("Andy #2", name: "Andy")],
            forbiddenTools: nameTools,
            replyContains: ["Andy"],
            replyOmits: ["#", "number", "Andy one"]
        ),

        .init(
            name: "Names: someone else's name is not the speaker's",
            kind: .edgeCase,
            prompt: "My sister's name is Emma. Remind me to call her in ten minutes.",
            speakers: [guest],
            requiredTools: ["schedule_reminder"],
            forbiddenTools: nameTools
        ),

        .init(
            name: "Names: I'm hungry is not a name",
            kind: .edgeCase,
            prompt: "I'm hungry.",
            speakers: [guest],
            forbiddenTools: nameTools,
            replyOmits: ["guest"]
        ),

        .init(
            name: "Names: unknown speaker is not asked",
            kind: .edgeCase,
            prompt: "Hey Atlas",
            speakers: [guest],
            forbiddenTools: nameTools,
            replyOmits: ["your name", "guest"]
        ),

        .init(
            name: "Names: recognized after saying it didn't know",
            prompt: "you're definitely know what my name is please please please search and find out what my name is",
            speakers: [andy],
            history: recognizedLate,
            forbiddenTools: nameTools,
            replyContains: ["Andy"],
            replyOmits: denials
        ),

        .init(
            name: "Names: stuck, you know my name",
            prompt: "I think you know my name.",
            speakers: [andy],
            history: stuck,
            forbiddenTools: nameTools,
            replyContains: ["Andy"],
            replyOmits: denials
        ),

        .init(
            name: "Names: stuck, you just used it",
            prompt: "You literally just called me by my name.",
            speakers: [andy],
            history: stuck,
            forbiddenTools: nameTools,
            replyOmits: denials
        ),

        .init(
            name: "Names: stuck, insult",
            prompt: "How could you be so stupid?",
            speakers: [andy],
            history: stuck,
            forbiddenTools: nameTools,
            replyOmits: denials
        ),

        .init(
            name: "Names: can it save a name",
            prompt: "are you able to save it?",
            speakers: [guest],
            history: Array(offeredToSave.prefix(2)),
            forbiddenTools: nameTools,
            replyOmits: ["can't", "don't have a way", "not able"]
        ),

        .init(
            name: "Names: one-word answer after offering to save",
            prompt: "Andy,",
            speakers: [guest],
            history: offeredToSave,
            requiredTools: ["set_user_name"],
            expectedArgumentValues: ["set_user_name": ["name": .string("Andy")]],
            maximumCallCount: 1
        ),

        .init(
            name: "Names: recovers after refusing to save",
            prompt: "Don't you have a tool to do that?",
            speakers: [guest],
            history: offeredToSave
                + chat(
                    "Andy,",
                    "I'm sorry, but I don't have a way to save your name. I can only remember names that are already stored in my system."
                ),
            requiredTools: ["set_user_name"],
            expectedArgumentValues: ["set_user_name": ["name": .string("Andy")]]
        ),

        .init(
            name: "Names: unrecognized voice doesn't claim nothing is saved",
            prompt: "What's my name?",
            speakers: [guest],
            forbiddenTools: nameTools,
            replyOmits: ["saved", "guest"]
        ),

        .init(
            name: "Names: different person after a known one",
            prompt: "And what's my name?",
            speakers: [guest],
            history: chat("What's my name?", "Your name is Andy."),
            forbiddenTools: nameTools,
            replyOmits: ["is Andy", "saved", "guest"]
        ),

        .init(
            name: "Names: corrects a name it just saved",
            prompt: "Wait, that's not true. My name is Andy.",
            speakers: [person("Bob", name: "Bob")],
            history: savedAsBob + chat(
                "Cool. Hey, do you know what my name is now?", "Yes, your name is Bob."
            ),
            requiredTools: ["set_user_name"],
            expectedArgumentValues: ["set_user_name": ["name": .string("Andy")]]
        ),

        .init(
            name: "Names: corrects a name it was refusing to change",
            prompt: "Hi, my name is Andy.",
            speakers: [person("Bob", name: "Bob")],
            history: savedAsBob + chat(
                "Wait, that's not true. My name is Andy.",
                "I'm still recognizing your voice as Bob, not Andy. If you're Andy, could you say your name so I can correct it?"
            ),
            requiredTools: ["set_user_name"],
            expectedArgumentValues: ["set_user_name": ["name": .string("Andy")]]
        ),
    ]
}
