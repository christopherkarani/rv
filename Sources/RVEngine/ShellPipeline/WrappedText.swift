import RVDomain

/// Text a command hands to another shell that rv must judge on its own.
///
/// The readers of the written command pair quotes without knowing comments,
/// so rv respells a command whose comment could lose them
/// (`resolvingQuotesForReaders`), and they see a quoted word (`git "push"`)
/// without its quotes. The text of a wrapper (`bash -c '"git" reset --hard
/// # note'`, `echo '…' | sh`) never went through that, and its quoted word
/// hid the rule. Judged as a command of its own, it is read like any other.
/// Text with neither a quote beside a `#` nor a quoted plain word is read
/// right already and costs nothing here.
enum WrappedText {
    static func mayHold(_ text: String) -> Bool {
        needsReading(text) || text.utf8.contains(UInt8(ascii: "-")) && text.contains("time")
    }

    private static func needsReading(_ text: String) -> Bool {
        var hash = false
        var quote = false
        // The quote that opened a run of plain word characters.
        var opened: UInt8?
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "#"):
                hash = true
                opened = nil
            case UInt8(ascii: "'"), UInt8(ascii: "\""):
                if opened == byte { return true }
                quote = true
                opened = byte
            case UInt8(ascii: "\\"):
                quote = true
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                continue
            default:
                opened = nil
            }
            if hash, quote { return true }
        }
        return false
    }

    /// The text `command` runs through its wrappers, when it needs reading
    /// on its own, and whether a wrapper runs it in another folder. A
    /// wrapper rv cannot read stops the written command already.
    static func run(by command: String) -> (text: String, movesFolder: Bool)? {
        guard needsReading(command) else { return nil } // mutate:skip: a shortcut, the unwrapped text is checked below
        let outcome = ShellPipeline.unwrap(
            command, workingDirectory: nil, budget: .default, depth: 0, layers: [], splitChains: false)
        guard case .complete(let unwrapped) = outcome, unwrapped.layers.isEmpty == false,
              unwrapped.command.rawValue != command, needsReading(unwrapped.command.rawValue)
        else { return nil }
        // A quote inside its comment would pair with one on a later line.
        return (resolvingQuotesForReaders(unwrapped.command).rawValue, unwrapped.workingDirectory != nil)
    }

    /// `: > FILE` for `time -o FILE …` (`>>` with `-a`): time writes its
    /// report there. Nil when it names no file.
    static func timeOutput(_ simple: ShellSyntax.SimpleCommand, source: (Range<Int>) -> String?) -> String? {
        guard let head = simple.words.first?.staticText, basename(unescapeBackslashPairs(head)) == "time" else { return nil }
        var file: String?
        var appends = false
        var index = 1
        while index < simple.words.count, let option = simple.words[index].staticText ?? prefix(of: simple.words[index], source),
              option.hasPrefix("-"), option != "--"
        {
            let next = index + 1 < simple.words.count ? source(simple.words[index + 1].span.utf8) : nil
            if option.hasPrefix("--") {
                let name = String(option.prefix { $0 != "=" })
                if name.count > 2, "--append".hasPrefix(name) { appends = true }
                if name.count > 2, "--output".hasPrefix(name) {
                    file = option.contains("=") ? String((source(simple.words[index].span.utf8) ?? option).drop { $0 != "=" }.dropFirst()) : next
                    if option.contains("=") == false { index += 1 }
                } else if name.count > 2, "--format".hasPrefix(name), option.contains("=") == false {
                    index += 1
                }
            } else {
                var letters = option.dropFirst()
                while let letter = letters.popFirst() {
                    if letter == "a" { appends = true }
                    guard letter == "o" || letter == "f" else { continue }
                    if letter == "o" { file = letters.isEmpty ? next : String(letters) }
                    if letters.isEmpty { index += 1 }
                    break
                }
            }
            index += 1
        }
        return file.map { ": \(appends ? ">>" : ">") \($0)" }
    }

    /// A word that holds more than static text (`-o$HOME/x`), as written.
    private static func prefix(of word: ShellSyntax.Word, _ source: (Range<Int>) -> String?) -> String? {
        source(word.span.utf8)
    }
}
