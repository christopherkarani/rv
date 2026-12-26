import Foundation

/// Whether text after a heredoc runs a file the heredoc's header line
/// writes (`cat > ~/x/run.sh <<'EOF'` … `bash ~/x/run.sh`, `chmod +x
/// run.sh && ./run.sh`, `. run.sh`, `python3 x.py`). A file is the same
/// when its spelling, without a leading `./`, or its last name matches:
/// erring wide only reads a body as commands. It runs when it heads a
/// command (after any launcher such as `nohup`, `env`, `sudo`) or is an
/// operand of a shell or interpreter.
func runsWrittenFile(header: String, after: String) -> Bool {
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
            if words[(index + 1)...].contains(where: same) { return true }
        }
    }
    return feedsWrittenFile(after, same: same) || launchesWrittenFile(after, same: same)
}

/// The same handed to a shell or interpreter on its input (`cat run.sh |
/// sh`, `sed 1d run.sh | bash -s`): one command names the file and one
/// reads its program from stdin. They need not be one pipeline: reading
/// the body as commands only tightens.
private func feedsWrittenFile(_ text: String, same: (String) -> Bool) -> Bool {
    guard text.contains("|") else { return false }
    var names = false
    var reads = false
    for segment in splitSegments(text) {
        let words = ShellPipeline.tokenize(segment).filter { $0.isNewline == false }.map(\.lexeme)
        names = names || words.contains { same(String($0.drop { $0 == "<" })) }
        guard let runner = words.firstIndex(where: {
            let name = basename($0)
            return (runnerWords.contains(name) && name != "source" && name != "." && name != "eval") || name.hasPrefix("python")
        }), words[..<runner].allSatisfy({ launcherWords.contains(basename($0)) || $0.hasPrefix("-") || $0.contains("=") })
        else { continue }
        reads = reads || words[(runner + 1)...].allSatisfy { $0.hasPrefix("-") }
    }
    return names && reads
}

/// The same behind a launcher's own words (`timeout 30 bash run.sh`, `nice
/// -n 10 ./run.sh`), in a shell's text (`bash -c './run.sh'`) or behind
/// `xargs -n 1`.
private func launchesWrittenFile(_ text: String, same: (String) -> Bool) -> Bool {
    var launched = launchedCommandHeads(text)
    for _ in 0...maxNestedXargs {
        var fed: [LaunchedCommand] = []
        for command in launched {
            // Past what rv follows, it may run any file.
            if command.truncated || same(command.head) { return true }
            let operands = Array(command.guardArgv.dropFirst())
            let head = commandName(command.head)
            if runnerWords.contains(head) || head.hasPrefix("python"), operands.contains(where: same) { return true }
            if isXargsName(head) { fed += launchedCommandHeads(argv: xargsCommandWords(operands), depth: 1) }
        }
        if fed.isEmpty { return false }
        launched = fed
    }
    return true
}

/// The command in the words after `xargs`; all of them from an option rv
/// does not know on.
private func xargsCommandWords(_ words: [String]) -> [String] {
    var index = 0
    while index < words.count, words[index].hasPrefix("-"), words[index] != "-" {
        let word = words[index]
        if word == "--" { return Array(words[(index + 1)...]) }
        let next = index + 1 < words.count ? words[index + 1] : nil
        guard let step = word.hasPrefix("--") ? xargsLongOption(word, next: next) : xargsShortCluster(word, next: next)
        else { break }
        index += step.width
    }
    return Array(words[min(index, words.count)...])
}

/// Whether python is the only thing that runs the file the header writes
/// (`cat > show.py <<'EOF' … EOF` then `python3 show.py rec/a.jsonl`):
/// every later command that names the file starts with a `python` word,
/// with no launcher, assignment or other runner before it. The file run
/// as a program of its own (`./show.py`), by a shell or by another runner
/// is not. Nothing later may name it another way either: no glob,
/// expansion or substitution (`sh s*.py`), and no shell, `source`, `.`,
/// `eval`, launcher or copier as a command of its own (`cat show.py | sh`).
func runsWrittenFileOnlyWithPython(header: String, after: String) -> Bool {
    let written = headerWriteTargets(header)
    guard written.isEmpty == false,
          after.contains(where: { "*?[{$`<".contains($0) }) == false
    else { return false }
    let names = Set(written.map { $0.split(separator: "/").last.map(String.init) ?? $0 })
    var ran = false
    for segment in splitSegments(after) {
        let words = ShellPipeline.tokenize(segment).filter { $0.isNewline == false }.map(\.lexeme)
        let mentions = words.contains { word in
            let spelled = trimmedDotSlash(word)
            return names.contains(spelled.split(separator: "/").last.map(String.init) ?? spelled)
        }
        if let head = words.first, writtenScriptIndirectRunners.contains(commandBaseName(head)) { return false }
        guard mentions else { continue }
        guard let first = words.first, first.hasPrefix("python"), first.contains("/") == false,
              first.dropFirst("python".count).allSatisfy({ $0.isNumber || $0 == "." })
        else { return false }
        ran = true
    }
    return ran
}

/// Commands that may run, or hand on, a file they are not given by name.
private let writtenScriptIndirectRunners: Set<String> = [
    "sh", "bash", "zsh", "dash", "ksh", "fish", "csh", "tcsh", "source", ".", "eval", "exec", "xargs",
    "cp", "mv", "ln", "install", "rsync", "ditto", "tar", "find", "env", "sudo", "nohup", "command",
    "perl", "ruby", "node", "osascript", "open", "chmod",
]

private func commandBaseName(_ word: String) -> String {
    word.split(separator: "/").last.map(String.init) ?? word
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
