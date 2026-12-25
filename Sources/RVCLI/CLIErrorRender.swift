import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVTheme

/// A usage mistake a command finds itself (`rv why` with nothing to judge):
/// what is missing and the commands that show the right way.
public struct CLIUsageError: Error, Sendable {
    public let what: String
    public let examples: [String]

    public init(_ what: String, examples: [String]) {
        self.what = what
        self.examples = examples
    }
}

/// Every error `rv` ends on, in one style: rv ink's `✕ what happened`,
/// a blank line, then the commands that help. ArgumentParser's own
/// "Error: … / Usage: … / See '… --help'" block never reaches a person:
/// it names the wrong command when a subcommand throws from `run()`
/// ("Usage: rv <subcommand>").
public enum CLIErrorRender {
    /// Parses `arguments` as `rv`, runs the command, and ends every error
    /// the same way. A clean exit (help, version) prints as ArgumentParser
    /// would; an `ExitCode` a command chose ends silently with that code.
    public static func main(_ arguments: [String], environment: [String: String], stderrIsTTY: Bool) async -> Int32 {
        CLIErrorLine.useTerminalColor(stderrIsTTY)
        do {
            var command = try RV.parseAsRoot(arguments)
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
            return 0
        } catch {
            // A usage mistake a command finds is a usage error, as a parse one is.
            let code = error is CLIUsageError ? ExitStatus.usage.rawValue : RV.exitCode(for: error).rawValue
            let full = RV.fullMessage(for: error)
            if code == 0 {
                if full.isEmpty == false { FileHandle.standardOutput.write(Data((full + "\n").utf8)) }
                return 0
            }
            // Under an agent's markers with stderr off a terminal, every error
            // is one JSON line it can act on (approved 11 Dec 2026; for every
            // error since the one look, 20 Dec).
            if stderrIsTTY == false, AgentHostMarkers.underAnAgent(in: environment) {
                if let line = agentJSON(for: error, arguments: arguments, code: code) {
                    FileHandle.standardError.write(Data(line.utf8))
                }
                return code
            }
            let palette = BoxInk.palette(isTerminal: stderrIsTTY, environment: environment)
            if let text = message(for: error, arguments: arguments, palette: palette) {
                FileHandle.standardError.write(Data(text.utf8))
            }
            return code
        }
    }

    /// The text for `error`, or nil when a command already said what went
    /// wrong and chose its exit code (`ExitCode`).
    static func message(for error: Error, arguments: [String], palette: Palette) -> String? {
        let ink = Ink(palette)
        if let usage = error as? CLIUsageError {
            return ink.error(sentence(usage.what, capitalized: false), label: "For example:", commands: usage.examples)
        }
        let full = RV.fullMessage(for: error)
        guard full.isEmpty == false else { return nil }
        let short = RV.message(for: error)
        let what = sentence(short.isEmpty ? firstLine(full) : short)
        let label = "How to use it:", help = helpCommand(arguments)
        let more = laterLines(of: error)
        guard more.isEmpty == false else { return ink.error(what, label: label, commands: [help]) }
        return Screen(
            [.error(what), .gap] + more.map { .note($0) }
                + [.gap, .note(label), .raw("    " + ink.command(help))]
        ).render(ink)
    }

    /// What a command said after its first line, for example where a
    /// refused close keeps the work and how to get it back. Only a
    /// command's own message has such lines; the parser's are its usage
    /// block. Printed as written: a stop after a path would break a paste.
    static func laterLines(of error: Error) -> [String] {
        guard let own = error as? ValidationError else { return [] }
        return own.message.split(separator: "\n", omittingEmptySubsequences: true).dropFirst().map(String.init)
    }

    /// `{"status":"error","reason":"usage","message":"…","next":{…},"exit":64}`
    /// and a newline: the words a person would see, as one line an agent
    /// can parse. Nil when a command already said what went wrong.
    static func agentJSON(for error: Error, arguments: [String], code: Int32) -> String? {
        let what: String
        let commands: [String]
        let reason: String
        if let usage = error as? CLIUsageError {
            what = sentence(usage.what, capitalized: false)
            commands = usage.examples
            reason = "usage"
        } else {
            let full = RV.fullMessage(for: error)
            guard full.isEmpty == false else { return nil }
            let short = RV.message(for: error)
            what = sentence(short.isEmpty ? firstLine(full) : short)
            commands = [helpCommand(arguments)]
            reason = code == ExitStatus.usage.rawValue ? "usage" : "failed"
        }
        return agentLine(
            reason: reason, message: what, why: laterLines(of: error), next: commands.first, code: code)
    }

    /// The one JSON line every error under an agent is. `next` is a command
    /// the agent may run itself, so it never needs you.
    static func agentLine(
        reason: String, message: String, why: [String] = [], next: String?, code: Int32
    ) -> String {
        var fields = [
            "\"status\":\"error\"", "\"reason\":\(jsonString(reason))", "\"message\":\(jsonString(message))",
        ]
        if why.isEmpty == false { fields.append("\"why\":[\(why.map(jsonString).joined(separator: ","))]") }
        if let next { fields.append("\"next\":{\"command\":\(jsonString(next)),\"needs_you\":false}") }
        fields.append("\"exit\":\(code)")
        return DisplayedText.escapeJSONScalars("{" + fields.joined(separator: ",") + "}") + "\n"
    }

    static func jsonString(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }

    /// `rv <the subcommands typed> --help`: the deepest command words the
    /// person typed before the first option or operand that is no command.
    static func helpCommand(_ arguments: [String]) -> String {
        var words: [String] = []
        var command: ParsableCommand.Type = RV.self
        for word in arguments where word.hasPrefix("-") == false {
            guard let next = command.configuration.subcommands.first(where: {
                $0._commandName == word || $0.configuration.aliases.contains(word)
            }) else { break }
            words.append(word)
            command = next
        }
        return ([CommandVocabulary.program] + words + ["--help"]).joined(separator: " ")
    }

    /// `rv <path to command> --help`, from rv's own tree of commands; nil
    /// for a command that is not in it.
    static func helpCommand(for command: any ParsableCommand.Type) -> String? {
        func path(from parent: any ParsableCommand.Type) -> [String]? {
            if parent == command { return [] }
            for child in parent.configuration.subcommands {
                if let rest = path(from: child) { return [child._commandName] + rest }
            }
            return nil
        }
        return path(from: RV.self).map {
            ([CommandVocabulary.program] + $0 + ["--help"]).joined(separator: " ")
        }
    }

    /// ArgumentParser's message as one sentence: a capital first letter
    /// (rv's own messages start with a command and keep its case), one
    /// closing stop, no "Error: " lead.
    static func sentence(_ text: String, capitalized: Bool = true) -> String {
        var line = firstLine(text).trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("Error: ") { line.removeFirst("Error: ".count) }
        guard let first = line.first else { return line }
        if capitalized { line = first.uppercased() + line.dropFirst() }
        if let last = line.last, ".?!".contains(last) == false { line += "." }
        return line
    }

    private static func firstLine(_ text: String) -> String {
        String(text.split(separator: "\n", omittingEmptySubsequences: true).first ?? "")
    }
}
