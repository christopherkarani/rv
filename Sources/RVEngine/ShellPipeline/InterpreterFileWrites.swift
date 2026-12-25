import Foundation

/// File-write markers for inline python, node and ruby programs: an `open`
/// in a write/append/update mode, a node write call, a ruby `File` write
/// constant. A write whose path is a string literal is proxied as
/// `tee -- <paths>` so the location decides (in the repo allows, outside
/// denies); any other write (dynamic path or mode, aliasing) limits the
/// unwrap, like a process spawn. Plain reads (`open("f").read()`) pass.

/// File writes found in an inline program: literal target paths, plus
/// whether any write has a target or mode rv cannot resolve.
struct InterpreterWrites {
    var paths: [String] = []
    var opaque = false
}

/// `tee -- <paths>` for the filesystem analysis. Operands holding shell
/// metacharacters are quoted so they stay one word (`;`, `|`, `&&`, `>`);
/// others stay bare so `~` still resolves to home.
func writeProxyCommand(_ paths: [String]) -> String {
    let metacharacters = Set(" !\t\n;|&<>()$`\\\"'*?[]{}#")
    let tokens = (["tee", "--"] + paths).map { path in
        ShellPipeline.Token(lexeme: path, wasQuoted: path.contains(where: metacharacters.contains))
    }
    return renderCommand(tokens)
}

/// Compiled call-site patterns, built once. `callee` is a regex alternation
/// matched at an identifier start or after a `.`; `parenless` also accepts
/// `callee 'arg', ...` (ruby).
struct CallPattern: Sendable {
    let regex: EngineRegex

    fileprivate init(_ callee: String, parenless: Bool = false) {
        let tail = parenless ? #"(?:\s*\(|[ \t]+(?=[\w"'$:@/.~-]))"# : #"\s*\("#
        regex = EngineRegex("(?<![\\w$])(?:\(callee))\(tail)")
    }

    static let pythonFunctions = CallPattern("open|ZipFile|TarFile|FileIO")
    static let pythonMethods = CallPattern(#"(?<=\.\s{0,3})open"#)
    static let nodeOpen = CallPattern("open|openSync")
    static let nodeWriters = CallPattern(
        "writeFile|writeFileSync|appendFile|appendFileSync|createWriteStream|mkdir|mkdirSync"
    )
    static let nodeCopies = CallPattern("copyFile|copyFileSync")
    static let rubyOpen = CallPattern(#"File\s*\.\s*(?:open|new)|IO\s*\.\s*open|open"#, parenless: true)
}

/// Top-level (depth-0, outside string literals) argument texts of every
/// call matching `pattern`. Nil when the pattern failed to compile or a
/// call's arguments cannot be delimited: callers treat that as an
/// unresolvable write (fail closed).
func callArguments(
    in code: String, pattern: CallPattern, locatingIn language: LiteralMaskLanguage? = nil
) -> [[String]]? {
    // Call sites are located with literals blanked (a word inside prose is
    // not a call); the arguments are still read from the original text.
    let searchable = language.map { maskingLiteralsAndComments(code, language: $0) } ?? code
    let found: [NSTextCheckingResult]
    do {
        found = try pattern.regex.matches(in: searchable)
    } catch {
        // swallow: nil is an unresolvable write here, the same as an undelimited call
        return nil
    }
    let chars = Array(code)
    var calls: [[String]] = []
    for match in found {
        guard let end = Range(match.range, in: code).map({ code.distance(from: code.startIndex, to: $0.upperBound) })
        else { continue }
        guard let arguments = splitArguments(chars, from: end, parenless: chars[end - 1] != "(") else {
            return nil
        }
        calls.append(arguments)
    }
    return calls
}

/// Nil when the call text ends inside a quote or bracket: the arguments
/// cannot be trusted, so the caller treats the call as unresolvable.
private func splitArguments(_ chars: [Character], from start: Int, parenless: Bool = false) -> [String]? {
    if parenless { return splitParenlessArguments(chars, from: start) }
    var arguments: [String] = []
    var current = ""
    var depth = 0
    var quote: Character?
    var index = start
    while index < chars.count {
        let char = chars[index]
        index += 1
        if let open = quote {
            current.append(char)
            if char == "\\", index < chars.count {
                current.append(chars[index])
                index += 1
            } else if char == open {
                quote = nil
            }
            continue
        }
        switch char {
        case "\"", "'":
            quote = char
            current.append(char)
        case "(", "[", "{":
            depth += 1
            current.append(char)
        case ")", "]", "}":
            if depth == 0 {
                arguments.append(current)
                return arguments.filter { $0.trimmingCharacters(in: .whitespaces).isEmpty == false }
            }
            depth -= 1
            current.append(char)
        case "," where depth == 0:
            arguments.append(current)
            current = ""
        default:
            current.append(char)
        }
    }
    // Ran off the end without the closing `)`.
    return nil
}

/// Arguments of a ruby call without parentheses: the rest of the statement,
/// up to a newline, `;`, or a trailing `do`/`{` block at bracket depth 0.
/// Quote- and bracket-aware; nil (unresolvable) when the statement ends
/// inside a quote or bracket.
private func splitParenlessArguments(_ chars: [Character], from start: Int) -> [String]? {
    var arguments: [String] = []
    var current = ""
    var depth = 0
    var quote: Character?
    var index = start
    func finish() -> [String] {
        arguments.append(current)
        return arguments.filter { $0.trimmingCharacters(in: .whitespaces).isEmpty == false }
    }
    while index < chars.count {
        let char = chars[index]
        if let open = quote {
            current.append(char)
            if char == "\\", index + 1 < chars.count {
                current.append(chars[index + 1])
                index += 1
            } else if char == open {
                quote = nil
            }
            index += 1
            continue
        }
        switch char {
        case "\"", "'":
            quote = char
            current.append(char)
        case "(", "[":
            depth += 1
            current.append(char)
        case ")", "]":
            depth -= 1
            if depth < 0 { return nil }
            current.append(char)
        case "{":
            if depth == 0 { return finish() }
            depth += 1
            current.append(char)
        case "}":
            depth -= 1
            if depth < 0 { return nil }
            current.append(char)
        case "\n", ";":
            if depth == 0 { return finish() }
            current.append(char)
        case "," where depth == 0:
            arguments.append(current)
            current = ""
        default:
            if depth == 0, char == "d", index + 1 < chars.count, chars[index + 1] == "o",
                index > start, chars[index - 1].isWhitespace,
                index + 2 == chars.count || chars[index + 2].isWhitespace || chars[index + 2] == "|"
            {
                return finish()
            }
            current.append(char)
        }
        index += 1
    }
    return quote == nil && depth == 0 ? finish() : nil
}

private enum ModeLiteral {
    case readOnly
    case writes
    case notLiteral
}

private func classifyMode(_ expression: String) -> ModeLiteral {
    let text = expression.trimmingCharacters(in: .whitespaces)
    // A broken pattern proves nothing read-only.
    if EngineRegex.rubyReadOnlyMode.isMatched(in: text, whenBroken: false) {
        return .readOnly
    }
    guard text.count >= 2, let quote = text.first, quote == "\"" || quote == "'", text.last == quote else {
        return .notLiteral
    }
    // Ruby appends an encoding after a colon ("r:UTF-8").
    let mode = text.dropFirst().dropLast().split(separator: ":", omittingEmptySubsequences: false).first ?? ""
    return mode.allSatisfy({ "rbtU".contains($0) }) ? .readOnly : .writes
}

private func keywordValue(_ argument: String, names: [String]) -> String? {
    var text = argument.trimmingCharacters(in: .whitespaces)
    if text.hasPrefix(":") { text.removeFirst() }
    for name in names where text.hasPrefix(name) {
        let rest = text.dropFirst(name.count).drop { $0 == " " }
        for separator in ["=>", ":", "="] where rest.hasPrefix(separator) {
            if separator == "=", rest.hasPrefix("==") { continue }
            return String(rest.dropFirst(separator.count))
        }
    }
    return nil
}

/// True when a call's mode argument (second positional, or `mode=`/`mode:`)
/// opens for write/update, or cannot be read as a read-only literal.
/// `unknownIsWrite` controls non-literal modes (`open(f, m)`).
private func callOpensForWrite(_ arguments: [String], unknownIsWrite: Bool, modePosition: Int = 2) -> Bool {
    var positional = 0
    for argument in arguments {
        // `open(*args)` / `open(f, **kw)`: the mode is hidden in the splat.
        if argument.trimmingCharacters(in: .whitespaces).hasPrefix("*") {
            if unknownIsWrite { return true }
            continue
        }
        if let value = keywordValue(argument, names: ["mode", "flags"]) {
            switch classifyMode(value) {
            case .writes: return true
            case .notLiteral: if unknownIsWrite { return true }
            case .readOnly: break
            }
            continue
        }
        if keywordValue(argument, names: ["encoding", "buffering", "newline", "errors", "closefd", "opener",
                                          "external_encoding", "textmode", "binmode", "perm"]) != nil
        {
            continue
        }
        positional += 1
        guard positional == modePosition else { continue }
        switch classifyMode(argument) {
        case .writes: return true
        case .notLiteral: if unknownIsWrite { return true }
        case .readOnly: break
        }
    }
    return false
}

/// A string literal's text (no prefix, no interpolation), else nil.
private func literalPath(_ expression: String) -> String? {
    let text = expression.trimmingCharacters(in: .whitespaces)
    guard text.count >= 2, let quote = text.first, quote == "\"" || quote == "'", text.last == quote else {
        return nil
    }
    let body = String(text.dropFirst().dropLast())
    // Double-quoted ruby interpolates `#{x}`, `#@x`, `#$x`: any `#` may hide it.
    if quote == "\"", body.contains("#") { return nil }
    if body.contains("\\") || body.contains("#{") || body.contains("${") || body.contains(quote) { return nil }
    return body
}

private func firstPositional(_ arguments: [String]) -> String? {
    arguments.first { keywordValue($0, names: ["mode", "flags", "file", "path", "encoding"]) == nil }
}

private func record(_ write: String?, into writes: inout InterpreterWrites) {
    if let write, let path = literalPath(write), path.isEmpty == false {
        writes.paths.append(path)
    } else {
        writes.opaque = true
    }
}

/// An `open` whose mode is a known write proxies its literal path; a mode
/// that is only unknown (`open("f", m)`) cannot be resolved at all.
private func recordOpen(_ arguments: [String], into writes: inout InterpreterWrites) {
    if callOpensForWrite(arguments, unknownIsWrite: false) {
        record(firstPositional(arguments), into: &writes)
    } else {
        writes.opaque = true
    }
}

/// Mode-looking literal (`w`, `rb+`, `a`), as opposed to a name like
/// `zf.open('member.txt')`.
private func looksLikeMode(_ expression: String) -> Bool {
    guard let text = literalPath(expression) else { return false }
    return text.isEmpty == false && text.allSatisfy { "rwxabt+U".contains($0) }
}

func pythonFileWrites(_ code: String) -> InterpreterWrites {
    var writes = InterpreterWrites()
    guard let functions = callArguments(in: code, pattern: .pythonFunctions),
        let methods = callArguments(in: code, pattern: .pythonMethods)
    else { return InterpreterWrites(paths: [], opaque: true) }
    for arguments in functions where callOpensForWrite(arguments, unknownIsWrite: true) {
        for resolved in resolvingPythonName(arguments, in: code) {
            recordOpen(resolved, into: &writes)
        }
    }
    // `p.open("w")` / `Path(x).open(mode="w")`: the method takes the mode first
    // and the receiver (the path) is not visible, so a write is unresolvable.
    for arguments in methods {
        let first = arguments.first { keywordValue($0, names: ["mode"]) == nil }
        let modeKeyword = arguments.compactMap { keywordValue($0, names: ["mode"]) }.first
        if let modeKeyword {
            if classifyMode(modeKeyword) != .readOnly { writes.opaque = true }
        } else if let first {
            if first.trimmingCharacters(in: .whitespaces).hasPrefix("*") {
                writes.opaque = true
            } else if literalPath(first) == nil, matches(code, pattern: #"\b(Path|pathlib)\b"#) {
                // `Path(x).open(m)`: the mode is a variable.
                writes.opaque = true
            } else if looksLikeMode(first), callOpensForWrite([first], unknownIsWrite: true, modePosition: 1) {
                writes.opaque = true
            }
        }
    }
    // A bare `open` that is not called (`f = open`, `(open)(...)`) hides its mode.
    let bareCode = maskingLiteralsAndComments(code, language: .python)
    if matches(bareCode, pattern: #"(?<![.\w'"])open\b(?!\s*\()(?![\w'"])"#) { writes.opaque = true }
    return writes
}

private let nodeWriterNames =
    "writeFile|writeFileSync|appendFile|appendFileSync|createWriteStream|copyFile|copyFileSync|open|openSync|"
    + "mkdir|mkdirSync"
private let nodeReaderNames =
    "readFile|readFileSync|readdir|readdirSync|readlink|readlinkSync|exists|existsSync|stat|statSync|lstat|lstatSync|"
    + "access|accessSync|realpath|realpathSync|createReadStream"
private let nodeFsModule = #"['"](?:node:)?fs(?:/promises)?['"]"#
private let nodeFsReceiver =
    #"(?:require\s*\(\s*"# + nodeFsModule + #"\s*\)|(?<![\w$.])(?:fs|promises))(?:\s*\.\s*promises)?"#

/// The program with every `fs` use rv fully models removed: direct calls of
/// a literal-path writer or a read-only member on the `fs` module, an `fs`
/// alias declaration, and a destructure of only those names. Whatever `fs`
/// mention is left over is a use the proxy does not understand.
private func nodeFsResidue(_ code: String) -> String {
    let names = "(?:\(nodeWriterNames)|\(nodeReaderNames))"
    var text = code
    let steps: [(String, String)] = [
        (#"(?:const|let|var)\s+(?:fs|promises)\s*=\s*require\s*\(\s*"# + nodeFsModule + #"\s*\)\s*;?"#, " "),
        (#"(?:const|let|var)\s*\{\s*(?:"# + names + #"\s*,?\s*)+\}\s*=\s*require\s*\(\s*"#
            + nodeFsModule + #"\s*\)\s*;?"#, " "),
        (nodeFsReceiver + #"\s*\.\s*("# + nodeWriterNames + #")\s*\("#, "$1("),
        (nodeFsReceiver + #"\s*\.\s*("# + nodeReaderNames + #")\b"#, "$1"),
    ]
    for (pattern, template) in steps {
        // Kept text stays in the residue, which reads as an unmodeled fs use.
        text = EngineRegex.fixed(pattern).replacingOrKeeping(in: text, with: template)
    }
    return text
}

/// True when `fs` is used beyond what the writer scan models: any module
/// reference, `fs`/`promises` mention, or writer name that is not called
/// directly (`.call`, `.bind`, aliasing, bracket access).
private func nodeFsUseIsUnmodeled(_ code: String) -> Bool {
    let residue = nodeFsResidue(code)
    return matches(residue, pattern: #"(?<![\w$])(?:fs|promises)(?![\w$])"#)
        || matches(residue, pattern: nodeFsModule)
        || matches(withoutPlainImports(residue), pattern: #"\bimport\b"#)
        // A writer name used as a value (`const w = writeFileSync`). It only
        // matters once the fs module is in play: `{open: true}` is data.
        || (matches(code, pattern: nodeFsModule + #"|(?<![\w$])(?:fs|promises)(?![\w$])"#)
            && matches(
                maskingLiteralsAndComments(residue, language: .node),
                pattern: #"(?<![\w$])(?:\#(nodeWriterNames))(?![\w$])(?!\s*\()"#
            ))
}

/// Node modules whose import hands a program file, process or code
/// powers the writer scan does not model.
private let nodeUnmodeledModules =
    #"(?:node:)?(?:fs|fs/promises|child_process|vm|module|worker_threads|inspector|cluster|repl|v8|wasi|process)"#

/// `code` with each static ES import of a bare package name removed
/// (`import {z} from "zod"`, `import "node:path"`). An import of `fs`,
/// `child_process` and the like stays, and so does any specifier that names
/// code by place or carries it inline (`./x.mjs`, `/tmp/x.mjs`, `file:`,
/// `data:`, `http:`), so those still read as unmodeled.
private func withoutPlainImports(_ code: String) -> String {
    let specifier = #"(['"])(?!"# + nodeUnmodeledModules + #"\1)(?![^'"\n]*\.\.)(?:node:)?[@A-Za-z][\w@./-]*\1"#
    let clause = #"(?:[\w$]+\s*,?\s*)?(?:\{[^{}]*\}|\*\s*as\s+[\w$]+)?"#
    let pattern = #"(?<![\w$.])import\s*"# + clause + #"\s*(?:from\s*)?"# + specifier + #"\s*;?"#
    // An import left in place reads as unmodeled.
    return EngineRegex.fixed(pattern).replacingOrKeeping(in: code, with: " ")
}

func nodeFileWrites(_ code: String) -> InterpreterWrites {
    var writes = InterpreterWrites()
    guard let writers = callArguments(in: code, pattern: .nodeWriters),
        let copies = callArguments(in: code, pattern: .nodeCopies),
        let opens = callArguments(in: code, pattern: .nodeOpen)
    else { return InterpreterWrites(paths: [], opaque: true) }
    for arguments in writers { record(arguments.first, into: &writes) }
    for arguments in copies { record(arguments.dropFirst().first, into: &writes) }
    for arguments in opens {
        // A callback (`fs.open(p, (err, fd) => ...)`) is not a mode.
        let modeArguments = arguments.filter { $0.contains("=>") == false && $0.hasPrefix("function") == false }
        if callOpensForWrite(modeArguments, unknownIsWrite: true) { recordOpen(modeArguments, into: &writes) }
    }
    let bareCode = maskingLiteralsAndComments(code, language: .node)
    if nodeFsUseIsUnmodeled(code)
        || matches(code, pattern: #"\bO_(WRONLY|RDWR|CREAT|APPEND|TRUNC)\b"#)
        // Receiver-agnostic fs mutators, however `fs` was obtained. Bare
        // identifiers only: prose in a string ("link: x") is not a call.
        || matches(
            bareCode,
            pattern: #"(?<![\w$])(cp|cpSync|truncate|truncateSync|ftruncate|ftruncateSync|symlink|symlinkSync|link|linkSync|chmod|chmodSync|fchmod|fchmodSync|chown|chownSync|lchown|lchownSync|utimes|utimesSync|futimes|futimesSync|writeSync|writev|writevSync|mkdtemp|mkdtempSync)\s*[(:]"#
        )
        // Bracketed or renamed access: `fs["writeFileSync"](...)`, `{writeFileSync: w}`.
        || matches(code, pattern: #"\[\s*['"`](write|append|createWrite|copy)\w*['"`]\s*\]"#)
        // Renamed destructure (`{writeFileSync: w}`); an object key such as
        // `{open: true}` is only suspect once `fs` or a loader is in play.
        || (matches(bareCode, pattern: #"\b(\#(nodeWriterNames))\s*:"#)
            && matches(bareCode, pattern: #"\b(require|import|process|fs|promises)\b"#))
    {
        writes.opaque = true
    }
    return writes
}

func rubyFileWrites(_ code: String) -> InterpreterWrites {
    var writes = InterpreterWrites()
    if matches(code, pattern: #"\bFile::(WRONLY|RDWR|CREAT|APPEND|TRUNC|EXCL)\b"#) { writes.opaque = true }
    guard let opens = callArguments(in: code, pattern: .rubyOpen, locatingIn: .ruby) else {
        return InterpreterWrites(paths: [], opaque: true)
    }
    for arguments in opens where callOpensForWrite(arguments, unknownIsWrite: true) {
        recordOpen(arguments, into: &writes)
    }
    return writes
}

// MARK: benign eval

/// Removes `eval` uses that cannot run chosen code so the eval markers do
/// not fire on them: `eval("1+1")` over a pure arithmetic string literal
/// (python, node), and perl's trapping block `eval { ... }` (the block's
/// own contents are still scanned). Perl string eval stays.
func removingBenignEval(_ code: String, arithmeticLiterals: Bool, blockEval: Bool) -> String {
    var program = code
    if arithmeticLiterals {
        // A kept `eval(` still fires the marker.
        program = EngineRegex.arithmeticEvalCall.replacingOrKeeping(in: program, with: "0")
    }
    if blockEval {
        program = EngineRegex.perlBlockEval.replacingOrKeeping(in: program, with: "{")
    }
    return program
}

extension EngineRegex {
    static let rubyReadOnlyMode = EngineRegex(
        #"^(?:File|IO)::RDONLY(?:\s*\|\s*(?:File|IO)::(?:BINARY|NONBLOCK|NOCTTY))*$"#)
    static let arithmeticEvalCall = EngineRegex(#"eval\(\s*(["'])[0-9+\-*/%().\s]*\1\s*\)"#)
    static let perlBlockEval = EngineRegex(#"\beval\s*\{"#)
}
