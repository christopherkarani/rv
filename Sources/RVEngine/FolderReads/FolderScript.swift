import RVDomain

/// A program written in the command (`python3 -c`, `node -e`, `ruby -e`)
/// that goes through a folder and prints what its files say.
///
/// Its words are read, not run: which calls list a folder, which names hold
/// the text of a file, and whether one of those is printed. Where that does
/// not come out, nothing is found.
struct FolderScript {
    enum Token: Equatable {
        case name(String)
        case text(String)
        /// `/x/`.
        case pattern(String)
        case sign(Character)
        case newline
    }

    private let tokens: [Token]
    private let isPerl: Bool
    /// Names that hold the text of a file, or a handle on one.
    private var held: Set<String> = []
    /// `EXTS = {".py", ".js"}`, `pat = re.compile("x")`.
    private var constants: [String: [Token]] = [:]

    init(_ code: String, isPerl: Bool = false) {
        tokens = Self.tokens(code)
        self.isPerl = isPerl
        findConstants()
        // `text = open(f).read()`, then `for line in text.splitlines()`.
        for _ in 0..<6 {
            let before = held.count
            findHeld()
            if held.count == before { break }
        }
    }

    // MARK: What it finds

    /// What it does to the lines it prints. Nil: it prints no file's text.
    var printed: [LineStep]? {
        guard tokens.indices.contains(where: { printed(at: $0).map(carries) ?? false }) else { return nil }
        let looks = tokens.indices.flatMap(looked)
        let texts = looks.compactMap { token -> String? in
            switch token {
            case .pattern(let pattern): pattern
            case .text(let text) where text.count > 1: text.map { $0.isLetter || $0.isNumber ? "\($0)" : "\\\($0)" }.joined()
            case .text, .name, .sign, .newline: nil
            }
        }
        return texts.isEmpty ? [] : [.search(LineSearch(pattern: LinePattern(texts: texts, dialect: .extended, foldsCase: true)))]
    }

    /// It reads the files it is given: `sys.argv[1:]`.
    var readsItsArguments: Bool {
        tokens.contains { ["argv", "ARGV", "ARGF", "fileinput", "args"].map(Token.name).contains($0) }
    }

    /// The files of every folder it lists, as `reads` places them.
    func lists(in reads: FolderReads) -> [ListedFiles] {
        tokens.indices.compactMap { list(at: $0, in: reads) }.map { files in
            nameTests.reduce(files) { $0.narrowed(by: $1) }
        }
    }

    // MARK: Folders

    private func list(at index: Int, in reads: FolderReads) -> ListedFiles? {
        guard let name = name(index), let call = call(index) ?? (name == "readdir" ? words(index, index) : nil) else { return nil }
        let given = texts(in: call).first
        let isTold = given != nil || call.count <= 2
        switch name {
        case "walk", "walkSync":
            return ListedFiles(reads.path(given ?? "."))
        case "listdir", "scandir", "readdirSync", "readdir", "readDirSync", "readDir", "children", "entries", "each_child", "opendir":
            let goesDeeper = isTold == false || tokens[call].contains(.name("recursive"))
            return ListedFiles(reads.path(given ?? "."), depth: goesDeeper ? nil : 1)
        case "iterdir", "rglob":
            return ListedFiles(
                reads.path(owner(of: index) ?? "."), depth: name == "rglob" ? nil : 1,
                test: given.map { .name($0, foldsCase: false) } ?? .yes)
        case "glob", "iglob", "globSync":
            // `Path("src").glob("*")` takes hidden files, `glob.glob("*")` does not.
            let owner = owner(of: index)
            let pattern = (owner.map(FolderReads.lead) ?? "") + (given ?? "*")
            let takesHidden = owner != nil || tokens[call].contains { $0 == .name("include_hidden") || $0 == .name("FNM_DOTMATCH") }
            return reads.files(like: pattern, takesHidden: takesHidden)
        default:
            return nil
        }
    }

    /// `src` in `Path("src").rglob(…)`. Empty for a path it does not spell.
    private func owner(of index: Int) -> String? {
        let before = tokens[words(statementStart(index), index)]
        guard let path = before.lastIndex(where: { $0 == .name("Path") || $0 == .name("PosixPath") }) else {
            return index > 1 && name(index - 2).map { constants[$0] == nil && $0 != "glob" && $0 != "Dir" && $0 != "fs" } ?? false ? "" : nil
        }
        return texts(in: words(path, index)).first ?? ""
    }

    // MARK: Names it takes

    /// `if f.endswith(".py")`, `if f.startswith("."): continue`,
    /// `/\.js$/.test(f)`.
    private var nameTests: [NameTest] {
        tokens.indices.compactMap { index in
            if case .pattern(let ending) = tokens[index], ending.hasPrefix("\\."), ending.hasSuffix("$") {
                return .named(LinePattern(texts: [ending], dialect: .extended))
            }
            guard let name = name(index) else { return nil }
            let end = conditionEnd(index)
            let globs: [NameTest] = literals(in: words(index + 1, end)).compactMap { token in
                guard case .text(let text) = token, text.isEmpty == false else { return nil }
                switch name {
                case "endswith", "endsWith", "end_with", "suffix", "splitext", "extname", "ext": return .name("*" + text, foldsCase: false)
                case "startswith", "startsWith", "start_with": return .name(text + "*", foldsCase: false)
                case "fnmatch", "filter": return text.contains("*") ? .name(text, foldsCase: false) : nil
                default: return nil
                }
            }
            guard globs.isEmpty == false, carries(words(statementStart(index), index)) == false else { return nil }
            return isLeftOut(index, end) ? .not(.any(globs)) : .any(globs)
        }
    }

    /// `if not X:` and `if X: continue` both leave out what X takes.
    private func isLeftOut(_ index: Int, _ end: Int) -> Bool {
        let start = tokens[..<index].lastIndex { [.name("if"), .name("unless"), .name("and"), .name("or"), .newline, .sign(";")].contains($0) }
        let before = tokens[words(start ?? 0, index)]
        let isNegated = before.contains { [.name("not"), .sign("!"), .name("unless")].contains($0) }
        let after = tokens[words(end, tokens.count)].first { [.sign(":"), .sign(")"), .sign("{"), .newline].contains($0) == false }
        return isNegated != [.name("continue"), .name("next"), .name("return")].contains(after)
    }

    // MARK: Text it holds

    private mutating func findConstants() {
        for index in tokens.indices {
            guard let name = name(index), index + 2 < tokens.count, tokens[index + 1] == .sign("="), tokens[index + 2] != .sign("=")
            else { continue }
            let value = tokens[words(index + 2, conditionEnd(index + 2, stopsAtColon: false))]
            let calls = value.indices.compactMap { call($0) == nil ? nil : self.name($0) }
            let words = value.filter { if case .text = $0 { true } else if case .pattern = $0 { true } else { false } }
            if words.isEmpty == false, calls.allSatisfy({ ["compile", "RegExp", "set", "frozenset", "Set", "tuple"].contains($0) }) {
                constants[name] = calls.contains("compile") || calls.contains("RegExp") ? words.map(\.asPattern) : Array(words)
            }
        }
    }

    private mutating func findHeld() {
        for index in tokens.indices {
            guard case .name(let word) = tokens[index] else { continue }
            let next = index + 1 < tokens.count ? tokens[index + 1] : .newline
            if word == "for" || word == "foreach" {
                guard let turn = tokens[words(index, tokens.count)].firstIndex(where: { $0 == .name("in") || $0 == .name("of") }),
                      carries(words(turn + 1, conditionEnd(turn + 1)))
                else { continue }
                let counts = name(turn + 1) == "enumerate"
                held.formUnion(names(in: words(index + 1, turn)).dropFirst(counts ? 1 : 0))
            } else if word == "as" {
                if let name = name(index + 1), carries(words(statementStart(index), index)) { held.insert(name) }
            } else if word == "open", isPerl, let call = call(index) {
                if isRead(index), let handle = names(in: call).first(where: { $0 != "my" }) { held.formUnion([handle, "_"]) }
            } else if next == .sign("="), index + 2 < tokens.count, ["=", ">", "~"].map(Token.sign).contains(tokens[index + 2]) == false {
                if carries(words(index + 2, conditionEnd(index + 2, stopsAtColon: false))) { held.insert(word) }
            } else if next == .sign("."), let adds = name(index + 2), Self.collects.contains(adds), let call = call(index + 2) {
                if carries(call) { held.insert(word) }
            } else if next == .sign("+") || next == .sign("|"), index + 2 < tokens.count, tokens[index + 2] == .sign("=") {
                if carries(words(index + 3, conditionEnd(index + 3, stopsAtColon: false))) { held.insert(word) }
            }
        }
        // `text.split("\n").forEach(line => …)`, `File.foreach(f) { |line| … }`.
        for index in tokens.indices {
            if tokens[index] == .sign(">"), index > 1, tokens[index - 1] == .sign("=") {
                let first = tokens[index - 2] == .sign(")") ? opener(of: index - 2) : index - 2
                hold(words(first, index - 1), from: first)
            } else if tokens[index] == .sign("|"), index > 0, tokens[index - 1] == .sign("{") || tokens[index - 1] == .name("do"),
                      let close = tokens[words(index + 1, tokens.count)].firstIndex(of: .sign("|")) {
                hold(words(index + 1, close), from: index - 1)
            }
        }
    }

    /// The names in `names` hold what is called right before `index`.
    private mutating func hold(_ range: Range<Int>, from index: Int) {
        var start = statementStart(index)
        // Inside a call's brackets: what the call is made on.
        if start > 0, tokens[start - 1] == .sign("(") { start = statementStart(start - 1) }
        if carries(words(start, index)) { held.formUnion(names(in: range)) }
    }

    /// Whether the words in `range` give text of a file, and not its length.
    private func carries(_ range: Range<Int>) -> Bool {
        var index = range.lowerBound
        while index < range.upperBound {
            defer { index += 1 }
            switch tokens[index] {
            case .text(let text):
                if text.contains(where: { "{$".contains($0) }), text.split(whereSeparator: { $0.isLetter == false && $0 != "_" && $0.isNumber == false })
                    .contains(where: { held.contains(String($0)) }) { return true }
            case .name(let name):
                if Self.measures.contains(name), let call = call(index) { index = call.upperBound - 1; continue }
                let isMember = index > 0 && tokens[index - 1] == .sign(".")
                guard isRead(index) || (held.contains(name) && isMember == false) else { continue }
                let end = chainEnd(index)
                if tokens[words(index, end)].contains(where: { Self.measures.map(Token.name).contains($0) }) == false { return true }
                index = max(index, end - 1)
            case .pattern, .sign, .newline:
                continue
            }
        }
        return false
    }

    private func isRead(_ index: Int) -> Bool {
        guard let name = name(index), let call = call(index) else { return false }
        let isOfFile = index > 1 && ["File", "IO", "Bun"].contains(self.name(index - 2))
        guard Self.readers.contains(name) || (isOfFile && ["read", "open", "file", "foreach", "binread"].contains(name)) else { return false }
        // `open(f, "w")`
        return texts(in: call).contains { ["w", "a", "wb", "ab", "w+", "a+", "x"].contains($0) || $0.hasPrefix(">") } == false
    }

    // MARK: Text it prints

    /// The words a print at `index` writes out.
    private func printed(at index: Int) -> Range<Int>? {
        guard let name = name(index), Self.printers.contains(name) || Self.writers.contains(name) else { return nil }
        // `console.log`, `sys.stdout.write`; any other `x.log()` prints nothing.
        if name == "log" || name == "write" || name == "error" || name == "info" {
            guard index > 1, let owner = self.name(index - 2), ["console", "stdout", "stderr", "STDOUT"].contains(owner) else { return nil }
        }
        if let call = call(index) { return call }
        let end = conditionEnd(index + 1, stopsAtColon: false)
        // Perl's `print` alone writes `$_`.
        if isPerl, end == index + 1, held.contains("_") { return tokens.firstIndex(of: .name("_")).map { words($0, $0 + 1) } }
        return words(index + 1, end)
    }

    /// What it looks for in the text it holds: `if "TODO" in line`,
    /// `re.findall("x", text)`. Nothing when it prints the lines without.
    private func looked(at index: Int) -> [Token] {
        guard let name = name(index) else { return [] }
        let range: Range<Int>
        if name == "if" || name == "elif" {
            range = words(index + 1, conditionEnd(index + 1))
            if isLeftOut(index + 2 < range.upperBound ? range.upperBound - 1 : index, range.upperBound) { return [] }
        } else if Self.searches.contains(name), let call = call(index) {
            range = words(statementStart(index), call.upperBound)
        } else {
            return []
        }
        return carries(range) ? literals(in: range) : []
    }

    // MARK: Words

    /// The words from `start` up to `end`: none when `end` comes first.
    private func words(_ start: Int, _ end: Int) -> Range<Int> {
        let start = min(max(start, 0), tokens.count)
        return start..<min(max(start, end), tokens.count)
    }

    private func name(_ index: Int) -> String? {
        guard tokens.indices.contains(index), case .name(let name) = tokens[index] else { return nil }
        return name
    }

    private func names(in range: Range<Int>) -> [String] {
        range.compactMap(name).filter { ["const", "let", "var", "my"].contains($0) == false }
    }

    private func texts(in range: Range<Int>) -> [String] {
        literals(in: range).compactMap { if case .text(let text) = $0 { text } else { nil } }
    }

    /// The texts and patterns in `range`, and those its names stand for.
    private func literals(in range: Range<Int>) -> [Token] {
        range.flatMap { index -> [Token] in
            switch tokens[index] {
            case .text, .pattern: [tokens[index]]
            case .name(let name): constants[name] ?? []
            case .sign, .newline: []
            }
        }
    }

    /// The brackets after the name at `index`, with both of them.
    private func call(_ index: Int) -> Range<Int>? {
        guard index + 1 < tokens.count, name(index) != nil, tokens[index + 1] == .sign("(") else { return nil }
        return words(index + 1, closer(of: index + 1))
    }

    /// Past the bracket that closes the one at `open`.
    private func closer(of open: Int) -> Int {
        var depth = 0
        for index in words(open, tokens.count) {
            depth += tokens[index].turn
            if depth == 0 { return index + 1 }
        }
        return tokens.count
    }

    private func opener(of close: Int) -> Int {
        var depth = 0
        for index in stride(from: close, through: 0, by: -1) {
            depth += tokens[index].turn
            if depth == 0 { return index }
        }
        return 0
    }

    /// Past `open(f).read().strip()`.
    private func chainEnd(_ start: Int) -> Int {
        var index = start + 1
        while index < tokens.count {
            if tokens[index] == .sign("(") || tokens[index] == .sign("[") {
                index = closer(of: index)
            } else if tokens[index] == .sign("."), name(index + 1) != nil {
                index += 2
            } else {
                break
            }
        }
        return min(index, tokens.count)
    }

    /// Where the statement or the brackets around `index` begin.
    private func statementStart(_ index: Int) -> Int {
        var depth = 0
        for at in stride(from: index - 1, through: 0, by: -1) {
            depth += tokens[at].turn
            if depth > 0 || (depth == 0 && [.newline, .sign(";")].contains(tokens[at])) { return at + 1 }
        }
        return 0
    }

    /// Where the condition or the value that begins at `start` ends.
    private func conditionEnd(_ start: Int, stopsAtColon: Bool = true) -> Int {
        var depth = 0
        for index in words(start, tokens.count) {
            let token = tokens[index]
            if depth == 0 {
                if [.newline, .sign(";"), .name("if"), .name("unless")].contains(token) || token.turn < 0 { return index }
                if stopsAtColon, [.sign(":"), .sign("{"), .name("for"), .name("then")].contains(token) { return index }
            }
            depth += token.turn
            // `if (x) print(y)`
            if stopsAtColon, depth == 0, index > start, tokens[start] == .sign("("), token == .sign(")"), closer(of: start) == index + 1 {
                return index + 1
            }
        }
        return max(start, tokens.count)
    }
}

extension FolderScript.Token {
    fileprivate var turn: Int {
        switch self {
        case .sign("("), .sign("["), .sign("{"): 1
        case .sign(")"), .sign("]"), .sign("}"): -1
        case .sign, .name, .text, .pattern, .newline: 0
        }
    }

    fileprivate var asPattern: Self {
        if case .text(let text) = self { .pattern(text) } else { self }
    }
}

extension FolderScript {
    private static let readers: Set<String> = [
        "open", "read_text", "read_bytes", "readFileSync", "readFile", "createReadStream", "readTextFile", "readTextFileSync",
        "readlines", "file_get_contents", "fopen", "file", "readfile",
    ]
    private static let printers: Set<String> = [
        "print", "log", "error", "info", "write", "puts", "p", "pp", "pprint", "echo", "say", "printf", "print_r", "var_dump",
    ]
    /// Sends it on.
    private static let writers: Set<String> = ["post", "fetch", "urlopen", "request", "sendall"]
    private static let collects: Set<String> = ["append", "extend", "add", "update", "push", "insert", "unshift", "concat"]
    private static let searches: Set<String> = [
        "search", "findall", "finditer", "match", "matchAll", "scan", "grep", "filter", "select", "find", "preg_match", "preg_match_all",
    ]
    /// Say something about a text and not what is in it.
    private static let measures: Set<String> = [
        "len", "length", "size", "count", "bytesize", "bool", "any", "all", "hash", "md5", "sha1", "sha256", "sha512", "createHash",
        "hexdigest", "strlen", "exists", "existsSync", "isfile", "statSync", "stat", "getsize", "file?",
    ]

    /// Cuts a program into words, in the ways its languages share.
    private static func tokens(_ code: String) -> [Token] {
        var tokens: [Token] = []
        var rest = code[...]
        while let first = rest.first {
            if first.isNewline {
                rest.removeFirst()
                tokens.append(.newline)
            } else if first.isWhitespace || "$@".contains(first) {
                // `$line`, `@lines`: the name alone.
                rest.removeFirst()
            } else if first == "#" || rest.hasPrefix("//") {
                rest = rest.drop { $0.isNewline == false }
            } else if first.isLetter || first.isNumber || first == "_" {
                let name = rest.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
                rest = rest[name.endIndex...]
                // `r"…"`, `f"…"`
                let isPrefix = name.count < 3 && rest.first.map { "\"'".contains($0) } ?? false
                if isPrefix == false { tokens.append(.name(String(name))) }
            } else if "\"'`".contains(first) {
                let triple = String(repeating: first, count: 3)
                let quote = rest.hasPrefix(triple) ? triple : String(first)
                tokens.append(.text(quoted(&rest, by: quote)))
            } else if first == "/", opensPattern(after: tokens.last) {
                tokens.append(.pattern(quoted(&rest, by: "/")))
                rest = rest.drop(while: \.isLetter)
            } else {
                rest.removeFirst()
                tokens.append(.sign(first))
            }
        }
        return tokens
    }

    private static func quoted(_ rest: inout Substring, by quote: String) -> String {
        rest = rest.dropFirst(quote.count)
        var text = ""
        while let character = rest.popFirst() {
            if character == "\\" {
                text.append(character)
                if let next = rest.popFirst() { text.append(next) }
            } else if String(character) == quote.prefix(1), rest.hasPrefix(quote.dropFirst()) {
                rest = rest.dropFirst(quote.count - 1)
                break
            } else {
                text.append(character)
            }
        }
        return text
    }

    /// A `/` after a name or a bracket divides.
    private static func opensPattern(after last: Token?) -> Bool {
        switch last {
        case nil, .newline?: true
        case .sign(let sign)?: ")]}".contains(sign) == false
        case .name(let name)?: ["if", "unless", "and", "or", "not", "return", "when"].contains(name)
        case .text?, .pattern?: false
        }
    }
}
