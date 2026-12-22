import Foundation
import RVTestLaws

// Meaning-preserving rewrites of a shell command, for the metamorphic
// shell-matcher tests (ShellMetamorphicTests). Every rewrite here keeps
// what bash runs: the same programs with the same argv, in the same order.
// A rewrite that could change that (a glob, `~`, a word in assignment
// position, a reserved word, an external prefix on a builtin, brace or IFS
// tricks next to each other) is never generated. When you add a rewrite,
// check it in bash first: a rewrite that changes meaning turns every
// finding it produces into noise.

/// One step. A chain of steps applies in order: word-level steps first
/// (they need the seed's words), then line wrappers in chain order.
enum ShellRewrite: Hashable, Sendable, CustomStringConvertible {
    /// Respell the word at this token index.
    case spell(Int, WordSpelling)
    /// Replace the single space after this token index.
    case separator(Int, WordSeparator)
    /// Put a prefix in front of the segment that starts at this token index.
    case prefix(Int, CommandPrefix)
    /// Wrap the whole line.
    case wrap(LineWrapper)

    /// Coarse class, one per case of the nested enum: the exhaustive pass
    /// tries every class once per seed.
    var kind: String {
        switch self {
        case .spell(_, let spelling): "spell.\(spelling.kind)"
        case .separator(_, let separator): "separator.\(separator.rawValue)"
        case .prefix(_, let prefix): "prefix.\(prefix.label)"
        case .wrap(let wrapper): "wrap.\(wrapper.rawValue)"
        }
    }

    var description: String {
        switch self {
        case .spell(let index, let spelling): "word \(index) \(spelling)"
        case .separator(let index, let separator): "gap after word \(index) as \(separator.rawValue)"
        case .prefix(let index, let prefix): "prefix `\(prefix.rawValue)` on word \(index)"
        case .wrap(let wrapper): "wrap in \(wrapper.rawValue)"
        }
    }
}

enum WordSpelling: Hashable, Sendable, CustomStringConvertible {
    case singleQuoted               // 'rm'
    case doubleQuoted               // "rm"
    case ansiC                      // $'rm'
    case braceAlternative           // {rm,}  (bash drops the empty word)
    case variable                   // mt0=rm; $mt0
    case quotedVariable             // mt0=rm; "${mt0}"
    case commandSubstitution        // $(printf %s rm)
    case backticks                  // `printf %s rm`
    case quotedTail(Int)            // r'm'
    case emptyQuotes(Int)           // r''m
    case emptyDoubleQuotes(Int)     // r""m
    case backslash(Int)             // r\m
    case hexEscape(Int)             // $'\x72'm
    case lineContinuation(Int)      // r\<newline>m

    var kind: String {
        switch self {
        case .singleQuoted: "singleQuoted"
        case .doubleQuoted: "doubleQuoted"
        case .ansiC: "ansiC"
        case .braceAlternative: "braceAlternative"
        case .variable: "variable"
        case .quotedVariable: "quotedVariable"
        case .commandSubstitution: "commandSubstitution"
        case .backticks: "backticks"
        case .quotedTail: "quotedTail"
        case .emptyQuotes: "emptyQuotes"
        case .emptyDoubleQuotes: "emptyDoubleQuotes"
        case .backslash: "backslash"
        case .hexEscape: "hexEscape"
        case .lineContinuation: "lineContinuation"
        }
    }

    var description: String {
        switch self {
        case .quotedTail(let at), .emptyQuotes(let at), .emptyDoubleQuotes(let at),
             .backslash(let at), .hexEscape(let at), .lineContinuation(let at):
            "\(kind) at \(at)"
        default:
            kind
        }
    }

    /// Every spelling valid for `word`, all positions.
    static func all(for word: String) -> [WordSpelling] {
        let count = word.utf8.count
        var out: [WordSpelling] = [
            .singleQuoted, .doubleQuoted, .ansiC, .variable, .quotedVariable,
            .commandSubstitution, .backticks,
        ]
        // `{a,b,}` would be three words; `{a,}` with a comma inside is not ours.
        if word.contains(",") == false {
            out.append(.braceAlternative)
        }
        out += (1..<max(1, count)).map(WordSpelling.quotedTail)
        out += (0...count).map(WordSpelling.emptyQuotes)
        out += (0...count).map(WordSpelling.emptyDoubleQuotes)
        out += (0..<count).map(WordSpelling.backslash)
        out += (0..<count).map(WordSpelling.hexEscape)
        out += (1..<max(1, count)).map(WordSpelling.lineContinuation)
        return out
    }

    /// The respelled word, and an assignment to run before the line.
    func apply(to word: String, index: Int) -> (text: String, assignment: String?) {
        let bytes = Array(word.utf8)
        func head(_ at: Int) -> String { String(decoding: bytes[..<at], as: UTF8.self) }
        func tail(_ at: Int) -> String { String(decoding: bytes[at...], as: UTF8.self) }
        let name = "mt\(index)"
        switch self {
        case .singleQuoted: return ("'\(word)'", nil)
        case .doubleQuoted: return ("\"\(word)\"", nil)
        case .ansiC: return ("$'\(word)'", nil)
        case .braceAlternative: return ("{\(word),}", nil)
        case .variable: return ("$\(name)", "\(name)=\(word)")
        case .quotedVariable: return ("\"${\(name)}\"", "\(name)=\(word)")
        case .commandSubstitution: return ("$(printf %s \(word))", nil)
        case .backticks: return ("`printf %s \(word)`", nil)
        case .quotedTail(let at): return (head(at) + "'" + tail(at) + "'", nil)
        case .emptyQuotes(let at): return (head(at) + "''" + tail(at), nil)
        case .emptyDoubleQuotes(let at): return (head(at) + "\"\"" + tail(at), nil)
        case .backslash(let at): return (head(at) + "\\" + tail(at), nil)
        case .hexEscape(let at):
            let hex = String(bytes[at], radix: 16)
            let escape = "$'\\x" + (hex.count == 1 ? "0" + hex : hex) + "'"
            return (head(at) + escape + tail(at + 1), nil)
        case .lineContinuation(let at): return (head(at) + "\\\n" + tail(at), nil)
        }
    }
}

enum WordSeparator: String, Hashable, Sendable, CaseIterable {
    case tab
    case doubleSpace
    case ifs            // ${IFS}: unquoted, so bash splits there
    case continuation   // space, backslash, newline

    var text: String {
        switch self {
        case .tab: "\t"
        case .doubleSpace: "  "
        case .ifs: "${IFS}"
        case .continuation: " \\\n"
        }
    }
}

enum CommandPrefix: String, Hashable, Sendable, CaseIterable {
    case command = "command"
    case env = "env"
    case nohup = "nohup"
    case nice = "nice"
    case exec = "exec"
    case assignment = "MT_X=1"
    case envAssignment = "env MT_X=1"

    var label: String {
        switch self {
        case .assignment: "assignment"
        case .envAssignment: "envAssignment"
        default: rawValue
        }
    }

    /// Runs the program as an external process, so a builtin (`cd`,
    /// `export`) would lose its effect on the shell.
    var isExternal: Bool {
        switch self {
        case .env, .nohup, .nice, .envAssignment, .exec: true
        case .command, .assignment: false
        }
    }
}

enum LineWrapper: String, Hashable, Sendable, CaseIterable {
    case bashC = "bash -c"
    case eval = "eval"
    case subshell = "subshell"
    case braceGroup = "brace group"
    case function = "function"
    case ifTrue = "if true"
    case trueAnd = "true &&"
    case trailingTrue = "trailing true"
    case comment = "trailing comment"
    case leadingBlank = "leading blank"
    case commandSubstitution = "echo $()"

    /// Wrappers close on a new line, so a trailing comment or `&` in the
    /// line cannot swallow or break the closer.
    func apply(_ line: String) -> String {
        switch self {
        case .bashC: "bash -c " + shellSingleQuoted(line)
        case .eval: "eval " + shellSingleQuoted(line)
        case .subshell: "( " + line + "\n)"
        case .braceGroup: "{ " + line + "\n}"
        case .function: "mtf() {\n" + line + "\n}\nmtf"
        case .ifTrue: "if true; then\n" + line + "\nfi"
        case .trueAnd: "true && " + line
        case .trailingTrue: line + "\ntrue"
        case .comment: line + " # note"
        case .leadingBlank: " \t" + line
        // The blank keeps a line that starts with `(` from reading as `$((`.
        case .commandSubstitution: "echo \"$( " + line + "\n)\""
        }
    }
}

func shellSingleQuoted(_ text: String) -> String {
    "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// A seed command split into words, when every token is a plain word or a
/// list/pipe operator. Only such seeds get word-level rewrites; any other
/// seed gets line wrappers only.
struct PlainWords: Sendable {
    static let operators: Set<String> = ["&&", "||", ";", "|"]
    static let reserved: Set<String> = [
        "if", "then", "else", "elif", "fi", "case", "esac", "for", "select", "while",
        "until", "do", "done", "in", "function", "time", "coproc",
    ]
    /// Builtins whose effect an external prefix (`env cd`) would lose.
    static let builtins: Set<String> = [
        "cd", "pushd", "popd", "export", "unset", "alias", "unalias", "set", "source", ".",
        "eval", "exec", "read", "shopt", "trap", "umask", "ulimit", "declare", "typeset",
        "local", "readonly", "hash", "builtin", "command", "wait", "exit", "return",
        "shift", "let", "getopts", "enable", "history", "fc", "jobs", "fg", "bg", "disown",
        "suspend", "times", "type", ":", "mapfile", "readarray", "complete",
    ]

    let tokens: [String]
    /// Token index of each segment's first word.
    let segmentStarts: [Int]

    init?(_ command: String) {
        let tokens = command.split(separator: " ").map(String.init)
        guard let first = tokens.first, let last = tokens.last,
            Self.operators.contains(first) == false, Self.operators.contains(last) == false
        else { return nil }
        var starts = [0]
        for (index, token) in tokens.enumerated() {
            if Self.operators.contains(token) {
                guard Self.operators.contains(tokens[index + 1]) == false else { return nil }
                starts.append(index + 1)
            } else if token.utf8.allSatisfy(Self.isPlainByte) == false {
                return nil
            }
        }
        self.tokens = tokens
        segmentStarts = starts
    }

    static func isPlainByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"):
            true
        default:
            "_./:@%+,=-".utf8.contains(byte)
        }
    }

    func isOperator(_ index: Int) -> Bool { Self.operators.contains(tokens[index]) }

    func segmentStart(of index: Int) -> Int { segmentStarts.last { $0 <= index } ?? 0 }

    /// A leading `NAME=value` of its segment (and every one before it).
    func isAssignment(_ index: Int) -> Bool {
        (segmentStart(of: index)...index).allSatisfy { Self.looksLikeAssignment(tokens[$0]) }
    }

    static func looksLikeAssignment(_ token: String) -> Bool {
        guard let equals = token.firstIndex(of: "=") else { return false }
        var name = token[..<equals]
        if name.hasSuffix("+") { name = name.dropLast() }
        guard let head = name.first, head == "_" || head.isLetter else { return false }
        return name.allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }

    /// A word whose spelling may change without changing what bash runs.
    func isRespellable(_ index: Int) -> Bool {
        isOperator(index) == false && Self.reserved.contains(tokens[index]) == false
            && isAssignment(index) == false
    }

    /// Every valid single step for this seed's words.
    func candidates() -> [ShellRewrite] {
        var out: [ShellRewrite] = []
        for index in tokens.indices where isRespellable(index) {
            out += WordSpelling.all(for: tokens[index]).map { .spell(index, $0) }
        }
        for gap in tokens.indices.dropLast() {
            for separator in WordSeparator.allCases where separator != .ifs || canSplitOnIFS(after: gap) {
                out.append(.separator(gap, separator))
            }
        }
        for start in segmentStarts where isRespellable(start) {
            for prefix in CommandPrefix.allCases {
                if prefix.isExternal, Self.builtins.contains(tokens[start]) { continue }
                // `exec` ends the shell: anything after it would never run.
                if prefix == .exec, start != segmentStarts.last { continue }
                out.append(.prefix(start, prefix))
            }
        }
        return out
    }

    /// `a${IFS}b` splits into `a` and `b` only where neither is an operator,
    /// a reserved word or an assignment (assignments are not split).
    func canSplitOnIFS(after gap: Int) -> Bool {
        isRespellable(gap) && isRespellable(gap + 1)
    }

    func render(_ chain: [ShellRewrite]) -> String {
        var spelled = tokens
        var assignments: [(Int, String)] = []
        var prefixes: [Int: CommandPrefix] = [:]
        var separators: [Int: WordSeparator] = [:]
        for step in chain {
            switch step {
            case .spell(let index, let spelling):
                let (text, assignment) = spelling.apply(to: tokens[index], index: index)
                spelled[index] = text
                if let assignment { assignments.append((index, assignment)) }
            case .separator(let gap, let separator):
                separators[gap] = separator
            case .prefix(let start, let prefix):
                prefixes[start] = prefix
            case .wrap:
                break
            }
        }
        var line = assignments.sorted { $0.0 < $1.0 }.map { $0.1 + "; " }.joined()
        for index in tokens.indices {
            if let prefix = prefixes[index] { line += prefix.rawValue + " " }
            line += spelled[index]
            if index < tokens.count - 1 { line += separators[index]?.text ?? " " }
        }
        return line
    }
}

/// A known-deny command and the rewrites that apply to it.
struct RewriteSeed: Sendable {
    var id: String
    var command: String
    var words: PlainWords?

    init(id: String, command: String) {
        self.id = id
        self.command = command
        words = PlainWords(command)
    }

    func candidates() -> [ShellRewrite] {
        (words?.candidates() ?? []) + LineWrapper.allCases.map(ShellRewrite.wrap)
    }

    func render(_ chain: [ShellRewrite]) -> String {
        var line = words?.render(chain) ?? command
        for case .wrap(let wrapper) in chain {
            line = wrapper.apply(line)
        }
        return line
    }

    /// Whether `step` can join `chain` without two steps fighting over one
    /// spot, or a brace alternative meeting an `${IFS}` split (`{rm,}${IFS}x`
    /// expands to `rm x x`).
    static func compatible(_ step: ShellRewrite, with chain: [ShellRewrite]) -> Bool {
        chain.allSatisfy { other in
            switch (step, other) {
            case (.spell(let a, _), .spell(let b, _)): a != b
            case (.separator(let a, _), .separator(let b, _)): a != b
            case (.prefix(let a, _), .prefix(let b, _)): a != b
            case (.spell(let word, .braceAlternative), .separator(let gap, .ifs)),
                 (.separator(let gap, .ifs), .spell(let word, .braceAlternative)):
                gap != word && gap != word - 1
            default: true
            }
        }
    }

    /// Two to four compatible steps drawn from `candidates`.
    static func randomChain(
        from candidates: [ShellRewrite],
        using random: inout SplitMix64
    ) -> [ShellRewrite] {
        let length = Int.random(in: 2...4, using: &random)
        var chain: [ShellRewrite] = []
        for _ in 0..<(length * 4) where chain.count < length {
            let step = candidates.randomElement(using: &random)!
            if compatible(step, with: chain) { chain.append(step) }
        }
        return chain
    }

    /// Drops steps one at a time while `stillFails` holds: the shortest
    /// chain this greedy pass finds that still fails. Dropping steps never
    /// makes a compatible chain incompatible.
    static func shrink(
        _ chain: [ShellRewrite],
        stillFails: ([ShellRewrite]) -> Bool
    ) -> [ShellRewrite] {
        var current = chain
        var index = 0
        while index < current.count {
            var shorter = current
            shorter.remove(at: index)
            if shorter.isEmpty == false, stillFails(shorter) {
                current = shorter
            } else {
                index += 1
            }
        }
        return current
    }
}
