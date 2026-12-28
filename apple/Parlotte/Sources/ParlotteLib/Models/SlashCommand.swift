import Foundation

/// The commands that can be typed in the composer.
public enum SlashCommand: String, CaseIterable, Sendable {
    case me, shrug, join, invite, leave, topic, nick

    enum Argument: Equatable { case none, optional(String), required(String) }

    var argument: Argument {
        switch self {
        case .me: .required("action")
        case .shrug: .optional("message")
        case .join: .required("#room:server")
        case .invite: .required("@user:server")
        case .leave: .none
        case .topic: .required("topic")
        case .nick: .required("name")
        }
    }

    /// How to type it: "/topic <topic>".
    public var usage: String {
        switch argument {
        case .none: "/\(rawValue)"
        case .optional(let name): "/\(rawValue) [\(name)]"
        case .required(let name): "/\(rawValue) <\(name)>"
        }
    }

    public var summary: String {
        switch self {
        case .me: "Say what you're doing"
        case .shrug: "Add ¯\\_(ツ)_/¯ to a message"
        case .join: "Join a room"
        case .invite: "Invite someone to this room"
        case .leave: "Leave this room"
        case .topic: "Change this room's topic"
        case .nick: "Change your display name"
        }
    }

    /// What the text in the composer asks for.
    enum Parsed: Equatable {
        case message(String)
        case command(SlashCommand, argument: String)
        /// It can't be run; says why.
        case problem(String)
    }

    static func parse(_ text: String) -> Parsed {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/") else { return .message(text) }
        // How to start a message with a slash.
        if text.hasPrefix("//") { return .message(String(text.dropFirst())) }
        let word = text.dropFirst().prefix { !$0.isWhitespace }
        // A path such as "/usr/bin" is a message.
        guard !word.isEmpty, word.allSatisfy(\.isLetter) else { return .message(text) }
        guard let command = SlashCommand(rawValue: word.lowercased()) else {
            return .problem("There is no /\(word) command. To send this as a message, start it with //.")
        }
        let argument = text[word.endIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
        switch command.argument {
        case .none where !argument.isEmpty, .required where argument.isEmpty:
            return .problem("Usage: \(command.usage)")
        default:
            return .command(command, argument: argument)
        }
    }
}
