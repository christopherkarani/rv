import Foundation
import RVDomain

/// File-write / print heredocs are data. Executing sinks keep the body so
/// `cat <<EOF | bash` stays a pin true-positive.
package func maskNonExecutingHeredocBodies(_ text: String) -> String {
    maskNonExecutingHeredocBodiesDetailed(text).view
}

/// Heredoc masking plus the masked body for M-07 payload binding.
/// The body is one segment when masking fires, empty otherwise. Only the
/// body at its parsed position is blanked, never an earlier copy of its
/// text; a body that cannot be placed unambiguously stays visible.
func maskNonExecutingHeredocBodiesDetailed(_ text: String) -> (view: String, masked: [String]) {
    guard let heredoc = locateHeredoc(text), heredoc.body.isEmpty == false else {
        return (text, [])
    }
    if peelExecutingSink(text, workingDirectory: nil) != nil {
        return (text, [])
    }
    // The same program in a chain runs its body too.
    if let split = chainHeredocSplit(text), peelExecutingSink(split.tail, workingDirectory: nil) != nil {
        return (text, [])
    }
    guard let range = heredoc.bodyRange else {
        // The body stays visible, but a client escape's command sits
        // after a client word there (`system rm -rf ~`): add it as well.
        if let escapes = heredocClientEscapeLines(
            header: heredoc.header, body: heredoc.body, delimiterQuoted: heredoc.delimiterQuoted), escapes.isEmpty == false
        {
            return (text + "\n" + escapes.joined(separator: "\n"), [])
        }
        return (text, [])
    }
    // A script the command writes and then runs (`cat > x.sh <<EOF … EOF
    // bash x.sh`) is commands: its body stays visible. A Python program
    // only python runs, that the unwrap reads as reading alone (no write,
    // no spawn), is data like any other body.
    let after = String(text[range.upperBound...])
    if runsWrittenFile(header: heredoc.header, after: after),
       (heredoc.delimiterQuoted && runsWrittenFileOnlyWithPython(header: heredoc.header, after: after)
           && pythonProgramOnlyReads(String(text[range]))) == false
    {
        return (text, [])
    }
    let body = String(text[range])
    // An unquoted delimiter runs the body's `$(...)` and backticks
    // (`cat <<EOF` with `$(cat ~/.ssh/id_rsa)` inside): each one becomes
    // its own `: $(...)` line, so it splits into segments like any other
    // substitution while the body's data never sits in command position.
    var blanked = heredoc.delimiterQuoted ? String(repeating: " ", count: body.count) : heredocSubstitutionLines(body)
    // A database client's own shell escapes in the body (`system rm -rf ~`)
    // are commands: each comes back as a line of its own.
    if let escapes = heredocClientEscapeLines(
        header: heredoc.header, body: body, delimiterQuoted: heredoc.delimiterQuoted), escapes.isEmpty == false
    {
        blanked += "\n" + escapes.joined(separator: "\n")
    }
    return (text.replacingCharacters(in: range, with: blanked), [body])
}

/// Whether `body`, run as a Python program, only reads: it imports only
/// data modules (`writtenScriptReaderModules`, never `os`, `shutil`,
/// `subprocess` or `pathlib`), writes no file and reaches no process, and
/// the unwrap judges it whole with no effect (`.notWrapper`). Any `/` or
/// `~` keeps it visible, division included: fails closed.
private func pythonProgramOnlyReads(_ body: String) -> Bool {
    let delimiter = "RV_PROGRAM_END"
    guard body.contains(delimiter) == false else { return false }
    // A path in the program (`open('~/.ssh/id_rsa')`, `'.env'`) stays in
    // sight of the secret and rv-file checks: masked, they could not read it.
    guard body.contains("/") == false, body.contains("~") == false, pythonLiteralStartsWithDot(body) == false
    else { return false }
    // Every line that mentions `import` must be a plain import of a data
    // module: `__import__`, `importlib` or an import after `;` keeps it shell.
    for line in body.split(separator: "\n") where line.contains("import") {
        let text = line.trimmingCharacters(in: .whitespaces)
        let names: [Substring]
        if text.hasPrefix("from "), let range = text.range(of: " import ") {
            names = [text[text.index(text.startIndex, offsetBy: 5)..<range.lowerBound]]
        } else if text.hasPrefix("import ") {
            names = text.dropFirst(7).split(separator: ",")
        } else {
            return false
        }
        for name in names {
            let module = name.trimmingCharacters(in: .whitespaces)
            let head = module.split(separator: " ").first.map(String.init) ?? ""
            let rest = module.dropFirst(head.count).trimmingCharacters(in: .whitespaces)
            guard writtenScriptReaderModules.contains(head), rest.isEmpty || rest.hasPrefix("as ") else { return false }
        }
    }
    let writes = pythonFileWrites(body)
    return writes.paths.isEmpty && writes.opaque == false && pythonCodeCanSpawn(body) == false
        && peelExecutingSink("python3 - <<'\(delimiter)'\n\(body)\n\(delimiter)", workingDirectory: nil) == .notWrapper
}

/// Whether a string literal in `code` starts with `.` (`'.env'`), read off
/// the literal mask; when the mask cannot place literals, any quote
/// before a dot counts (`''.join` too): fails closed.
private func pythonLiteralStartsWithDot(_ code: String) -> Bool {
    let original = Array(code.utf16)
    let masked = Array(maskingLiteralsAndComments(code, language: .python).utf16)
    let quotes: Set<UInt16> = [39, 34]
    let dot: UInt16 = 46
    for index in original.indices.dropLast() where quotes.contains(original[index]) && original[index + 1] == dot {
        if masked == original || masked.count != original.count || masked[index + 1] != dot { return true }
    }
    return false
}

private let writtenScriptReaderModules: Set<String> = [
    "json", "sys", "re", "math", "collections", "itertools", "functools", "datetime", "string", "textwrap",
    "csv", "statistics", "html", "base64", "unicodedata", "typing", "pprint", "difflib", "fnmatch",
]

/// `text` with a quoted heredoc body blanked when an interpreter reads it
/// as its own program (`python3 - <<'EOF'`) and the unwrap judged that
/// program (data only, or the files it writes). Its lines are Python, not
/// shell: `print(d[0])` is no command, and must not read as a glob head.
package func blankingInterpreterHeredocProgram(_ text: String) -> String {
    guard interpreterHeredocChain(text) != nil, let range = locateHeredoc(text)?.bodyRange
    else { return text }
    return text.replacingCharacters(in: range, with: String(repeating: " ", count: text[range].count))
}

/// `raw` split for its shell parts: a heredoc body only a non-shell reads
/// is blanked (`maskNonExecutingHeredocBodies`), and so is a quoted one an
/// interpreter reads as its program (`python3 - <<'E'`, `node - <<'E'`),
/// judged or not: its lines are that language, not shell, and read as
/// shell they only ever stop (`print(…)`, `{k for k in(…)}`). What the
/// program does is the engine's to judge from the command as written.
package func shellPartsView(_ raw: String) -> String {
    let masked = maskNonExecutingHeredocBodies(raw)
    guard let heredoc = locateHeredoc(masked), heredoc.delimiterQuoted, let range = heredoc.bodyRange,
          let line = heredoc.header.split(separator: "\n", omittingEmptySubsequences: false).last,
          let operatorAt = line.range(of: "<<")
    else { return masked }
    let before = line[..<operatorAt.lowerBound]
    let written = before.split(whereSeparator: { ";&|({".contains($0) }).last ?? before[...]
    // `uv run python3 - <<'EOF'` runs its body in python too.
    let command = withoutLaunchers(String(written), workingDirectory: nil).text
    let words = command.split(whereSeparator: { $0 == " " || $0 == "\t" })
        .drop(while: { $0.contains("=") && $0.first != "-" })
    guard let head = words.first,
          ["python", "pypy", "node", "ruby", "perl"].contains(where: { (head.split(separator: "/").last ?? head).hasPrefix($0) })
    else { return masked }
    return masked.replacingCharacters(in: range, with: String(repeating: " ", count: masked[range].count))
}

/// Most substitutions read out of one heredoc body; past it the body is
/// unscannable (fails closed, and keeps a huge body cheap).
let maxHeredocSubstitutions = 32

/// The `$(...)` and backtick substitutions an unquoted heredoc body runs,
/// one `: $(...)` line each, or spaces when it runs none.
///
/// In the body, quotes are literal; only a backslash escapes, so `\$(`
/// and `` \` `` are text. Inside a substitution the full shell syntax
/// applies: the span is matched quote-aware (`matchDollarParen`). A span
/// this cannot read exactly (unclosed, or holding a comment or a `case`
/// whose `)` may close it early) keeps the rest of the body visible from
/// that point, and more than `maxHeredocSubstitutions` spans add
/// `unscannableSegment`: both fail closed.
func heredocSubstitutionLines(_ body: String) -> String {
    let chars = joiningLineContinuations(Array(body))
    var lines: [String] = []
    var index = 0
    while index < chars.count {
        let char = chars[index]
        if char == "\\" {
            index += 2
            continue
        }
        var span: (text: String, next: Int, exact: Bool)?
        if char == "$", index + 1 < chars.count, chars[index + 1] == "(" {
            if let (inner, next) = matchDollarParen(chars, open: index + 1) {
                span = ("$(" + inner + ")", next, readsExactly(inner))
            } else {
                span = ("", chars.count, false)
            }
        } else if char == "`" {
            if let (inner, next) = matchBacktick(chars, open: index) {
                span = ("`" + inner + "`", next, readsExactly(inner))
            } else {
                span = ("", chars.count, false)
            }
        }
        guard let found = span else {
            index += 1
            continue
        }
        guard found.exact else {
            lines.append(String(chars[index...]))
            break
        }
        guard lines.count < maxHeredocSubstitutions else {
            lines.append(unscannableSegment)
            break
        }
        lines.append(": " + found.text)
        index = found.next
    }
    return lines.isEmpty ? String(repeating: " ", count: body.count) : lines.joined(separator: "\n")
}

/// Bash drops an unescaped `\<newline>` in an unquoted heredoc body
/// before it expands (`$\` + newline + `(cmd)` runs `cmd`). An escaped
/// backslash (`\\`) is text and never starts one.
func joiningLineContinuations(_ chars: [Character]) -> [Character] {
    var out: [Character] = []
    out.reserveCapacity(chars.count)
    var index = 0
    while index < chars.count {
        if chars[index] == "\\", index + 1 < chars.count {
            if chars[index + 1] == "\n" {
                index += 2
                continue
            }
            out.append(chars[index])
            out.append(chars[index + 1])
            index += 2
            continue
        }
        out.append(chars[index])
        index += 1
    }
    return out
}

/// A substitution's inner text with no comment and no `case`: the two
/// forms whose `)` the span matcher cannot place.
private func readsExactly(_ inner: String) -> Bool {
    if inner.contains("#") { return false }
    let words = inner.split { $0.isWhitespace || ";&|()`".contains($0) }
    return words.contains("case") == false
}

/// Splits shell text into executable segments. Separators: `&&`, `||`,
/// `;`, `|`, newline, and single `&` (background). Grouping
/// (`(...)`, `{...}`) is peeled and re-split; `$(...)`/backtick inners
/// are emitted as extra segments (they execute). Step 8B §24: a benign
/// prefix must not hide a risky later segment.
func splitSegments(_ text: String) -> [String] {
    DerivationMemo.remember(\.segments, ExactText(text)) {
        expandSegment(text, depth: 0, numbers: numericShellNames(text))
    }
}

/// Tokenizes for the filesystem parsers, splitting mid-word redirect
/// operators quoting-aware: `b>/tmp/x` → `["b", ">", "/tmp/x"]`, `a2>>b` →
/// `["a", "2>>", "b"]`. Without this, attached redirects hide their target in an
/// operand (`echo hi>/tmp/x` evaluated as no-action). Only unquoted,
/// non-ANSI-C tokens without a substitution span split: quoted metachars
/// are literal (`"a>b"` stays one word), while `$(...)`/backtick/`${...}`
/// spans may hide a `>` inside the expansion, so those words stay glued
/// for the analyze-layer guards. Plain `$VAR` words DO split — a variable
/// name can never contain the operator, so `echo hi>$F` must read exactly
/// like the spaced form (M-03). Git call sites read through `gitWords`,
/// which splits the same way and then leaves the redirects out.
func tokenizeFilesystemWords(_ text: String) -> [String] {
    splitMidWordRedirects(ShellPipeline.tokenize(text)).map(\.lexeme)
}

/// Splits unquoted tokens at redirect-operator boundaries into alternating
/// word/operator pieces: `b>/tmp/x` → `["b", ">", "/tmp/x"]`, `a2>>b` →
/// `["a", "2>>", "b"]`. Operator pieces carry their fd digits so they read
/// exactly like the separate form; dup/close targets stay glued to their
/// operator (`2>&1` never splits, so the `1` cannot pollute operands).
func splitMidWordRedirects(_ tokens: [ShellPipeline.Token]) -> [ShellPipeline.Token] {
    tokens.flatMap { token -> [ShellPipeline.Token] in
        guard token.wasQuoted == false, token.wasAnsiC == false,
            carriesSubstitution(token.lexeme) == false,
            token.lexeme.contains("${") == false
        else {
            return [token]
        }
        return RedirectOperatorLexer.splitPieces(token.lexeme).map {
            ShellPipeline.Token(lexeme: $0, wasQuoted: false)
        }
    }
}

/// The single effective segment, or nil when the view holds more than one
/// executing segment. Peeling applies, so `(git push …)` classifies as its
/// inner command. Multi-segment input stays unknown here; the apply stage
/// parses each segment separately (Step 8B §24).
func singleEffectiveSegment(_ text: String) -> String? {
    let segments = splitSegments(text)
    guard segments.count <= 1 else { return nil }
    let single = segments.first ?? text
    let stripped = ShellPipeline.stripLeadingAssignmentPrefixes(single)
    guard stripped != single else {
        return single
    }
    // The rewrite can insert a separator (`X=$(:) cmd` → `$(:) ; cmd`);
    // resplit so a newly multi-segment view stays unknown here while the
    // apply stage parses each piece separately.
    let resplit = splitSegments(stripped)
    guard resplit.count <= 1 else { return nil }
    return resplit.first ?? stripped
}

/// Bounded recursion over grouping/substitution. Every recursion strictly
/// shortens its input; the depth cap is a backstop.
private let maxSegmentDepth = 8

private func expandSegment(_ text: String, depth: Int, numbers: Set<String>) -> [String] {
    let pieces = splitTopLevel(text)
    guard depth < maxSegmentDepth else { return pieces + [unscannableSegment] }
    var out: [String] = []
    out.reserveCapacity(pieces.count * 2)
    var heads = SegmentHeadState()
    for rawPiece in pieces {
        let stripped = heads.strip(rawPiece)
        // A stripped head (`case $(cmd) in`, arm patterns) still executes
        // its substitutions, even when no command text remains.
        let dropped = stripped.map { rawPiece.hasSuffix($0) ? String(rawPiece.dropLast($0.count)) : rawPiece }
            ?? rawPiece
        if dropped.isEmpty == false {
            for inner in substitutionInners(dropped, numbers: numbers) {
                out.append(contentsOf: expandSegment(inner, depth: depth + 1, numbers: numbers))
            }
        }
        guard let piece = stripped else { continue }
        if let peeled = peelGrouping(piece) {
            out.append(contentsOf: expandSegment(peeled, depth: depth + 1, numbers: numbers))
        } else if let (inner, redirect) = groupingWithRedirectTail(piece) {
            // `( cmd ) > file`: the group's commands, plus the redirect alone.
            out.append(contentsOf: expandSegment(inner, depth: depth + 1, numbers: numbers))
            out.append(": " + redirect)
        } else if startsWithGroupOpener(piece) {
            // A head that is still `{`/`(` but does not peel was not understood.
            out.append(unscannableSegment)
            for inner in substitutionInners(piece, numbers: numbers) {
                out.append(contentsOf: expandSegment(inner, depth: depth + 1, numbers: numbers))
            }
        } else {
            out.append(piece)
            for inner in substitutionInners(piece, numbers: numbers) {
                out.append(contentsOf: expandSegment(inner, depth: depth + 1, numbers: numbers))
            }
        }
    }
    return out
}

func splitTopLevel(_ text: String) -> [String] {
    splitTopLevelEvents(text).parts.map(\.piece)
}

/// The top-level pieces with the gap text after each (separator plus
/// blanks), and the text before the first: they rejoin to `text` exactly.
func splitTopLevelWithGaps(_ text: String) -> (prefix: String, parts: [(piece: String, gap: String)]) {
    let events = splitTopLevelEvents(text)
    return (events.prefix, events.parts.map { ($0.piece, $0.gap) })
}

/// One top-level piece plus the exact gap text following it (separator plus
/// surrounding blank runs). The last gap carries the trailing remainder, so
/// pieces and gaps rejoin to the input byte-for-byte.
private struct TopLevelPiece {
    var piece: String
    var gap: String
}

/// Shared top-level scanner. `splitTopLevel` keeps the pieces;
/// `mapTopLevelPieces` rewrites them while preserving every gap byte, so
/// pack patterns anchored on separators cannot observe the rewrite.
private func splitTopLevelEvents(_ text: String) -> (prefix: String, parts: [TopLevelPiece]) {
    var bounds: [(piece: String, start: String.Index, end: String.Index)] = []
    let utf8 = text.utf8
    var index = utf8.startIndex
    var segmentStart = index
    var quote: UInt8?
    var depth = 0

    func flush(upTo end: String.Index) {
        // Trim bounds must match `trimmingCharacters(in: .whitespaces)`
        // exactly (space/tab plus exotic unicode spaces, never newlines —
        // newlines always flush, quoted or trailing alike).
        let trimmed = text[segmentStart..<end].trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var contentStart = segmentStart
        while contentStart < end,
            text[contentStart].unicodeScalars.allSatisfy(CharacterSet.whitespaces.contains)
        {
            text.formIndex(after: &contentStart)
        }
        var contentEnd = end
        while contentEnd > contentStart,
            text[text.index(before: contentEnd)].unicodeScalars.allSatisfy(CharacterSet.whitespaces.contains)
        {
            contentEnd = text.index(before: contentEnd)
        }
        bounds.append((String(text[contentStart..<contentEnd]), contentStart, contentEnd))
    }

    while index < utf8.endIndex {
        let byte = utf8[index]
        if let currentQuote = quote {
            if byte == UInt8(ascii: "\\"), currentQuote == UInt8(ascii: "\"") {
                index = indexSkippingEscape(utf8, at: index)
                continue
            }
            if byte == currentQuote { quote = nil }
            utf8.formIndex(after: &index)
            continue
        }
        if byte == UInt8(ascii: "\\") {
            // A backslash-escaped byte is literal (`\;` in `find -exec`).
            index = indexSkippingEscape(utf8, at: index)
            continue
        }
        if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") {
            quote = byte
            utf8.formIndex(after: &index)
            continue
        }
        if byte == UInt8(ascii: "(") || byte == UInt8(ascii: "{") {
            if isGroupOpener(utf8, at: index, segmentStart: segmentStart) {
                depth += 1
            }
            utf8.formIndex(after: &index)
            continue
        }
        if byte == UInt8(ascii: ")") || byte == UInt8(ascii: "}") {
            depth = max(0, depth - 1)
            utf8.formIndex(after: &index)
            continue
        }
        if depth == 0 {
            if byte == UInt8(ascii: "&"),
               utf8.index(after: index) < utf8.endIndex,
               utf8[utf8.index(after: index)] == UInt8(ascii: "&")
            {
                flush(upTo: index)
                index = utf8.index(after: utf8.index(after: index))
                segmentStart = index
                continue
            }
            if byte == UInt8(ascii: "|"),
               utf8.index(after: index) < utf8.endIndex,
               utf8[utf8.index(after: index)] == UInt8(ascii: "|")
            {
                flush(upTo: index)
                index = utf8.index(after: utf8.index(after: index))
                segmentStart = index
                continue
            }
            // A `|` glued to `>` is the `>|` noclobber redirect, not a pipe:
            // splitting here shredded `echo a >|/tmp/x` and dropped the
            // redirect (Lens C F1). `||` after `>` keeps splitting above:
            // `>||` is a shell syntax error, and evaluating the tail
            // standalone is fail-closed.
            if byte == UInt8(ascii: ";")
                || (byte == UInt8(ascii: "|") && !pipeIsRedirectBar(utf8, at: index))
            {
                flush(upTo: index)
                utf8.formIndex(after: &index)
                segmentStart = index
                continue
            }
            if byte == UInt8(ascii: "&"), isBackgroundAmpersand(utf8, at: index) {
                flush(upTo: index)
                utf8.formIndex(after: &index)
                segmentStart = index
                continue
            }
            if byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r") {
                flush(upTo: index)
                utf8.formIndex(after: &index)
                if byte == UInt8(ascii: "\r"),
                   index < utf8.endIndex,
                   utf8[index] == UInt8(ascii: "\n")
                {
                    utf8.formIndex(after: &index)
                }
                segmentStart = index
                continue
            }
        }
        index = nextScalarIndex(utf8, index)
    }
    flush(upTo: utf8.endIndex)
    // Prefix, pieces, and gaps partition the input exactly: the first
    // piece's start bounds the leading prefix, consecutive bounds bound
    // each gap, and the last gap carries the trailing remainder.
    let prefix = bounds.isEmpty ? text : String(text[..<bounds[0].start])
    var parts: [TopLevelPiece] = []
    parts.reserveCapacity(bounds.count)
    for (position, bound) in bounds.enumerated() {
        let gap: String
        if position + 1 < bounds.count {
            gap = String(text[bound.end..<bounds[position + 1].start])
        } else {
            gap = String(text[bound.end...])
        }
        parts.append(TopLevelPiece(piece: bound.piece, gap: gap))
    }
    return (prefix, parts)
}

/// Rewrites each top-level piece with `transform`, preserving the prefix and
/// every gap byte (separators plus surrounding blank runs). With the
/// identity transform the output equals the input byte-for-byte, so pack
/// patterns anchored on separators cannot observe the rewrite. Internal for
/// the rejoin tests.
func mapTopLevelPieces(_ text: String, transform: (String) -> String) -> String {
    let events = splitTopLevelEvents(text)
    guard !events.parts.isEmpty else { return text }
    var out = events.prefix
    for part in events.parts {
        out += transform(part.piece)
        out += part.gap
    }
    return out
}

/// True when the `|` at `index` is the bar of a `>|` redirect: immediately
/// preceded by `>`. A quoted `>` cannot sit there — the quote arm consumes
/// quoted bars before this check runs — so the preceding `>` is structural.
private func pipeIsRedirectBar(_ utf8: String.UTF8View, at index: String.Index) -> Bool {
    guard index != utf8.startIndex else { return false }
    return utf8[utf8.index(before: index)] == UInt8(ascii: ">")
}

/// Single `&` separates (background) unless it is part of `&&` or a
/// redirect (`>&`, `&>`, `<&`, `&>>`). Callers check `&&` first.
private func isBackgroundAmpersand(
    _ utf8: String.UTF8View,
    at index: String.Index
) -> Bool {
    let redirectAdjacent: Set<UInt8> = [
        UInt8(ascii: "&"), UInt8(ascii: ">"), UInt8(ascii: "<"),
    ]
    if index != utf8.startIndex {
        let prev = utf8.index(before: index)
        if redirectAdjacent.contains(utf8[prev]) {
            return false
        }
    }
    let next = utf8.index(after: index)
    if next < utf8.endIndex, redirectAdjacent.contains(utf8[next]) {
        return false
    }
    return true
}

/// True when a group opener is shell-structural: at a command position
/// (segment start or after a separator) or `$(`. Mid-word parens/braces
/// (`echo a(b)c`, `${x}`, `FOO={a}`) are literal and add no depth, so a
/// later operator still splits exactly as before.
private func isGroupOpener(
    _ utf8: String.UTF8View,
    at index: String.Index,
    segmentStart: String.Index
) -> Bool {
    if utf8[index] == UInt8(ascii: "("), index != utf8.startIndex,
        utf8[utf8.index(before: index)] == UInt8(ascii: "$")
    {
        return true
    }
    var cursor = index
    while cursor != segmentStart {
        let prev = utf8.index(before: cursor)
        let byte = utf8[prev]
        if byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") {
            cursor = prev
            continue
        }
        if byte == UInt8(ascii: ";") || byte == UInt8(ascii: "&")
            || byte == UInt8(ascii: "|") || byte == UInt8(ascii: "(")
            || byte == UInt8(ascii: "{") || byte == UInt8(ascii: "\n")
            || byte == UInt8(ascii: "\r")
        {
            return true
        }
        // After a reserved word, a function head, or a `case` arm head the
        // opener still begins a command body.
        // Only the text since the last separator counts: inside an outer
        // group `segmentStart` is far behind (`{ if :; then ( rm ); fi; }`).
        var commandStart = index
        while commandStart != segmentStart {
            let before = utf8.index(before: commandStart)
            let byte = utf8[before]
            if byte == UInt8(ascii: ";") || byte == UInt8(ascii: "&") || byte == UInt8(ascii: "|")
                || byte == UInt8(ascii: "\n") || byte == UInt8(ascii: "\r")
            {
                break
            }
            commandStart = before
        }
        let prefix = String(decoding: utf8[commandStart..<index], as: UTF8.self)
        return prefixIntroducesBody(prefix)
    }
    return true
}

/// Index past the escaping backslash at `index` and the byte it escapes.
private func indexSkippingEscape(_ utf8: String.UTF8View, at index: String.Index) -> String.Index {
    let escaped = utf8.index(after: index)
    guard escaped < utf8.endIndex else { return escaped }
    return utf8.index(after: escaped)
}

private func startsWithGroupOpener(_ segment: String) -> Bool {
    let first = segment.trimmingCharacters(in: .whitespaces).first
    return first == "(" || first == "{"
}

/// `( cmd ) > file` / `{ cmd; } 2>&1`: the group's inner text and the
/// redirect tail, when only redirects follow the closing bracket.
private func groupingWithRedirectTail(_ segment: String) -> (inner: String, redirect: String)? {
    let trimmed = segment.trimmingCharacters(in: .whitespaces)
    guard startsWithGroupOpener(trimmed) else { return nil }
    var depth = 0
    var quote: Character?
    var index = trimmed.startIndex
    while index < trimmed.endIndex {
        let char = trimmed[index]
        if let open = quote {
            if char == open { quote = nil }
        } else if char == "'" || char == "\"" {
            quote = char
        } else if char == "(" || char == "{" {
            depth += 1
        } else if char == ")" || char == "}" {
            depth -= 1
            if depth == 0 {
                let rest = trimmed[trimmed.index(after: index)...].trimmingCharacters(in: .whitespaces)
                guard let lead = rest.first, lead == ">" || lead == "<" || lead == "&" || lead.isNumber else {
                    return nil
                }
                let inner = trimmed[trimmed.index(after: trimmed.startIndex)..<index]
                return (String(inner).trimmingCharacters(in: .whitespaces), rest)
            }
        }
        trimmed.formIndex(after: &index)
    }
    return nil
}

/// Strips one layer of fully-wrapping `(...)`/`{...}` grouping.
/// Quote-aware; unbalanced or non-wrapping text returns nil. Mismatched
/// closers peel too — the shell errors on those, so evaluating the
/// inner text can only fail closed or allow a broken command.
private func peelGrouping(_ segment: String) -> String? {
    let trimmed = segment.trimmingCharacters(in: .whitespaces)
    guard let first = trimmed.first, first == "(" || first == "{" else {
        return nil
    }
    var depth = 0
    var quote: Character?
    var index = trimmed.startIndex
    while index < trimmed.endIndex {
        let char = trimmed[index]
        if let currentQuote = quote {
            if char == currentQuote { quote = nil }
        } else if char == "'" || char == "\"" {
            quote = char
        } else if char == "(" || char == "{" {
            depth += 1
        } else if char == ")" || char == "}" {
            depth -= 1
            if depth == 0 {
                let inner = trimmed[trimmed.index(after: trimmed.startIndex)..<index]
                let rest = trimmed[trimmed.index(after: index)...]
                    .trimmingCharacters(in: .whitespaces)
                guard rest.isEmpty else { return nil }
                return String(inner).trimmingCharacters(in: .whitespaces)
            }
        }
        trimmed.formIndex(after: &index)
    }
    return nil
}

/// Inner commands of `$(...)` and backtick substitutions. Single-quoted
/// regions are literal; double-quoted and unquoted `$()`/backticks
/// execute. Backslash pairs are skipped, so `\$(` is literal while
/// `\\$(` still scans.
/// Unmatched `$(` / `<(` / `>(` openers tolerated in one segment. Each one
/// costs a scan to the end of the text, so thousands of them (`$($($(…`)
/// made evaluation quadratic: a 40 KB hook payload kept rvd at full CPU for
/// minutes after the client gave up. Bash rejects an unterminated
/// substitution anyway, so past this many the segment fails closed.
let maxUnmatchedSubstitutionOpeners = 16

/// The expression of an arithmetic expansion `$(( … ))`, given the text
/// inside its outer `$( )`: one `( … )` whose opening paren closes at the
/// very end, with no `;` or backtick. bash reads that as arithmetic and runs
/// no command from it; `$((a);(b))` (the first paren closes early) and
/// `$((a) )` are command substitutions, and stay one.
private func arithmeticBody(_ inner: String) -> String? {
    let chars = Array(inner)
    guard chars.count >= 2, chars.first == "(", chars.last == ")",
          chars.contains(";") == false, chars.contains("`") == false,
          chars.contains("'") == false, chars.contains("\"") == false, chars.contains("\\") == false
    else { return nil }
    var depth = 0
    for (offset, char) in chars.enumerated() {
        if char == "(" { depth += 1 }
        if char == ")" {
            depth -= 1
            if depth == 0 { return offset == chars.count - 1 ? String(chars[1..<offset]) : nil }
        }
    }
    return nil
}

private func substitutionInners(_ segment: String, numbers: Set<String>) -> [String] {
    var inners: [String] = []
    let chars = Array(segment)
    var index = 0
    var quote: Character?
    var unmatched = 0
    while index < chars.count {
        let char = chars[index]
        if let currentQuote = quote {
            if char == currentQuote {
                quote = nil
                index += 1
                continue
            }
            if currentQuote == "\"" {
                if char == "\\" {
                    index += 2
                    continue
                }
                if char == "'" {
                    index += 1
                    continue
                }
            } else {
                index += 1
                continue
            }
        } else if char == "'" || char == "\"" {
            quote = char
            index += 1
            continue
        } else if char == "\\" {
            index += 2
            continue
        }
        if char == "$", index + 1 < chars.count, chars[index + 1] == "(" {
            if let (inner, next) = matchDollarParen(chars, open: index + 1) {
                // `$(( $(date +%s) - start ))` is arithmetic: the expression
                // runs nothing, only the substitutions inside it do, when
                // every name in it holds a number (`numericShellNames`); a
                // name's value is read as arithmetic again, so any other
                // name fails closed.
                if let body = arithmeticBody(inner) {
                    inners.append(contentsOf: substitutionInners(body, numbers: numbers))
                    if arithmeticIsStatic(body, numbers: numbers) == false { inners.append(unknownArithmeticSegment) }
                } else {
                    inners.append(inner)
                }
                index = next
                continue
            }
            unmatched += 1
            if unmatched > maxUnmatchedSubstitutionOpeners {
                return inners + [unscannableSegment]
            }
            index += 1
            continue
        }
        // Process substitution `<(cmd)` / `>(cmd)` runs `cmd` too; as its
        // own segment it is judged alone, never vouched for by a safe
        // match on the outer command.
        if char == "<" || char == ">", index + 1 < chars.count, chars[index + 1] == "(" {
            if let (inner, next) = matchDollarParen(chars, open: index + 1) {
                inners.append(inner)
                index = next
                continue
            }
            unmatched += 1
            if unmatched > maxUnmatchedSubstitutionOpeners {
                return inners + [unscannableSegment]
            }
        }
        if char == "`" {
            if let (inner, next) = matchBacktick(chars, open: index) {
                inners.append(inner)
                index = next
                continue
            }
        }
        index += 1
    }
    return inners
}

/// True when `chars[index]` is backslash-escaped (odd run before it).
private func isEscaped(_ chars: [Character], at index: Int) -> Bool {
    var backslashes = 0
    var cursor = index - 1
    while cursor >= 0, chars[cursor] == "\\" {
        backslashes += 1
        cursor -= 1
    }
    return backslashes % 2 == 1
}

/// Matches `$(` at `open` (index of `(`) to its closer, skipping quoted
/// and backtick regions. Returns the inner text and the index past `)`.
func matchDollarParen(
    _ chars: [Character],
    open: Int
) -> (inner: String, next: Int)? {
    var depth = 0
    var quote: Character?
    var index = open
    while index < chars.count {
        let char = chars[index]
        if let currentQuote = quote {
            if char == "\\", currentQuote == "\"" {
                index += 2
                continue
            }
            if char == currentQuote { quote = nil }
            index += 1
            continue
        }
        if char == "'" || char == "\"" {
            quote = char
            index += 1
            continue
        }
        if char == "\\" {
            index += 2
            continue
        }
        if char == "`" {
            guard let (_, next) = matchBacktick(chars, open: index) else {
                return nil
            }
            index = next
            continue
        }
        if char == "(" {
            depth += 1
        } else if char == ")" {
            depth -= 1
            if depth == 0 {
                let inner = String(chars[(open + 1)..<index])
                return (inner, index + 1)
            }
        }
        index += 1
    }
    return nil
}

/// Matches an opening backtick to the first unescaped backtick.
func matchBacktick(
    _ chars: [Character],
    open: Int
) -> (inner: String, next: Int)? {
    var index = open + 1
    while index < chars.count {
        if chars[index] == "`", isEscaped(chars, at: index) == false {
            return (String(chars[(open + 1)..<index]), index + 1)
        }
        index += 1
    }
    return nil
}
