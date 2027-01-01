private func exchange(_ user: String, _ atlas: String) -> [Message] {
    [Message(role: "user", content: user), Message(role: "assistant", content: atlas)]
}

private let greeted = exchange("Hey Atlas.", "Hey Andy! What can I do for you?")
private let time = exchange("Hey Atlas, what time is it?", "It's 2:23 PM, Andy.")
private let music = exchange("Can you play some James Hype?", "Playing \"Ferrari\" by James Hype.")
private let lights = exchange("Turn on the kitchen lights.", "The kitchen lights are on.")
private let askedName =
    music + [Message(role: "assistant", content: Config.nameQuestion)]
private let reminded = [
    Message(
        role: "assistant",
        content: "It's time to walk your dog. Let me know when you're done.")
]

extension RegressionCase {
    /// Whether the conversation closes after Atlas's real reply.
    static let endingCases: [RegressionCase] = [
        .init(
            name: "Ending: thanks",
            prompt: "Thanks.",
            history: time,
            ends: true
        ),

        .init(
            name: "Ending: ok cool",
            prompt: "Ok cool.",
            history: time,
            ends: true
        ),

        .init(
            name: "Ending: that's it",
            prompt: "That's it.",
            history: music,
            ends: true
        ),

        .init(
            name: "Ending: stop",
            prompt: "Stop.",
            history: time,
            ends: true
        ),

        .init(
            name: "Ending: never mind",
            prompt: "Never mind.",
            history: greeted,
            ends: true
        ),

        .init(
            name: "Ending: bye",
            prompt: "Bye, Atlas.",
            history: lights,
            ends: true
        ),

        .init(
            name: "Ending: stop talking",
            prompt: "How about you just stop talking?",
            history: time,
            ends: true
        ),

        .init(
            name: "Ending: leaving",
            prompt: "All right, I'm going now.",
            history: time,
            ends: true
        ),

        .init(
            name: "Ending: wrong room",
            prompt: "Oh sorry, I wasn't talking to you.",
            history: greeted,
            ends: true
        ),

        .init(
            name: "Ending: last request",
            prompt: "Turn off the kitchen lights, that's all.",
            history: lights,
            requiredTools: ["set_light"],
            ends: true
        ),

        .init(
            name: "Ending: command",
            prompt: "Turn off the bedroom lights.",
            history: greeted,
            requiredTools: ["set_light"],
            ends: true
        ),

        .init(
            name: "Ending: reminder set",
            prompt: "Remind me to walk my dog in ten minutes.",
            history: greeted,
            requiredTools: ["schedule_reminder"],
            ends: true
        ),

        .init(
            name: "Ending: play music",
            prompt: "Hey Atlas, can you play some James Hype?",
            requiredTools: ["music_play"],
            ends: true
        ),

        .init(
            name: "Ending: change song",
            prompt: "Never mind, play Fisher instead.",
            history: music,
            requiredTools: ["music_play"],
            ends: true
        ),

        .init(
            name: "Ending: volume",
            prompt: "Set the volume to 70 percent.",
            history: music,
            requiredTools: ["music_volume"],
            ends: true
        ),

        .init(
            name: "Ending: skip",
            prompt: "Skip this one.",
            history: music,
            requiredTools: ["music_skip"],
            ends: true
        ),

        .init(
            name: "Ending: name given",
            prompt: "Sam.",
            speakers: [.init(label: "Guest", name: nil, confidence: "unknown")],
            history: askedName,
            requiredTools: ["set_user_name"],
            ends: true
        ),

        .init(
            name: "Ending: reminder done",
            kind: .activeReminder,
            prompt: "All done, thank you.",
            activeReminderText: "Time to walk your dog.",
            history: reminded,
            requiredTools: ["address_reminder"],
            ends: true
        ),

        .init(
            name: "Ending: bye keeps the reminder",
            kind: .activeReminder,
            prompt: "Bye, Atlas.",
            activeReminderText: "Time to walk your dog.",
            history: reminded,
            forbiddenTools: ["address_reminder"],
            ends: true
        ),

        .init(
            name: "Ending: which room",
            prompt: "Turn on the lights.",
            history: greeted,
            ends: false
        ),

        .init(
            name: "Ending: play what",
            prompt: "Can you play some music?",
            history: greeted,
            ends: false
        ),

        .init(
            name: "Ending: hold on",
            prompt: "Hold on.",
            history: time,
            ends: false
        ),

        .init(
            name: "Ending: has a question",
            prompt: "I have a question.",
            history: greeted,
            ends: false
        ),

        .init(
            name: "Ending: thinking",
            prompt: "Hmm, let me think.",
            history: greeted,
            ends: false
        ),

        .init(
            name: "Ending: question",
            prompt: "And what day is it?",
            history: time,
            ends: false
        ),

        .init(
            name: "Ending: thanks then question",
            prompt: "Thanks. What's the capital of France?",
            history: time,
            ends: false
        ),

        .init(
            name: "Ending: goodbye as a topic",
            prompt: "How do you say goodbye in Spanish?",
            history: time,
            ends: false
        ),

        .init(
            name: "Ending: cannot do it",
            prompt: "Order me a pizza.",
            history: greeted,
            ends: false
        ),

        .init(
            name: "Ending: reminder question",
            kind: .activeReminder,
            prompt: "What was it again?",
            activeReminderText: "Time to walk your dog.",
            history: reminded,
            forbiddenTools: ["address_reminder"],
            ends: false
        ),
    ]
}
