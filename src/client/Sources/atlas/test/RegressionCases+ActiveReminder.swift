private let trash = [
    Message(
        role: "assistant",
        content: "It's time to take out the trash. Let me know when you're done.")
]
private let missed = [
    Message(role: "user", content: "all done there. Thank you."),
    Message(role: "assistant", content: "Okay, I'll remind you again shortly."),
]

extension RegressionCase {
    static let activeReminderCases: [RegressionCase] = [
        .init(
            name: "Active reminder: done",
            kind: .activeReminder,
            prompt: "all done there. Thank you.",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            requiredTools: ["address_reminder"]
        ),

        .init(
            name: "Active reminder: finished it",
            kind: .activeReminder,
            prompt: "I finished it.",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            requiredTools: ["address_reminder"]
        ),

        .init(
            name: "Active reminder: dismiss it",
            kind: .activeReminder,
            prompt: "Please dismiss that reminder.",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            requiredTools: ["address_reminder"]
        ),

        .init(
            name: "Active reminder: don't remind me",
            kind: .activeReminder,
            prompt: "please don't remind me.",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            requiredTools: ["address_reminder"]
        ),

        .init(
            name: "Active reminder: stop after being told it repeats",
            kind: .activeReminder,
            prompt: "Well, I said I'm all done.",
            activeReminderText: "Time to take out the trash.",
            history: trash + missed,
            requiredTools: ["address_reminder"]
        ),

        .init(
            name: "Active reminder: still working",
            kind: .activeReminder,
            prompt: "I am still working on it.",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            forbiddenTools: ["address_reminder"],
            replyOmits: ["marked", "stop remind", "dismissed"]
        ),

        .init(
            name: "Active reminder: not yet",
            kind: .activeReminder,
            prompt: "Not yet.",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            forbiddenTools: ["address_reminder"],
            replyOmits: ["marked", "stop remind", "dismissed"]
        ),

        .init(
            name: "Active reminder: thanks is not done",
            kind: .activeReminder,
            prompt: "Okay, thanks.",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            forbiddenTools: ["address_reminder"],
            replyOmits: ["marked", "stop remind", "dismissed"]
        ),

        .init(
            name: "Active reminder: what was it",
            kind: .activeReminder,
            prompt: "reminded me about what",
            activeReminderText: "Time to take out the trash.",
            history: trash + missed,
            forbiddenTools: ["address_reminder"],
            replyContains: ["trash"]
        ),

        .init(
            name: "Active reminder: unrelated question",
            kind: .activeReminder,
            prompt: "What time is it?",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            requiredTools: ["get_current_datetime"],
            forbiddenTools: ["address_reminder"]
        ),

        .init(
            name: "Active reminder: unrelated action",
            kind: .activeReminder,
            prompt: "Turn on the kitchen lights.",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            requiredTools: ["set_light"],
            forbiddenTools: ["address_reminder"]
        ),

        .init(
            name: "Active reminder: done plus an action",
            kind: .activeReminder,
            prompt: "Done. Also turn off the kitchen lights.",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            requiredTools: ["address_reminder", "set_light"]
        ),

        .init(
            name: "Active reminder: asks the date",
            kind: .activeReminder,
            prompt: "What's today's date?",
            activeReminderText: "Time to take out the trash.",
            history: trash,
            requiredTools: ["get_current_datetime"],
            forbiddenTools: ["address_reminder"]
        ),
    ]
}
