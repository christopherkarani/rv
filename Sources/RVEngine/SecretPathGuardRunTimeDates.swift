/// A date the shell prints at run time inside a name rv's readers read:
/// `tail ~/.config/rv/decisions/$(date -u +%F).jsonl`. The `$(date …)`
/// prints only digits and `-_.:` when its one format holds only numeric
/// fields, so the name it builds is a name of that shape, never `..`, a
/// `/` or a word that holds a key. Split from `SecretPathGuardRVLogs.swift`.
extension SecretPathGuard {
    /// `view` with each `$(date [-u] +FORMAT)` whose format prints only
    /// digits and `-_.:` written as a run of `0` of the same length.
    /// Anything else in the substitution (`-d`, `-r FILE`, a second
    /// command, a field that prints letters) leaves it as written.
    static func writingRunTimeDates(_ view: String) -> String {
        let opener = Array("$(date")
        guard view.contains("$(date") else { return view }
        var chars = Array(view)
        var index = 0
        while index + opener.count <= chars.count {
            guard Array(chars[index..<(index + opener.count)]) == opener,
                  let close = chars[(index + opener.count)...].firstIndex(of: ")"),
                  printsOnlyDigits(String(chars[(index + opener.count)..<close]))
            else {
                index += 1
                continue
            }
            for spot in index...close { chars[spot] = "0" }
            index = close + 1
        }
        return String(chars)
    }

    /// `original` with a blank wherever `read` blanked what `dated` held:
    /// the three are the same length, `dated` being `original` with its
    /// run-time dates written out.
    static func keepingBlanks(of read: String, from dated: String, in original: String) -> String {
        let read = Array(read)
        let dated = Array(dated)
        var out = Array(original)
        guard read.count == out.count, dated.count == out.count else { return original }
        for index in out.indices where read[index] == " " && dated[index] != " " {
            out[index] = " "
        }
        return String(out)
    }

    /// Format fields that print only digits.
    private static let numericDateFields: Set<Character> = ["F", "Y", "m", "d", "y", "j", "H", "M", "S", "s", "u", "w", "V", "G", "C"]

    /// The words after `date`: optional `-u`, then one `+FORMAT` (plain or
    /// in matching quotes) of numeric fields, digits and `-_.:`.
    private static func printsOnlyDigits(_ arguments: String) -> Bool {
        guard arguments.first == " " else { return false }
        var format = false
        for word in arguments.split(separator: " ") {
            if ["-u", "--utc", "--universal"].contains(word) { continue }
            var text = word
            if let quote = text.first, quote == "'" || quote == "\"" {
                guard text.count >= 2, text.last == quote else { return false }
                text = text.dropFirst().dropLast()
            }
            guard format == false, text.first == "+" else { return false }
            var spec = text.dropFirst()
            guard spec.isEmpty == false else { return false }
            while let char = spec.first {
                spec = spec.dropFirst()
                if char == "%" {
                    guard let field = spec.first, numericDateFields.contains(field) else { return false }
                    spec = spec.dropFirst()
                } else if char.isASCII == false || (char.isNumber == false && "-_.:".contains(char) == false) {
                    return false
                }
            }
            format = true
        }
        return format
    }
}
