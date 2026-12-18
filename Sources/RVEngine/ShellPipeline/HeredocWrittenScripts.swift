import Foundation
import RVDomain

/// Whether text after a heredoc runs a file the heredoc's header line
/// writes (`cat > ~/x/run.sh <<'EOF'` … `bash ~/x/run.sh`, `chmod +x
/// run.sh && ./run.sh`, `. run.sh`, `python3 x.py`). A file is the same
/// when its spelling, without a leading `./`, or its last name matches:
/// erring wide only reads a body as commands. It runs when it heads a
/// command (after any launcher such as `nohup`, `env`, `sudo`) or is an
/// operand of a shell or interpreter.
///
/// A file only `python3`, `node` or `ruby` runs is that language, not
/// shell: with `body` given and a quoted delimiter, it reads as commands
/// only when the unwrap cannot judge it as that interpreter's program,
/// or judges that it writes or runs anything (`interpreterProgramIsInert`).
func runsWrittenFile(header: String, after: String, body: String? = nil, delimiterQuoted: Bool = false) -> Bool {
    let written = headerWriteTargets(header)
    guard written.isEmpty == false else { return false }
    func same(_ word: String) -> Bool {
        let spelled = trimmedDotSlash(word)
        guard spelled.isEmpty == false else { return false }
        let name = spelled.split(separator: "/").last.map(String.init) ?? spelled
        return written.contains { target in
            target == spelled || (target.split(separator: "/").last.map(String.init) ?? target) == name
        }
    }
    for segment in splitSegments(after) {
        let words = ShellPipeline.tokenize(segment).filter { $0.isNewline == false }.map(\.lexeme)
        var index = 0
        // Launchers and assignments before the command word.
        while index < words.count,
              launcherWords.contains(basename(words[index])) || words[index].hasPrefix("-")
                || (words[index].contains("=") && words[index].hasPrefix("=") == false) {
            index += 1
        }
        guard index < words.count else { continue }
        let head = basename(words[index])
        if same(words[index]) { return true }
        if runnerWords.contains(head) || head.hasPrefix("python") {
            guard words[(index + 1)...].contains(where: same) else { continue }
            guard let kind = inertProgramKind(head), let body, delimiterQuoted,
                  interpreterProgramIsInert(body, kind: kind)
            else { return true }
        }
    }
    return false
}

/// The interpreter a plain runner word names, when rv can judge a program
/// of it (`python3`, `python3.12`, `node`, `ruby`).
private func inertProgramKind(_ head: String) -> WrapperKind? {
    if head == "node" { return .node }
    if head == "ruby" { return .ruby }
    if head.hasPrefix("python"), head.dropFirst("python".count).allSatisfy({ $0.isNumber || $0 == "." }) {
        return .python
    }
    return nil
}

/// Whether `program`, fed to that interpreter, only reads and prints:
/// the unwrap judges it as such (`.notWrapper`), writing no file and
/// running nothing.
func interpreterProgramIsInert(_ program: String, kind: WrapperKind) -> Bool {
    let head = switch kind {
    case .node: "node -"
    case .ruby: "ruby -"
    default: "python3 -"
    }
    let delimiter = "RV_INERT_PROGRAM_END"
    guard program.contains(delimiter) == false else { return false }
    return peelExecutingSink("\(head) <<'\(delimiter)'\n\(program)\n\(delimiter)", workingDirectory: nil) == .notWrapper
}

private let launcherWords: Set<String> = [
    "nohup", "env", "sudo", "time", "nice", "timeout", "command", "exec", "xargs", "caffeinate", "stdbuf",
]

private let runnerWords: Set<String> = [
    "sh", "bash", "zsh", "dash", "ksh", "fish", "source", ".", "node", "ruby", "perl", "php", "osascript",
    "deno", "bun", "tsx", "lua", "Rscript", "swift", "pwsh", "eval",
]

private func trimmedDotSlash(_ word: String) -> String {
    var spelled = word
    while spelled.hasPrefix("./") { spelled.removeFirst(2) }
    return spelled
}

/// The words the header line's output redirects write to.
private func headerWriteTargets(_ header: String) -> [String] {
    var targets: [String] = []
    var pending = false
    for token in ShellPipeline.tokenize(header) {
        let word = token.lexeme
        if pending {
            pending = false
            targets.append(trimmedDotSlash(word))
            continue
        }
        guard token.isRedirectStructural, let last = word.lastIndex(of: ">") else { continue }
        var target = String(word[word.index(after: last)...])
        if target.hasPrefix("|") || target.hasPrefix("&") { target.removeFirst() }
        if target.isEmpty { pending = true } else if target.allSatisfy(\.isNumber) == false {
            targets.append(trimmedDotSlash(target))
        }
    }
    // `tee x.sh <<EOF`: the file operands of a `tee` head the header.
    let words = ShellPipeline.tokenize(header).map(\.lexeme)
    if let tee = words.firstIndex(where: { basename($0) == "tee" }) {
        targets += words[(tee + 1)...].filter { $0.hasPrefix("-") == false && $0.hasPrefix("<") == false }
            .map(trimmedDotSlash)
    }
    return targets
}
