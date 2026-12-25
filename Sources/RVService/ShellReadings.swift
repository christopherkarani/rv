/// How the shell reads one character of a command, for the scans that cut a
/// chain or look for a redirect. One reader for all of them: a quote that one
/// of them loses track of hides the commands after it.
enum ShellReading: Equatable {
    /// Unquoted: an operator here is an operator.
    case syntax
    /// Inside `"…"`: only `$` and a backtick still mean something, and a
    /// `$( … )` in it runs.
    case doubleQuoted
    /// Data: in `'…'` or `$'…'`, or after a backslash.
    case literal
    /// In a `#` comment. A quote here opens nothing. An interactive zsh
    /// reads the words, so a scan that must not miss one still looks here.
    case comment

    /// The reading of each of `scalars`. Scalars, not Characters: a
    /// combining mark or `\r\n` joins an operator to its neighbour in a
    /// Character, and the shell reads it alone.
    static func each(of scalars: [Unicode.Scalar]) -> [ShellReading] {
        var readings: [ShellReading] = []
        readings.reserveCapacity(scalars.count)
        // What is open around the scan: `"`, or a `(` from a `$(` inside one.
        var open: [Unicode.Scalar] = []
        func add(_ count: Int, _ reading: ShellReading) {
            for _ in 0..<min(count, scalars.count - readings.count) { readings.append(reading) }
        }
        while readings.count < scalars.count {
            let index = readings.count
            let scalar = scalars[index]
            let here: ShellReading = open.isEmpty ? .syntax : .doubleQuoted
            let inQuotes = open.last == "\""
            if scalar == "\\" {
                add(2, .literal)
            } else if scalar == "\"" {
                if inQuotes { open.removeLast() } else { open.append(scalar) }
                add(1, here)
            } else if scalar == "$", index + 1 < scalars.count, scalars[index + 1] == "(", open.isEmpty == false {
                open.append("(")
                add(2, here)
            } else if inQuotes {
                add(1, here)
            } else if scalar == "'" {
                // `$'…'` has escapes, `'…'` has none.
                let escapes = index > 0 && scalars[index - 1] == "$" && readings[index - 1] != .literal
                var end = index + 1
                while end < scalars.count, scalars[end] != "'" { end += escapes && scalars[end] == "\\" ? 2 : 1 }
                add(end - index + 1, .literal)
            } else if scalar == "#", startsWord(at: index, in: scalars, readings) {
                let end = scalars[index...].firstIndex(of: "\n") ?? scalars.count
                add(end - index, .comment)
            } else {
                if open.isEmpty == false {
                    if scalar == "(" { open.append(scalar) } else if scalar == ")" { open.removeLast() }
                }
                add(1, here)
            }
        }
        return readings
    }

    private static func startsWord(at index: Int, in scalars: [Unicode.Scalar], _ readings: [ShellReading]) -> Bool {
        guard index > 0 else { return true }
        return readings[index - 1] != .literal && " \t\n;&|()".unicodeScalars.contains(scalars[index - 1])
    }
}
