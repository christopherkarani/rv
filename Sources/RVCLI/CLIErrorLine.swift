import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVTheme

/// The one look's error for a command that keeps its own exit code
/// (docs/cli-style.md#errors): `✕ What happened.` in bold, a blank line, a
/// grey label, then each way out indented four in blue. Usage mistakes
/// throw `CLIUsageError` instead; this is for every other refusal.
enum CLIErrorLine {
    /// The error as text, every line ending in a newline. `what` becomes
    /// one sentence: a capital first letter and a closing stop.
    static func text(_ what: String, label: String? = nil, commands: [String] = [], ink: Ink = stderrInk) -> String {
        Screen([.error(sentence(what), label: label, commands: commands)]).render(ink)
    }

    /// Colour only when stderr is a person's terminal; a captured run
    /// (tests) and a pipe get the same words with no escapes.
    static var stderrInk: Ink {
        if CLIProcess.context?.output != nil { return Ink(Palette(for: ColorCapability(colorsEnabled: false))) }
        return Ink(BoxInk.palette(isTerminal: isatty(STDERR_FILENO) == 1, environment: CLIProcess.environment()))
    }

    /// A capital first letter and one closing stop; the rest unchanged.
    static func sentence(_ text: String) -> String {
        var line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = line.first else { return line }
        line = first.uppercased() + line.dropFirst()
        if let last = line.last, ".?!".contains(last) == false { line += "." }
        return line
    }
}

extension CommandContext {
    /// Writes the error to stderr and exits with `exitCode`.
    static func failError(
        _ what: String, label: String? = nil, commands: [String] = [], exitCode: Int32 = 1
    ) throws -> Never {
        writeStderr(CLIErrorLine.text(what, label: label, commands: commands))
        throw ExitCode(exitCode)
    }

    func failError(
        _ what: String, label: String? = nil, commands: [String] = [], exitCode: Int32 = 1
    ) throws -> Never {
        try Self.failError(what, label: label, commands: commands, exitCode: exitCode)
    }
}

/// A next step only the owner can take (docs/cli-style.md, the shape of a
/// screen): `> Words: command · you, with Touch ID`, with a grey `>` and
/// tail and the command in blue. Replaces "you type:" and
/// "(you, with Touch ID)".
enum OwnerNext {
    static func line(_ words: String, command: String, ink: Ink = Ink(Palette(for: ColorCapability(colorsEnabled: false)))) -> String {
        Screen([.next(words, command: command, owner: true)]).render(ink)
    }
}
