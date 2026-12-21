import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVTheme
import Synchronization

/// The one look's error for a command that keeps its own exit code
/// (docs/cli-style.md#errors): `✕ What happened.` in bold, a blank line, a
/// grey label, then each way out indented four in blue. Usage mistakes
/// throw `CLIUsageError` instead; this is for every other refusal.
enum CLIErrorLine {
    /// The error as text, every line ending in a newline. `what` becomes
    /// one sentence: a capital first letter and a closing stop. `detail`
    /// lines (why, what was left alone) sit grey under a blank line, each a
    /// sentence, before the label and the ways out.
    static func text(
        _ what: String, label: String? = nil, commands: [String] = [], detail: [String] = [], ink: Ink = stderrInk
    ) -> String {
        guard detail.isEmpty == false else {
            return Screen([.error(sentence(what), label: label, commands: commands)]).render(ink)
        }
        var blocks: [Screen.Block] = [.error(sentence(what)), .gap]
        blocks += detail.map { .note(sentence($0)) }
        if commands.isEmpty == false {
            blocks.append(.gap)
            if let label { blocks.append(.note(label)) }
            blocks += commands.map { .raw("    " + ink.command($0)) }
        }
        return Screen(blocks).render(ink)
    }

    /// Colour only when `rv` itself started on a terminal's stderr
    /// (`CLIErrorRender.main` says so once): a pipe, a captured run and a
    /// test that calls a command's code directly get the same words with no
    /// escapes.
    static var stderrInk: Ink {
        guard CLIProcess.context?.output == nil, terminalColor.withLock({ $0 }) else {
            return Ink(Palette(for: ColorCapability(colorsEnabled: false)))
        }
        return Ink(BoxInk.palette(isTerminal: isatty(STDERR_FILENO) == 1, environment: CLIProcess.environment()))
    }

    private static let terminalColor = Mutex(false)

    /// Called once by `CLIErrorRender.main`, before the command runs.
    static func useTerminalColor(_ on: Bool) {
        terminalColor.withLock { $0 = on }
    }

    /// A capital first letter and, on a one-line text, one closing stop;
    /// the rest unchanged. A text that opens with a name written lower
    /// case (`rv`, `rvd`, a path, a flag, a file name) keeps it as it is.
    /// A text that already carries the ✕ mark loses it: the error block
    /// draws the one mark.
    static func sentence(_ text: String) -> String {
        var line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let mark = CommandVocabulary.Glyph.stopped.rawValue + " "
        while line.hasPrefix(mark) { line = String(line.dropFirst(mark.count)) }
        guard let first = line.first else { return line }
        let word = line.prefix { $0.isWhitespace == false && $0 != ":" && $0 != "," && $0 != ";" }
        let name = ["rv", "rvd", "rv's", "rvd's"].contains(word) || "/~-.".contains(first)
            || word.dropLast().contains(".")
        if name == false { line = first.uppercased() + line.dropFirst() }
        if line.contains("\n") == false, let last = line.last, ".?!".contains(last) == false { line += "." }
        return line
    }
}

extension CommandContext {
    /// Writes the error to stderr and exits with `exitCode`.
    static func failError(
        _ what: String, label: String? = nil, commands: [String] = [], detail: [String] = [], exitCode: Int32 = 1
    ) throws -> Never {
        writeStderr(CLIErrorLine.text(what, label: label, commands: commands, detail: detail))
        throw ExitCode(exitCode)
    }

    func failError(
        _ what: String, label: String? = nil, commands: [String] = [], detail: [String] = [], exitCode: Int32 = 1
    ) throws -> Never {
        try Self.failError(what, label: label, commands: commands, detail: detail, exitCode: exitCode)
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
