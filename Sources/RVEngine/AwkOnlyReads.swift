import Foundation
import RVDomain

/// Whether `command` is an `awk` that only reads: run by its plain name,
/// with no option but `-F` and `-v` (`-f`, gawk's `-e`, `-i`, `-l`, `-E`
/// and every other option count as running a program rv does not read),
/// and a program written in single quotes on `line` that neither runs a
/// command nor writes a file: no `system(…)`, no pipe to or from a command,
/// no `print … > file`, no gawk `@` (`@load`, `@include`, indirect calls),
/// and every string and regex literal closed (`awkCode`). Its operands are
/// then data to it, as `grep`'s are (`isNonExecutor`): `awk
/// '{gsub(/[ab]/,"*",k)}' f.txt` never runs `*`.
///
/// Single quotes are read from `line`, the text as written: the program's
/// text must appear there, and every place it does wrapped in single
/// quotes, so a text the shell rewrote (`"{a,"*"}"`) never passes and a
/// double-quoted or bare copy that the shell expands (`echo '$P'; awk "$P"`)
/// never passes for the quoted one.
func awkOnlyReads(_ command: LaunchedCommand, line: String?) -> Bool {
    guard let line, command.headIsDynamic == false, command.speculative == false, command.truncated == false,
          command.launchers.isEmpty
    else { return false }
    let head = foldedWord(command.head)
    guard head.contains("/") == false, commandName(command.head) == head, awkReaderNames.contains(head) else {
        return false
    }
    let words = Array(command.guardArgv.dropFirst())
    var index = 0
    while index < words.count {
        let word = words[index]
        if word == "--" {
            index += 1
            break
        }
        guard word.hasPrefix("-"), word.count > 1 else { break }
        if word == "-F" || word == "-v" {
            index += 2
        } else if word.hasPrefix("-F") || word.hasPrefix("-v") {
            index += 1
        } else {
            return false
        }
    }
    guard index < words.count else { return false }
    let program = words[index]
    guard program.isEmpty == false, program.contains("'") == false,
          occurrences(of: "'" + program + "'", in: line) > 0,
          occurrences(of: program, in: line) == occurrences(of: "'" + program + "'", in: line),
          let code = OpaqueExecution.awkCode(program), code.contains("@") == false,
          awkCodeCanSpawn(program) == false
    else { return false }
    return true
}

private let awkReaderNames: Set<String> = ["awk", "gawk", "mawk", "nawk"]

private func occurrences(of needle: String, in text: String) -> Int {
    text.components(separatedBy: needle).count - 1
}
