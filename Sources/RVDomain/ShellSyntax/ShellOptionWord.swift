/// One word of a shell's options before its script or `-c` text.
package struct ShellOptionWord {
    /// `-c` is among its letters: the first word after the options is
    /// commands.
    package var takesCommands = false
    /// Separate words its options take (`-euo pipefail`, `-O extglob`).
    package var values = 0

    /// Reads `-euo`, `+e` or `-lc`. A shell starts to read commands at `+c`
    /// as at `-c`, and each `o` or `O` takes a word of its own; in zsh the
    /// rest of the word after `o` is that value. Nil when `word` is no
    /// option.
    package init?(_ word: String, zsh: Bool) {
        guard word.hasPrefix("-") || word.hasPrefix("+"), word.count > 1 else { return nil }
        if word.hasPrefix("--") {
            values = word == "--rcfile" || word == "--init-file" ? 1 : 0
            return
        }
        let letters = word.dropFirst()
        for (offset, letter) in letters.enumerated() {
            if letter == "c" { takesCommands = true }
            if zsh, letter == "o" {
                if offset + 1 == letters.count { values = 1 }
                return
            }
            if letter == "o" || (letter == "O" && zsh == false) { values += 1 }
        }
    }
}
