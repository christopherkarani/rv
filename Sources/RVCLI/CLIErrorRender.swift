import ArgumentParser
import Foundation
import RVDomain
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
        let what = RV.message(for: error)
        let help = helpCommand(arguments)
        return ink.error(sentence(what.isEmpty ? firstLine(full) : what), label: "How to use it:", commands: [help])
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
