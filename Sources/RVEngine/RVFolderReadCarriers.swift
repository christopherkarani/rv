import Foundation
import RVDomain

/// How far rv's own-folder relaxations reach for one command.
///
/// - `none`: a carrier is present (`RVFolderReadGate.carrier(in:)`); the
///   command is scanned as typed.
/// - `older`: no carrier, but the gate refuses: only the relaxations rv
///   shipped in build 35 (5f7cb066) apply: rv-log and listing blanking for
///   the names and readers of then, the `cd` region, pack fix 4 for a bare
///   `rv`, the visible-operand rule and the program-log shell parts.
/// - `all`: the gate passes and no carrier is present: every relaxation,
///   including the ones added on 22 Dec 2026 (run-time date log names,
///   box-folder reads, loops over rv's folders, path-head readers, the new
///   reader heads, find grouping and readers after a `cd`).
public enum RVFolderReadRelaxation: Sendable, Equatable {
    case none, older, all
}

extension RVFolderReadGate {
    /// The relaxation `command`, the raw command an agent wrote, may have.
    public static func relaxation(_ command: String) -> RVFolderReadRelaxation {
        if carrier(in: command) { return .none }
        return allows(command) ? .all : .older
    }

    /// Whether `command` holds a word that may bring a blanked rv-folder
    /// name, or rv's verdict text, back into a read or a shell: `$_`,
    /// `$OLDPWD`, `~-`, `~+`, `cd -`, `pushd`/`popd`, `read`, `mapfile`,
    /// `readarray`, `xargs`, `printf -v`, `eval`, `source`, `.`, `exec`
    /// with a program, `trap`, `fc`, zsh `functions[…]`/`aliases[…]`, an
    /// alias or function definition, a name the shell reads to place
    /// things set or exported (`HOME`, `PATH`, `CDPATH`, `IFS`, `OLDPWD`,
    /// `PWD`, `ENV`, `BASH_ENV`, `ZDOTDIR`), a process substitution, a
    /// substitution whose text holds `$_`, an rv-folder path, `~` or
    /// `HOME`, a `${…}` edit of a name set from an rv-folder word, or
    /// `rv test|why|explain` output piped or written anywhere but the
    /// reader list. Text it cannot parse counts as a carrier.
    public static func carrier(in command: String) -> Bool {
        carrier(in: command, depth: 0)
    }

    /// Whether `command` runs `rv test|why|explain` (any rv-named or
    /// expanded head) and carries its words or verdict text on
    /// (`carrier(in:)`), as `rv why 'rm -rf ~' | $SHELL` does. The words rv
    /// reads are then a command, and only the whole line shows it: the rv
    /// part read alone has no carrier and reads them as data.
    public static func carriesRVVerdict(_ command: String) -> Bool {
        guard let (commands, _) = RVFolderReadLexer.tolerantCommands(command) else { return true }
        let runsRV = commands.contains { simple in
            let words = simple.words.drop(while: { assignment($0) != nil })
            guard let head = words.first, isRVHead(head), let verb = words.dropFirst().first else { return false }
            return rvVerdictVerbs.contains(verb.text)
        }
        return runsRV && carrier(in: command)
    }

    private static func carrier(in command: String, depth: Int) -> Bool {
        guard depth < 6 else { return true }
        let lowered = command.lowercased()
        guard ["functions[", "aliases[", "builtins[", "commands[", "dis_functions[", "galiases["]
            .allSatisfy({ lowered.contains($0) == false }),
            let (commands, findings) = RVFolderReadLexer.tolerantCommands(command)
        else { return true }
        for inner in findings.substitutions {
            if substitutionCarries(inner) || carrier(in: inner, depth: depth + 1) { return true }
        }
        for body in findings.expandingBodies where body.contains("$") || body.contains("`") {
            if substitutionCarries(body) || body.contains("OLDPWD") { return true }
        }
        var rvNamed: Set<String> = ["_", "OLDPWD"]
        for simple in commands {
            if commandCarries(simple, rvNamed: &rvNamed, depth: depth) { return true }
        }
        if findings.editedNames.isDisjoint(with: rvNamed) == false { return true }
        return rvVerdictReachesOtherProgram(commands)
    }

    /// A substitution's text that names `$_`, rv's folder, `~` or `HOME`.
    private static func substitutionCarries(_ text: String) -> Bool {
        ["$_", "${_", ".config/rv", "~", "HOME", "XDG_CONFIG"].contains(where: text.contains)
    }

    /// Names the shell, a login or `cd` reads to place or run things.
    private static let placingNames: Set<String> = [
        "HOME", "PATH", "CDPATH", "IFS", "OLDPWD", "PWD", "ENV", "BASH_ENV", "ZDOTDIR", "path", "cdpath", "_",
    ]

    /// Heads that read names back, run text as commands, or move a name.
    private static let carrierHeads: Set<String> = [
        "read", "mapfile", "readarray", "xargs", "parallel", "eval", "source", ".", "pushd", "popd", "alias",
        "function", "trap", "fc", "hash", "enable", "autoload", "zmodload",
    ]

    /// Words that set, export or declare the names that follow them.
    private static let declaringHeads: Set<String> = [
        "export", "declare", "typeset", "local", "readonly", "unset", "integer", "float",
    ]

    /// Heads that run the program named after their own options.
    private static let wrappers: Set<String> = [
        "nice", "nohup", "command", "builtin", "time", "env", "sudo", "stdbuf", "ionice", "timeout",
        "caffeinate", "busybox", "noglob", "!", "do", "then", "else", "elif", "if", "while", "until", "{",
    ]

    private static func commandCarries(
        _ simple: RVFolderReadLexer.SimpleCommand, rvNamed: inout Set<String>, depth: Int
    ) -> Bool {
        var words = simple.words[...]
        while let first = words.first {
            if let (name, value) = assignment(first) {
                if placingNames.contains(name) { return true }
                if namesRVFolder(value) { rvNamed.insert(name) }
                words = words.dropFirst()
                continue
            }
            guard first.quoted == false, first.expands == false else { break }
            let head = PathText.lastComponent(first.text)
            if head == "exec" {
                // `exec </dev/null` only moves descriptors; `exec prog`
                // runs a program in this shell's place.
                if words.count > 1 { return true }
                return simple.redirects.contains { redirect in
                    redirect.kind != .duplicate && redirect.target.text != "/dev/null"
                }
            }
            guard wrappers.contains(head) else { break }
            words = words.dropFirst()
            // A wrapper's own options and counts (`nice -n 10`, `timeout 9`).
            while let option = words.first, option.quoted == false,
                  option.text.hasPrefix("-") || option.text.first?.isNumber == true
            {
                words = words.dropFirst()
            }
        }
        guard let head = words.first else { return false }
        let program = head.quoted || head.expands ? head.text : PathText.lastComponent(head.text)
        let operands = words.dropFirst().map(\.text)
        if carrierHeads.contains(program) { return true }
        switch program {
        case "cd":
            return operands.contains("-")
        case "printf":
            return operands.contains(where: { $0.hasPrefix("-v") })
        case "for", "select":
            guard let name = operands.first else { return false }
            if placingNames.contains(name) { return true }
            if operands.dropFirst(2).contains(where: namesRVFolder) { rvNamed.insert(name) }
            return false
        case "sh", "bash", "zsh", "dash", "ksh", "fish":
            // A script given inline is read with the same eyes.
            guard let flag = operands.firstIndex(where: { $0.hasPrefix("-") && $0.contains("c") }),
                  flag + 1 < operands.count
            else { return false }
            return carrier(in: operands[flag + 1], depth: depth + 1)
        default:
            break
        }
        if declaringHeads.contains(program) {
            return operands.contains { operand in
                let name = String(operand.prefix(while: { $0 != "=" && $0 != "[" }))
                if operand.contains("="), namesRVFolder(String(operand.drop(while: { $0 != "=" }).dropFirst())) {
                    rvNamed.insert(name)
                }
                return placingNames.contains(name)
            }
        }
        return false
    }

    private static func assignment(_ word: RVFolderReadLexer.Word) -> (name: String, value: String)? {
        guard let equals = word.text.firstIndex(of: "="), equals != word.text.startIndex else { return nil }
        var name = String(word.text[..<equals])
        if name.hasSuffix("+") { name.removeLast() }
        name = String(name.prefix(while: { $0 != "[" }))
        guard let first = name.first, first.isLetter || first == "_",
              name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" })
        else { return nil }
        return (name, String(word.text[word.text.index(after: equals)...]))
    }

    /// A word that names rv's folder or starts from home.
    private static func namesRVFolder(_ value: String) -> Bool {
        value.contains(".config/rv") || value.hasPrefix("~") || value.contains("HOME") || value.contains("/rv/")
    }

    /// rv's verbs whose operand is danger text rv only judges (pack fix 4).
    private static let rvVerdictVerbs: Set<String> = ["test", "why", "explain"]

    /// Whether `rv test|why|explain` output goes anywhere but the terminal,
    /// `/dev/null` or a reader from the list (`pipeReaders`, in a form
    /// that only prints): `| nice sh`, `| timeout 9 bash`, `| $SHELL`,
    /// `> /tmp/x`.
    private static func rvVerdictReachesOtherProgram(_ commands: [RVFolderReadLexer.SimpleCommand]) -> Bool {
        var inVerdictPipe = false
        for simple in commands {
            // An array, not a slice: Swift 6.4.4 crashes optimizing the slice.
            let words = Array(simple.words.drop(while: { assignment($0) != nil }))
            if simple.piped == false { inVerdictPipe = false }
            if inVerdictPipe {
                if onlyPrints(words) == false { return true }
            } else {
                inVerdictPipe = startsVerdict(words)
            }
            if inVerdictPipe, simple.redirects.contains(where: writesAFile) { return true }
        }
        return false
    }

    /// A reader from the list, in a form that only prints.
    private static func onlyPrints(_ words: [RVFolderReadLexer.Word]) -> Bool {
        guard let head = words.first, let program = programName(head), pipeReaders.contains(program) else { return false }
        return operandsPass(program, words.dropFirst().map(\.text))
    }

    private static func startsVerdict(_ words: [RVFolderReadLexer.Word]) -> Bool {
        guard words.count > 1 else { return false }
        return isRVHead(words[0]) && rvVerdictVerbs.contains(words[1].text)
    }

    /// A head that may be rv: named rv or rv-cli at any path, or expanded.
    private static func isRVHead(_ head: RVFolderReadLexer.Word) -> Bool {
        if head.expands { return true }
        return ["rv", "rv-cli"].contains(PathText.lastComponent(head.text))
    }

    private static func writesAFile(_ redirect: RVFolderReadLexer.Redirect) -> Bool {
        switch redirect.kind {
        case .write:
            return ["/dev/null", "/dev/stdout", "/dev/stderr"].contains(redirect.target.text) == false
        case .duplicate:
            return redirect.target.text.allSatisfy({ $0.isNumber || $0 == "-" }) == false
        case .input, .hereString, .heredoc:
            return false
        }
    }
}
