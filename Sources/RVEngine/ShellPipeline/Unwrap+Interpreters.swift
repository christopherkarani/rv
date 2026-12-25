import Foundation
import RVDomain

// Part of the single recursive unwrap; see `Unwrap.swift` for the
// recursion, budget, and `peel` dispatch.

// MARK: - Wrapper handlers (single Token-based implementations)

func shellKind(_ head: String) -> WrapperKind? {
    switch head {
    case "bash":
        return .bash
    case "sh":
        return .sh
    case "zsh":
        return .zsh
    case "rbash":
        return .bash
    case "dash", "ash", "ksh", "ksh93", "mksh", "yash", "fish", "csh", "tcsh":
        // They take `-c TEXT` and stdin as `sh` does.
        return .sh
    default:
        return nil
    }
}

func peelShell(
    _ tokens: [ShellPipeline.Token],
    kind: WrapperKind,
    workingDirectory: WorkingDirectory?
) -> Peel {
    peelShellCommandText(tokens, kind: kind, cwd: workingDirectory) ?? .notWrapper
}

/// The commands a shell takes as text: the first word after its options
/// when `-c` is among them (`-euo pipefail -c TEXT`, `-c -e TEXT`). Nil when
/// it takes none: a script file, or stdin.
func peelShellCommandText(_ words: [ShellPipeline.Token], kind: WrapperKind, cwd: WorkingDirectory?) -> Peel? {
    let tokens = droppingRedirectWords(words)
    var index = 1
    var takesCommands = false
    while index < tokens.count {
        let token = tokens[index].lexeme
        if token == "--" || token == "-" {
            index += 1
            break
        }
        if let value = attachedOptionValue(token, long: "--command") {
            return peelShellPayload(
                ShellPipeline.Token(lexeme: value, wasQuoted: tokens[index].wasQuoted),
                kind: kind,
                cwd: cwd
            )
        }
        guard let option = ShellOptionWord(token, zsh: kind == .zsh) else { break }
        if option.takesCommands || token == "--command" { takesCommands = true }
        index += 1 + option.values
    }
    guard takesCommands else { return index > tokens.count ? .limited(kind) : nil }
    guard index < tokens.count else { return .limited(kind) }
    return peelShellPayload(tokens[index], kind: kind, cwd: cwd)
}

/// `tokens` less its redirects (`bash 2>/dev/null -c TEXT`): the shell takes
/// those out, wherever they stand, before the program sees its words.
func droppingRedirectWords(_ tokens: [ShellPipeline.Token]) -> [ShellPipeline.Token] {
    var kept: [ShellPipeline.Token] = []
    var index = 0
    while index < tokens.count {
        let token = tokens[index]
        // `<(…)` is a word: the shell hands the program a file name.
        let isWord = (token.wasQuoted && token.isRedirectStructural == false)
            || token.lexeme.hasPrefix("<(") || token.lexeme.hasPrefix(">(")
        let redirect = isWord ? 0 : redirectWordCount(token.lexeme)
        if redirect == 0 { kept.append(token) }
        index += max(redirect, 1)
    }
    return kept
}

/// Unquoted, `$`, and `$'…'` `-c` payloads are uncertain. Fail-closed.
func peelShellPayload(
    _ token: ShellPipeline.Token,
    kind: WrapperKind,
    cwd: WorkingDirectory?
) -> Peel {
    if token.wasQuoted == false {
        return .limited(kind)
    }
    if token.lexeme.contains("$") || token.lexeme.contains("`") {
        return .limited(kind)
    }
    return .next(token.lexeme, kind, cwd)
}

/// `python3 -c`, `node -e`, `ruby -e`: every program its words give, read
/// as one. An option rv does not know that may hide a program limits.
func peelInterpreter(
    _ tokens: [ShellPipeline.Token],
    kind: WrapperKind,
    reader: InlineProgramReader,
    extract: (String) -> InterpreterExtract,
    workingDirectory: WorkingDirectory?
) -> Peel {
    let words = Array(droppingRedirectWords(tokens).dropFirst())
    let found = reader.programs(in: words.map(\.lexeme))
    if found.isUnreadable { return .limited(kind) }
    if found.programs.isEmpty { return .notWrapper }
    // Quoted text with no `$` is a captured program. Unquoted or expanding
    // text is an unknown inner program (never-slip), and so is a backtick
    // in the flag's own word.
    for program in found.programs
    where words[program.word].wasQuoted == false || program.text.contains("$")
        || (program.isAttached && program.text.contains("`"))
    {
        return .limited(kind)
    }
    let code = found.programs.map(\.text).joined(separator: "\n")
    return interpreterPeel(extract(code), kind: kind, cwd: workingDirectory)
}

func interpreterPeel(
    _ extract: InterpreterExtract,
    kind: WrapperKind,
    cwd: WorkingDirectory?
) -> Peel {
    switch extract {
    case .command(let inner):
        return .next(inner, kind, cwd)
    case .dataOnly:
        return .notWrapper
    case .limited:
        return .limited(kind)
    }
}

enum InterpreterExtract: Sendable, Equatable {
    case command(String)
    case dataOnly
    case limited
}

/// `code` with the first call matching `pattern` removed (name through its
/// balanced closing paren, or a backtick span). Nil when the call cannot be
/// delimited (or the pattern does not compile), so the caller fails closed.
private func removingFirstCall(_ code: String, pattern: String) -> String? {
    let found: Range<String.Index>?
    do {
        found = try EngineRegex.fixed(pattern).firstRange(in: code)
    } catch {
        // swallow: nil limits the unwrap, the same as an undelimited call
        return nil
    }
    guard let range = found else { return nil }
    if code[range].hasPrefix("`") {
        return code.replacingCharacters(in: range, with: " ")
    }
    var depth = 1
    var quote: Character?
    var index = range.upperBound
    while index < code.endIndex {
        let char = code[index]
        if let open = quote {
            if char == "\\" {
                index = code.index(after: index)
                if index == code.endIndex { return nil }
            } else if char == open {
                quote = nil
            }
        } else if char == "'" || char == "\"" {
            quote = char
        } else if char == "(" {
            depth += 1
        } else if char == ")" {
            depth -= 1
            if depth == 0 {
                return code.replacingCharacters(in: range.lowerBound...index, with: " ")
            }
        }
        index = code.index(after: index)
    }
    return nil
}

/// The extracted command when nothing else in `code` can spawn or write:
/// the first call is removed and the remainder runs the same checks, so a
/// second call (`os.system('ls'); os.execvp(...)`) limits instead of hiding.
private func extractedUnlessRemainder(
    _ command: String, code: String, pattern: String,
    remainderIsRisky: (String) -> Bool
) -> InterpreterExtract {
    guard let rest = removingFirstCall(code, pattern: pattern), remainderIsRisky(rest) == false else {
        return .limited
    }
    return .command(command)
}

func extractPython(_ code: String) -> InterpreterExtract {
    let folded = code.trimmingCharacters(in: .whitespacesAndNewlines)
    if folded.isEmpty { return .limited }
    if let command = pythonShellCommand(folded) {
        // Only the first call is extracted; a second one is unknown.
        return extractedUnlessRemainder(
            command, code: folded,
            pattern: #"(?:(?:__import__\s*\(\s*['"]\w+['"]\s*\)|\b\w+)\s*\.\s*)?\b(?:system|popen|remove|unlink|rmtree|run|call|Popen|check_call|check_output)\s*\("#
        ) { pythonCodeCanSpawn($0) || pythonFileWrites($0).paths.isEmpty == false || pythonFileWrites($0).opaque }
    }
    if pythonCodeCanSpawn(folded) {
        return .limited
    }
    let paths = pythonFileWrites(folded).paths
    return paths.isEmpty ? .dataOnly : .command(writeProxyCommand(paths))
}

private func pythonShellCommand(_ code: String) -> String? {
    if let command = callStringArgument(code, names: ["os.system", "os.popen"]) {
        return command
    }
    if let command = importOsSystem(code) {
        return command
    }
    if let command = subprocessCommand(code) {
        return command
    }
    if let path = callStringArgument(code, names: ["os.remove", "os.unlink"]) {
        return reconstructedRm(path)
    }
    if let path = callStringArgument(code, names: ["shutil.rmtree"]) {
        return reconstructedRm(path, recursive: true)
    }
    return nil
}

private func importOsSystem(_ code: String) -> String? {
    let markers = [#"__import__('os').system"#, #"__import__("os").system"#]
    for marker in markers {
        if let command = callStringArgument(code, names: [marker]) {
            return command
        }
    }
    return nil
}

private func subprocessCommand(_ code: String) -> String? {
    let names = [
        "subprocess.run", "subprocess.call", "subprocess.Popen",
        "subprocess.check_call", "subprocess.check_output",
    ]
    if let command = callStringArgument(code, names: names) {
        return command
    }
    return callStringListArgument(code, names: names)
}

func extractNode(_ code: String) -> InterpreterExtract {
    let folded = code.trimmingCharacters(in: .whitespacesAndNewlines)
    if folded.isEmpty { return .limited }
    if let command = nodeShellCommand(folded) {
        // Only the first call is extracted; a second one is unknown.
        return extractedUnlessRemainder(
            command, code: folded,
            pattern: #"(?:(?:require\s*\(\s*['"][\w:/]+['"]\s*\)|[\w$]+)\s*\.\s*)?\b(?:exec|execSync|unlinkSync|rmdirSync|rmSync|rm|unlink|rmdir)\s*\("#
        ) { nodeCodeCanSpawn($0) || nodeFileWrites($0).paths.isEmpty == false || nodeFileWrites($0).opaque }
    }
    if nodeCodeCanSpawn(folded) {
        return .limited
    }
    let paths = nodeFileWrites(folded).paths
    return paths.isEmpty ? .dataOnly : .command(writeProxyCommand(paths))
}

private func nodeShellCommand(_ code: String) -> String? {
    let execNames = [
        "require('child_process').execSync",
        "require(\"child_process\").execSync",
        "require('child_process').exec",
        "require(\"child_process\").exec",
        "require('node:child_process').execSync",
        "require(\"node:child_process\").execSync",
        "require('node:child_process').exec",
        "require(\"node:child_process\").exec",
        "child_process.execSync",
        "child_process.exec",
    ]
    if let command = callStringArgument(code, names: execNames) {
        return command
    }
    if let path = callStringArgument(code, names: ["fs.unlinkSync", "fs.rmdirSync"]) {
        return reconstructedRm(path)
    }
    if let path = callStringArgument(code, names: ["fs.rmSync", "fs.rm"]) {
        return reconstructedRm(path, recursive: code.contains("recursive"))
    }
    return nil
}

func extractRuby(_ code: String) -> InterpreterExtract {
    let folded = code.trimmingCharacters(in: .whitespacesAndNewlines)
    if folded.isEmpty { return .limited }
    if let command = rubyShellCommand(folded) {
        // Only the first call is extracted; a second one is unknown.
        return extractedUnlessRemainder(
            command, code: folded,
            pattern: #"(?:(?:\b[A-Z]\w*\s*\.\s*)?\b(?:system|exec|delete|unlink|rm_rf|remove_entry_secure)\s*\(|`[^`]*`)"#
        ) { rubyCodeCanSpawn($0) || rubyFileWrites($0).paths.isEmpty == false || rubyFileWrites($0).opaque }
    }
    if rubyCodeCanSpawn(folded) {
        return .limited
    }
    let paths = rubyFileWrites(folded).paths
    return paths.isEmpty ? .dataOnly : .command(writeProxyCommand(paths))
}

private func rubyShellCommand(_ code: String) -> String? {
    if let command = callStringArgument(code, names: ["system", "exec"]) {
        return command
    }
    if let path = callStringArgument(code, names: ["File.delete", "File.unlink"]) {
        return reconstructedRm(path)
    }
    if let path = callStringArgument(code, names: ["FileUtils.rm_rf", "FileUtils.remove_entry_secure"]) {
        return reconstructedRm(path, recursive: true)
    }
    if let command = rubyBacktickCommand(code) {
        return command
    }
    return nil
}

private func rubyBacktickCommand(_ code: String) -> String? {
    guard let start = code.firstIndex(of: "`") else { return nil }
    let innerStart = code.index(after: start)
    guard let end = code[innerStart...].firstIndex(of: "`") else { return nil }
    let command = String(code[innerStart..<end])
    return command.isEmpty ? nil : command
}

private func callStringArgument(_ code: String, names: [String]) -> String? {
    for name in names {
        guard let range = code.range(of: name) else { continue }
        var index = range.upperBound
        while index < code.endIndex, code[index].isWhitespace {
            index = code.index(after: index)
        }
        guard index < code.endIndex, code[index] == "(" else { continue }
        index = code.index(after: index)
        while index < code.endIndex, code[index].isWhitespace {
            index = code.index(after: index)
        }
        if let quoted = readQuotedLiteral(in: code, startingAt: index) {
            return quoted.value.isEmpty ? nil : quoted.value
        }
    }
    return nil
}

private func callStringListArgument(_ code: String, names: [String]) -> String? {
    for name in names {
        guard let range = code.range(of: name) else { continue }
        var index = range.upperBound
        while index < code.endIndex, code[index].isWhitespace {
            index = code.index(after: index)
        }
        guard index < code.endIndex, code[index] == "(" else { continue }
        index = code.index(after: index)
        while index < code.endIndex, code[index].isWhitespace {
            index = code.index(after: index)
        }
        guard index < code.endIndex, code[index] == "[" else { continue }
        index = code.index(after: index)
        var parts: [String] = []
        while index < code.endIndex {
            while index < code.endIndex, code[index].isWhitespace || code[index] == "," {
                index = code.index(after: index)
            }
            if index < code.endIndex, code[index] == "]" {
                break
            }
            guard let quoted = readQuotedLiteral(in: code, startingAt: index) else {
                return nil
            }
            parts.append(quoted.value)
            index = quoted.end
        }
        if parts.isEmpty == false {
            return parts.joined(separator: " ")
        }
    }
    return nil
}

private func readQuotedLiteral(
    in text: String,
    startingAt start: String.Index
) -> (value: String, end: String.Index)? {
    guard start < text.endIndex else { return nil }
    let quote = text[start]
    guard quote == "'" || quote == "\"" else { return nil }
    var index = text.index(after: start)
    var value = ""
    while index < text.endIndex {
        let character = text[index]
        if character == "\\" {
            let next = text.index(after: index)
            guard next < text.endIndex else { return nil }
            value.append(text[next])
            index = text.index(after: next)
            continue
        }
        if character == quote {
            return (value, text.index(after: index))
        }
        value.append(character)
        index = text.index(after: index)
    }
    return nil
}

private func reconstructedRm(_ path: String, recursive: Bool = false) -> String {
    let flags = recursive ? "-rf " : ""
    return "rm \(flags)\(quoteIfNeeded(path))"
}

private func quoteIfNeeded(_ value: String) -> String {
    if value.isEmpty { return "''" }
    if value.contains(where: { $0.isWhitespace || $0 == "'" }) {
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    return value
}
