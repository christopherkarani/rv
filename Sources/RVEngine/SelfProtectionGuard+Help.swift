/// `rv <verb> --help` or `rv <verb> <sub> --help`: rv prints the help page
/// and runs nothing, so an agent may read how a guarded command works. Only
/// one or two plain lowercase command words come before the help flag: no
/// option (whose value the flag could be), no `--`, no positional a
/// passthrough command could capture (`rv allow-once mint rm x --help`
/// mints), and nothing a shell expands. Anything else stays judged.
func isHelpPageRequest(_ args: ArraySlice<String>) -> Bool {
    // `--all` after the help flag asks for the full page (`rv keys --help --all`).
    let args = args.last == "--all" ? args.dropLast() : args
    guard let last = args.last, last == "--help" || last == "-h" else { return false }
    let words = args.dropLast()
    guard (1...2).contains(words.count) else { return false }
    return words.allSatisfy { word in
        word.utf8.first.map { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) } == true
            && word.utf8.allSatisfy { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) || $0 == UInt8(ascii: "-") }
    }
}
