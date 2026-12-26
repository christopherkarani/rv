import RVDomain

/// Whether `command` is a `jq`, `gojq` or `gh api` that only reads: run by
/// its plain name, with no assignment, no program on the line that may run
/// what it prints (`mayRunItsInput`), and every operand holding a brace,
/// glob, quote, blank or expansion written in single quotes on `line`.
/// None of the three can run a command or write a file: a filter's `{name,
/// id}` and `.steps[]` are jq's own object and iterator, never words a shell
/// spells out. Its operands are then data to it, as an `awk` program's are
/// (`awkOnlyReads`): their literal words are still read (`jq -r '"claude
/// mcp add x"'`).
func jqOnlyReads(_ command: LaunchedCommand, line: String?, launched: [LaunchedCommand]) -> Bool {
    guard let line, command.headIsDynamic == false, command.speculative == false, command.truncated == false,
          command.launchers.isEmpty, command.assignments.isEmpty
    else { return false }
    let head = foldedWord(command.head)
    let words = Array(command.guardArgv.dropFirst())
    switch head {
    case "jq", "gojq": break
    case "gh" where words.first == "api": break
    default: return false
    }
    guard launched.contains(where: mayRunItsInput) == false else { return false }
    return words.allSatisfy { word in
        guard word.contains(where: { shellSpelled.contains($0) || $0.isWhitespace }) else { return true }
        let quoted = "'" + word + "'"
        let copies = line.occurrences(of: quoted)
        return word.contains("'") == false && copies > 0 && line.occurrences(of: word) == copies
    }
}

/// A shell or another program that reads command lines (`| sh`, `| at now`),
/// or one rv cannot name.
private func mayRunItsInput(_ command: LaunchedCommand) -> Bool {
    let name = commandName(foldedWord(command.head))
    return command.headIsDynamic || command.truncated || consumerPrograms.contains(name)
        || ["at", "batch", "busybox", "crontab", "eval", "ssh", "toybox"].contains(name)
}

/// Characters a shell may turn into other words, or that quote them.
private let shellSpelled: Set<Character> = ["{", "}", "[", "]", "*", "?", "$", "`", "\\", "\"", "'", "(", ")", "|", ";", "&", "<", ">", "~"]

private extension String {
    func occurrences(of needle: String) -> Int {
        guard needle.isEmpty == false else { return 0 }
        var count = 0
        var rest = self[...]
        while let found = rest.firstRange(of: needle) {
            count += 1
            rest = rest[found.upperBound...]
        }
        return count
    }
}
