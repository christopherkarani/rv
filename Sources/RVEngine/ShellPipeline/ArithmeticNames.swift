import Foundation
import RVDomain

/// Shell arithmetic (`$(( … ))`) reads a bare name's value as arithmetic
/// again: `L='a[$(cmd)]'; echo $((L+1))` runs `cmd`. An expansion is only
/// a number when every name in it holds one for sure.

/// The names `text` sets to a plain number before any other mention, and
/// mentions after that only as `$NAME`, `${NAME}` or inside `$(( … ))`:
/// `NAME=<digits>` (or `export`), `NAME=$(date +%s)`, or `for NAME in
/// <digits>…`, each a whole top-level command run in this shell (no pipe,
/// background, `&&`/`||` or group around it). A command with any word
/// that can set a name rv cannot see (`read`, `eval`, `source`, `declare`,
/// `let`, `printf -v`, …) has none.
func numericShellNames(_ text: String) -> Set<String> {
    guard text.contains("$(("), hidesAssignment(text) == false else { return [] }
    let chars = Array(text)
    let spans = arithmeticBodies(chars)
    var records: [String: [Int]] = [:]
    var dated: Set<String> = []
    // `NAME=$(( … ))` steps at any depth (`n=$((n+1))` in a poll loop):
    // the name's offset and the arithmetic body it reads.
    var steps: [(name: String, at: Int, body: String)] = []
    let (prefix, parts) = splitTopLevelWithGaps(text)
    var offset = prefix.count
    var depth = 0
    for (index, part) in parts.enumerated() {
        let start = offset
        offset += part.piece.count + part.gap.count
        let outside = depth == 0
        depth = max(0, depth + loopDepthChange(part.piece))
        let before = index == 0 ? "" : parts[index - 1].gap.filter { $0.isWhitespace == false }
        let after = part.gap.filter { $0.isWhitespace == false }
        guard before.isEmpty || before == ";" else { continue }
        let lead = part.piece.prefix(while: \.isWhitespace).count
        if after != "|", after != "&", let step = arithmeticStep(String(part.piece.dropFirst(lead))) {
            steps.append((step.name, start + lead, step.body))
            continue
        }
        guard outside else { continue }
        for (name, at, isDate) in numberAssignments(String(part.piece.dropFirst(lead)), loopsOK: true) {
            // A loop header is a command of its own; an assignment piped or
            // sent to the background sets nothing here.
            if part.piece.dropFirst(lead).hasPrefix("for") == false, after == "|" || after == "&" { continue }
            records[name, default: []].append(start + lead + at)
            if isDate { dated.insert(name) }
        }
    }
    // A `date` the command may redefine prints anything.
    let redefines = ["alias", "function", "date()", "date ()", "PATH="].contains { text.contains($0) }
    // A step keeps its name a number only while its body reads numbers
    // alone; drop steps (and so their names) until that holds for all.
    var candidates = Set(records.keys)
    while true {
        var numbers: Set<String> = []
        for name in candidates where redefines == false || dated.contains(name) == false {
            let positions = records[name, default: []] + steps.filter { $0.name == name }.map(\.at)
            let mentions = nameMentions(name, in: chars)
            guard let first = mentions.first, records[name, default: []].contains(first) else { continue }
            let allKnown = mentions.allSatisfy { at in
                if positions.contains(at) { return true }
                if spans.contains(where: { $0.contains(at) }) { return true }
                let before: Character? = at > 0 ? chars[at - 1] : nil
                let end = at + name.count
                let after: Character? = end < chars.count ? chars[end] : nil
                if before == "$", after.map({ ":[(".contains($0) }) != true { return true }
                return before == "{" && at > 1 && chars[at - 2] == "$" && after == "}"
            }
            if allKnown { numbers.insert(name) }
        }
        let broken = Set(steps.filter { numbers.contains($0.name) && arithmeticIsStatic($0.body, numbers: numbers) == false }
            .map(\.name))
        if broken.isEmpty, numbers == candidates { return numbers }
        let next = numbers.subtracting(broken)
        if next == candidates { return next }
        candidates = next
    }
}

/// `NAME=$(( … ))` as a whole piece: the name and the arithmetic body.
private func arithmeticStep(_ piece: String) -> (name: String, body: String)? {
    let trimmed = piece.trimmingCharacters(in: .whitespaces)
    let match: NSTextCheckingResult?
    do {
        match = try EngineRegex.arithmeticStep.firstMatch(in: trimmed)
    } catch {
        // swallow: no step is read, so its name is never taken for a number
        return nil
    }
    guard let match, let name = Range(match.range(at: 1), in: trimmed), let body = Range(match.range(at: 2), in: trimmed)
    else { return nil }
    let inner = Array("((" + trimmed[body] + "))")
    // The `))` that ends the piece must close the `$((` that opens it.
    guard closingParen(inner, open: 0) == inner.count - 1 else { return nil }
    return (String(trimmed[name]), String(trimmed[body]))
}

/// `command` with each name it sets once to a literal number written in
/// place inside its `$(( … ))` expansions (`L=5; sed -n "$((L+1))p" f`
/// reads `$((5+1))`), so a reader that sees one word alone (a sed script)
/// reads a number. Only names `numericShellNames` proves; the rest stay.
public func resolvingArithmeticLiterals(_ command: ShellCommand) -> ShellCommand {
    let raw = command.rawValue
    let numbers = numericShellNames(raw)
    guard numbers.isEmpty == false else { return command }
    var values: [String: String] = [:]
    for name in numbers {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        // A broken pattern leaves the name unresolved, as for any unproven name.
        let found: [NSTextCheckingResult]
        do {
            guard try EngineRegex(#"\bfor\s+"# + escaped + #"\b"#).firstMatch(in: raw) == nil else { continue }
            found = try EngineRegex(#"(?<![A-Za-z0-9_$])"# + escaped + #"=([0-9]+)(?![0-9])"#).matches(in: raw)
        } catch {
            continue
        }
        guard found.count == 1, raw.components(separatedBy: name + "=").count == 2,
              let range = Range(found[0].range(at: 1), in: raw)
        else { continue }
        values[name] = String(raw[range])
    }
    guard values.isEmpty == false else { return command }
    var chars = Array(raw)
    for span in arithmeticBodies(chars).reversed() {
        var body = String(chars[span])
        for (name, value) in values {
            // A kept name stays a name, which the reader does not take for a number.
            body = EngineRegex(
                #"\$?(?<![A-Za-z0-9_])"# + NSRegularExpression.escapedPattern(for: name) + #"(?![A-Za-z0-9_])"#
            ).replacingOrKeeping(in: body, with: NSRegularExpression.escapedTemplate(for: value))
        }
        chars.replaceSubrange(span, with: Array(body))
    }
    return ShellCommand(rawValue: String(chars))
}

/// Whether the body of one `$(( … ))` is a number for sure: digits,
/// operators and names from `numbers` (bare, `$NAME` or `${NAME}`), with
/// any inner `$( … )` read on its own as a command. No subscript, base
/// (`16#ff`), quote, backtick or other expansion.
func arithmeticIsStatic(_ body: String, numbers: Set<String>) -> Bool {
    var chars = Array(body)
    // Drop inner command substitutions (they are read as segments); keep
    // an inner arithmetic's text.
    var index = 0
    var kept: [Character] = []
    while index < chars.count {
        if chars[index] == "$", index + 1 < chars.count, chars[index + 1] == "(",
           index + 2 >= chars.count || chars[index + 2] != "(" {
            guard let end = closingParen(chars, open: index + 1) else { return false }
            kept.append(" ")
            index = end + 1
            continue
        }
        kept.append(chars[index])
        index += 1
    }
    chars = kept
    var text = String(chars).replacingOccurrences(of: "$((", with: " ((")
    // A broken pattern is not proven static, which keeps the command checked.
    let names: [NSTextCheckingResult]
    do {
        text = try EngineRegex.bracedParameter.replacing(in: text, with: " $1 ")
        text = try EngineRegex.bareParameter.replacing(in: text, with: " $1 ")
        guard text.contains(where: { "$`'\"[]#\\{}".contains($0) }) == false else { return false }
        names = try EngineRegex.shellName.matches(in: text)
    } catch {
        return false
    }
    return names.allSatisfy { match in
        Range(match.range, in: text).map { numbers.contains(String(text[$0])) } ?? false
    }
}

/// Character ranges of every `$(( … ))` body outside single quotes.
private func arithmeticBodies(_ chars: [Character]) -> [Range<Int>] {
    var spans: [Range<Int>] = []
    var index = 0
    var single = false
    while index < chars.count {
        let char = chars[index]
        if char == "'" { single.toggle() }
        if single == false, char == "$", index + 2 < chars.count, chars[index + 1] == "(", chars[index + 2] == "(",
           let end = closingParen(chars, open: index + 1) {
            spans.append(index + 3..<end)
            index = end + 1
            continue
        }
        index += 1
    }
    return spans
}

private func closingParen(_ chars: [Character], open: Int) -> Int? {
    var depth = 0
    var index = open
    while index < chars.count {
        if chars[index] == "(" { depth += 1 }
        if chars[index] == ")" {
            depth -= 1
            if depth == 0 { return index }
        }
        index += 1
    }
    return nil
}

/// `NAME=<digits>` / `NAME=$(date +%s)` words making up a whole piece
/// (after an optional `export`), or a `for NAME in <digits>…` header:
/// each name with its offset in `piece`.
private func numberAssignments(_ piece: String, loopsOK: Bool) -> [(String, Int, Bool)] {
    // A broken pattern proves no assignment, so no name is treated as a number.
    let assignments: [NSTextCheckingResult]
    do {
        if loopsOK, let match = try EngineRegex.numberLoopHeader.firstMatch(in: piece),
           let range = Range(match.range(at: 1), in: piece) {
            return [(String(piece[range]), piece.distance(from: piece.startIndex, to: range.lowerBound), false)]
        }
        guard try EngineRegex.numberAssignmentPiece.firstMatch(in: piece) != nil else { return [] }
        assignments = try EngineRegex.numberAssignment.matches(in: piece)
    } catch {
        return []
    }
    var found: [(String, Int, Bool)] = []
    for match in assignments {
        guard let range = Range(match.range(at: 1), in: piece), let value = Range(match.range(at: 2), in: piece)
        else { continue }
        found.append((String(piece[range]), piece.distance(from: piece.startIndex, to: range.lowerBound),
                      piece[value].hasPrefix("$")))
    }
    return found
}

/// The first match of a pattern whose absence proves nothing: a pattern
/// that does not compile reads as no match, so the text stays unproven.
/// Its caller is `arithmeticStep`, which #806 adds to this file.
private func firstMatch(_ pattern: String, in text: String) -> NSTextCheckingResult? {
    do {
        return try EngineRegex(pattern).firstMatch(in: text)
    } catch {
        return nil // swallow: no match is the closed answer here
    }
}

/// Offsets where `name` stands as a name of its own.
private func nameMentions(_ name: String, in chars: [Character]) -> [Int] {
    let target = Array(name)
    func isNameChar(_ char: Character) -> Bool { char == "_" || (char.isASCII && (char.isLetter || char.isNumber)) }
    var found: [Int] = []
    var index = 0
    while index + target.count <= chars.count {
        if Array(chars[index..<index + target.count]) == target,
           index == 0 || isNameChar(chars[index - 1]) == false,
           index + target.count == chars.count || isNameChar(chars[index + target.count]) == false {
            found.append(index)
        }
        index += 1
    }
    return found
}

/// +1 for a piece that opens a loop, `if` or `case`, or a group; -1 for
/// one that closes it.
private func loopDepthChange(_ piece: String) -> Int {
    let trimmed = piece.trimmingCharacters(in: .whitespaces)
    let head = String(trimmed.prefix(while: { $0.isWhitespace == false }))
    if ["for", "while", "until", "if", "case", "select", "{", "("].contains(head) || trimmed.hasPrefix("(") {
        return 1
    }
    if ["done", "fi", "esac", "}", ")"].contains(head) { return -1 }
    return 0
}

/// A word that can set a name rv cannot see.
private func hidesAssignment(_ text: String) -> Bool {
    EngineRegex.hiddenAssignment.isMatched(in: text, whenBroken: true)
}

extension EngineRegex {
    static let arithmeticStep = EngineRegex(#"^([A-Za-z_][A-Za-z0-9_]*)=\$\(\((.*)\)\)$"#)
    static let bracedParameter = EngineRegex(#"\$\{([A-Za-z_][A-Za-z0-9_]*)\}"#)
    static let bareParameter = EngineRegex(#"\$([A-Za-z_][A-Za-z0-9_]*)"#)
    static let shellName = EngineRegex(#"(?<![A-Za-z0-9_])[A-Za-z_][A-Za-z0-9_]*"#)
    static let numberLoopHeader = EngineRegex(
        #"^for\s+([A-Za-z_][A-Za-z0-9_]*)\s+in(?:\s+[0-9]+)+\s*;?\s*(?:do)?\s*$"#)
    static let numberAssignmentPiece = EngineRegex(
        #"^(?:export\s+)?(?:[A-Za-z_][A-Za-z0-9_]*=(?:[0-9]+|\$\(date \+%s\))(?:\s+|$))+$"#)
    static let numberAssignment = EngineRegex(#"([A-Za-z_][A-Za-z0-9_]*)=([0-9]+|\$\(date \+%s\))"#)
    /// A word that can set a name rv cannot see (`read`, `eval`, `. file`).
    static let hiddenAssignment = EngineRegex(
        #"(?<![A-Za-z0-9_.\-])(?:eval|source|read|readarray|mapfile|declare|typeset|local|readonly|let|getopts|unset|printf\s+-v)(?![A-Za-z0-9_\-])|(?:^|[;&|(\n])\s*\.\s"#)
}
