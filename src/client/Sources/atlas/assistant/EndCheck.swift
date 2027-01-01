import Foundation

/// Asks the LLM, in a small request of its own, whether the conversation can
/// end after a reply. It's separate from the conversation so it's quick, can't
/// confuse it, and leaves its cached prefix alone.
struct EndCheck: Codable, Equatable {
    /// What Atlas said before the user's message, if anything.
    let before: String?
    let user: String
    let reply: String

    init(before: String? = nil, user: String, reply: String) {
        self.before = before
        self.user = user
        self.reply = reply
    }

    /// The last exchange of a finished turn, or nil if Atlas said nothing.
    init?(messages: [Message], user: String? = nil) {
        guard let reply = messages.last, reply.role == "assistant", !reply.content.isEmpty,
            let index = messages.lastIndex(where: { $0.role == "user" })
        else {
            return nil
        }
        self.init(
            before: messages[..<index].last {
                $0.role == "assistant" && !$0.content.isEmpty
            }?.content,
            user: user ?? messages[index].content,
            reply: reply.content
        )
    }

    var prompt: [Message] {
        [
            Message(role: "system", content: SystemPrompts.endCheck),
            Message(
                role: "user",
                content: """
                    Atlas: \(before ?? "Atlas is listening.")
                    Person: \(user)
                    Atlas: \(reply)

                    Can the conversation end? yes or no
                    """
            ),
        ]
    }

    /// How likely "yes" is, from the probabilities of the first answer token.
    static func probability(of tokens: [(token: String, logprob: Double)]) -> Double? {
        var yes = 0.0
        var no = 0.0
        for (token, logprob) in tokens {
            switch token.trimmingCharacters(in: .whitespaces).lowercased() {
            case "yes": yes += exp(logprob)
            case "no": no += exp(logprob)
            default: break
            }
        }
        return yes + no > 0 ? yes / (yes + no) : nil
    }
}
