/// One typed parse of shell text: the command structure bash reads (lists,
/// pipelines, simple and compound commands, redirects, heredocs) with each
/// word split into the parts that decide what it expands to. A part is
/// either static (literal, quoted, escaped, a line continuation, a decoded
/// ANSI-C string) or dynamic (a parameter, a substitution, a glob, a tilde).
///
/// The parser is pure and total: every input yields a `ParseResult`, and
/// anything it could not read exactly is recorded in `coverage` (and, for
/// text the shells may split differently, in `ambiguous`), never dropped.
/// Callers fail closed on partial coverage; see `Coverage`.
///
/// Every span is a UTF-8 byte range into the parsed text.
public enum ShellSyntax {
    /// A UTF-8 byte range into the parsed text.
    public struct Span: Sendable, Hashable {
        public var utf8: Range<Int>

        public init(_ utf8: Range<Int>) {
            self.utf8 = utf8
        }
    }

    /// One piece of a word, as written.
    public indirect enum WordPart: Sendable, Hashable {
        /// Unquoted text with no shell meaning (no quote, expansion, glob or brace).
        case literal(String)
        /// `'x'`: the text between the quotes.
        case singleQuoted(String)
        /// `"a$b"`: only literal, escaped, line continuation, parameter,
        /// substitution and arithmetic parts occur inside.
        case doubleQuoted([WordPart])
        /// `\x` (unquoted), or `\$` `` \` `` `\"` `\\` inside double quotes.
        case escaped(Character)
        /// `\` + newline outside single quotes: removed before the word is read.
        case lineContinuation
        /// `$'…'`: `raw` is the text between the quotes; `decoded` is nil when
        /// an escape is not modelled or the result is not valid UTF-8.
        case ansiC(raw: String, decoded: String?)
        /// `$x`, `${x}`, `${x:-y}`, `$1`, `$@`, `${IFS}`.
        case parameter(Parameter)
        /// `$(…)` or `` `…` ``: the body, parsed.
        case commandSubstitution(Script, backtick: Bool)
        /// `$((…))`: the expression text, and the parameters and
        /// substitutions bash expands inside it before evaluating
        /// (`$(( $(cmd) + 1 ))` runs `cmd`).
        case arithmetic(String, expansions: [WordPart])
        /// `<(…)` (or zsh `=(…)`), and `>(…)` when `out`.
        case processSubstitution(Script, out: Bool)
        /// `{a,b}` (or a `{1..3}` sequence, spelled out): one part list per
        /// alternative. Bash and zsh expand it into several words.
        case brace([[WordPart]])
        /// Unquoted `*`, `?` or a `[…]` bracket expression.
        case glob(String)
        /// `~` or `~user` at the start of a word (or after `=`/`:` in an assignment).
        case tilde(user: String?)
    }

    /// A parameter expansion.
    public struct Parameter: Sendable, Hashable {
        /// The name as written, with a `#` (length) or `!` (indirection)
        /// prefix and any `[subscript]`: `x`, `1`, `@`, `#x`, `a[0]`.
        public var name: String
        /// The operator after the name in `${…}`, such as `:-`, `#`, `/`.
        public var op: String?
        /// The text after the operator, parsed (it can hold substitutions).
        public var operand: [WordPart]
        /// Inside double quotes (or a heredoc body): no word splitting.
        public var quoted: Bool
        /// Parameters and substitutions inside the `[subscript]`, which bash
        /// expands (`${a[$(cmd)]}` runs `cmd`).
        public var expansions: [WordPart]

        public init(
            name: String, op: String? = nil, operand: [WordPart] = [], quoted: Bool = false,
            expansions: [WordPart] = []
        ) {
            self.name = name
            self.op = op
            self.operand = operand
            self.quoted = quoted
            self.expansions = expansions
        }
    }

    /// One shell word.
    public struct Word: Sendable, Hashable {
        public var parts: [WordPart]
        public var span: Span

        public init(parts: [WordPart], span: Span) {
            self.parts = parts
            self.span = span
        }
    }

    /// The shells whose readings of a word differ (brace expansion today).
    public enum Dialect: Sendable, Hashable, CaseIterable {
        case bash
        case zsh
        case posixSh
    }

    public enum RedirectOp: String, Sendable, Hashable, CaseIterable {
        case input = "<"
        case output = ">"
        case append = ">>"
        case clobber = ">|"
        case readWrite = "<>"
        case heredoc = "<<"
        case heredocStrippingTabs = "<<-"
        case hereString = "<<<"
        case duplicateOutput = ">&"
        case duplicateInput = "<&"
        case outputAndError = "&>"
        case appendOutputAndError = "&>>"
    }

    /// A heredoc's body as the shell reads it.
    public struct Heredoc: Sendable, Hashable {
        /// The delimiter after quote removal.
        public var delimiter: String
        /// The delimiter was quoted, so the body is literal text.
        public var quoted: Bool
        public var stripsTabs: Bool
        /// The body text (leading tabs removed for `<<-`).
        public var body: String
        /// The body's parts: one `.literal` when quoted, else parsed the way an
        /// unquoted heredoc expands (parameters and substitutions run).
        public var parts: [WordPart]
        /// Where the body sits in the parsed text, delimiter line excluded.
        public var bodySpan: Span?
        /// False when the text ended before the delimiter line.
        public var terminated: Bool
        /// Order of the `<<` operator in the text; pairs the body with its
        /// operator while parsing. Not part of equality.
        var ordinal: Int

        public init(
            delimiter: String, quoted: Bool, stripsTabs: Bool, body: String, parts: [WordPart],
            bodySpan: Span?, terminated: Bool
        ) {
            self.init(
                delimiter: delimiter, quoted: quoted, stripsTabs: stripsTabs, body: body, parts: parts,
                bodySpan: bodySpan, terminated: terminated, ordinal: -1)
        }

        init(
            delimiter: String, quoted: Bool, stripsTabs: Bool, body: String, parts: [WordPart],
            bodySpan: Span?, terminated: Bool, ordinal: Int
        ) {
            self.delimiter = delimiter
            self.quoted = quoted
            self.stripsTabs = stripsTabs
            self.body = body
            self.parts = parts
            self.bodySpan = bodySpan
            self.terminated = terminated
            self.ordinal = ordinal
        }

        /// A quoted delimiter, or a body with no expansion in it: the text the
        /// reader gets is the text written.
        public var literal: Bool {
            quoted || parts.allSatisfy { if case .literal = $0 { true } else { false } }
        }

        public static func == (lhs: Heredoc, rhs: Heredoc) -> Bool {
            lhs.delimiter == rhs.delimiter && lhs.quoted == rhs.quoted && lhs.stripsTabs == rhs.stripsTabs
                && lhs.body == rhs.body && lhs.parts == rhs.parts && lhs.bodySpan == rhs.bodySpan
                && lhs.terminated == rhs.terminated
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(delimiter)
            hasher.combine(quoted)
            hasher.combine(body)
        }
    }

    public struct Redirect: Sendable, Hashable {
        /// A file descriptor written before the operator (`2>`).
        public var fd: Int?
        /// A `{name}` written before the operator: bash allocates the fd.
        public var fdName: String?
        public var op: RedirectOp
        /// The file, fd or delimiter word; nil when the text ended first.
        public var target: Word?
        public var heredoc: Heredoc?
        public var span: Span

        public init(
            fd: Int? = nil, fdName: String? = nil, op: RedirectOp, target: Word?, heredoc: Heredoc? = nil,
            span: Span
        ) {
            self.fd = fd
            self.fdName = fdName
            self.op = op
            self.target = target
            self.heredoc = heredoc
            self.span = span
        }
    }

    /// `name=value`, `name+=value`, `name[i]=value` or `name=(a b)`.
    public struct Assignment: Sendable, Hashable {
        /// The name, with any `[subscript]`.
        public var name: String
        public var appends: Bool
        public var value: Word
        /// The words of an array value `(a b)`; nil for a scalar value.
        public var array: [Word]?
        public var span: Span
        /// Parameters and substitutions inside the name's `[subscript]`
        /// (`a[$(cmd)]=1` runs `cmd`).
        public var expansions: [WordPart]

        public init(
            name: String, appends: Bool = false, value: Word, array: [Word]? = nil, span: Span,
            expansions: [WordPart] = []
        ) {
            self.name = name
            self.appends = appends
            self.value = value
            self.array = array
            self.span = span
            self.expansions = expansions
        }
    }

    public struct SimpleCommand: Sendable, Hashable {
        public var assignments: [Assignment]
        public var words: [Word]
        public var redirects: [Redirect]
        public var span: Span

        public init(assignments: [Assignment] = [], words: [Word], redirects: [Redirect] = [], span: Span) {
            self.assignments = assignments
            self.words = words
            self.redirects = redirects
            self.span = span
        }

        public var head: Word? { words.first }
    }

    /// The whole extent of a compound command and the redirects after its closer.
    public struct Bounds: Sendable, Hashable {
        public var span: Span
        public var redirects: [Redirect]

        public init(span: Span, redirects: [Redirect] = []) {
            self.span = span
            self.redirects = redirects
        }
    }

    public indirect enum Command: Sendable, Hashable {
        case simple(SimpleCommand)
        /// `( … )`
        case subshell(Script, Bounds)
        /// `{ …; }`
        case group(Script, Bounds)
        /// `name() body` or `function name body`; `body` holds the one
        /// compound command that is the function body.
        case function(name: String, body: Script, Bounds)
        /// `if`, `while`, `until`, `for`, `select`, `case`, `[[` or `((`,
        /// kept coarse. `words` are the header words: for `for x in a b`,
        /// `x in a b`; for `case w in`, the subject then one word per item
        /// holding its patterns joined by `|`; for `[[ … ]]` and `(( … ))`,
        /// the words between the brackets. `parts` are the bodies in order:
        /// `if` condition, then-body, each elif condition and body, the else
        /// body; loop condition and body; one body per case item.
        case compound(keyword: String, words: [Word], parts: [Script], Bounds)

        public var span: Span {
            switch self {
            case .simple(let simple): simple.span
            case .subshell(_, let bounds), .group(_, let bounds), .function(_, _, let bounds),
                 .compound(_, _, _, let bounds):
                bounds.span
            }
        }
    }

    public struct Pipeline: Sendable, Hashable {
        /// Led by `!`.
        public var negated: Bool
        public var commands: [Command]

        public init(negated: Bool = false, commands: [Command]) {
            self.negated = negated
            self.commands = commands
        }
    }

    public enum Connector: String, Sendable, Hashable {
        case and = "&&"
        case or = "||"
    }

    /// The pipeline after a `&&` or `||`.
    public struct Link: Sendable, Hashable {
        public var connector: Connector
        public var pipeline: Pipeline

        public init(_ connector: Connector, _ pipeline: Pipeline) {
            self.connector = connector
            self.pipeline = pipeline
        }
    }

    public struct AndOrList: Sendable, Hashable {
        public var first: Pipeline
        public var rest: [Link]
        /// Ended by `&`.
        public var background: Bool

        public init(first: Pipeline, rest: [Link] = [], background: Bool = false) {
            self.first = first
            self.rest = rest
            self.background = background
        }

        public var pipelines: [Pipeline] { [first] + rest.map(\.pipeline) }
    }

    public struct Script: Sendable, Hashable {
        public var lists: [AndOrList]
        /// Each `#` comment, from `#` to the end of its line.
        public var comments: [Span]

        public init(lists: [AndOrList] = [], comments: [Span] = []) {
            self.lists = lists
            self.comments = comments
        }
    }

    /// How much of the text the parse could resolve. Callers turn
    /// `.partial` into a fail-closed verdict where a site is decisive.
    public enum Coverage: Sendable, Hashable {
        case complete
        case partial([Unresolved])
    }

    public struct Unresolved: Sendable, Hashable {
        public var site: Site
        public var span: Span

        public init(_ site: Site, _ span: Span) {
            self.site = site
            self.span = span
        }
    }

    public enum Site: Sendable, Hashable {
        /// The basename of a command's first word is not static (`$X`,
        /// `$(…)`, a glob such as `r?`).
        case dynamicHead
        /// `git $X …`: the subcommand of the named program is not static.
        case dynamicSubcommand(String)
        /// `bash -c "$X"`, `eval "$X"`: the program text a shell will read
        /// is not static.
        case dynamicShellPayload
        /// A command's first word has more readings than the cap.
        case dialectSplit
        /// Unbalanced quotes or groups, or a closer out of place: the rest
        /// was read leniently.
        case syntax
        /// The nesting cap was hit; the rest of the text was not parsed.
        case limit
    }

    public struct ParseBudget: Sendable, Hashable {
        /// Deepest nesting of scripts, quotes, braces and parameters.
        /// The parse recurses once per level, and each `$(` level costs
        /// about 20 KB of stack in a Debug build. A Swift concurrency
        /// thread has about 512 KB, so 32 levels overflowed it (SIGBUS)
        /// before the cap could fire. 16 keeps the deepest parse well
        /// inside that stack; past it the parse ends in a `.limit` site,
        /// which callers fail closed on.
        public var maxDepth: Int
        /// Most words plus commands.
        public var maxNodes: Int
        /// Most brace-expansion readings one word may have.
        public var maxReadings: Int

        public init(maxDepth: Int = 16, maxNodes: Int = 100_000, maxReadings: Int = 4) {
            self.maxDepth = maxDepth
            self.maxNodes = maxNodes
            self.maxReadings = maxReadings
        }

        public static let `default` = ParseBudget()
    }

    public struct ParseResult: Sendable, Hashable {
        public var script: Script
        public var coverage: Coverage
        /// The shells may split this text differently than the parse does
        /// (a syntax error, or a `}` argument inside a `{` group, which zsh
        /// reads as the closer). Callers fail closed on it.
        public var ambiguous: Bool

        public init(script: Script, coverage: Coverage, ambiguous: Bool) {
            self.script = script
            self.coverage = coverage
            self.ambiguous = ambiguous
        }

        /// The unresolved sites, empty when coverage is complete.
        public var unresolved: [Unresolved] {
            switch coverage {
            case .complete: []
            case .partial(let sites): sites
            }
        }
    }

    /// Parses `text` the way bash reads it. Total: never traps, and anything
    /// it cannot read exactly is reported in the result's coverage.
    public static func parse(_ text: String, budget: ParseBudget = .default) -> ParseResult {
        var parser = Parser(Array(text.utf8), budget: budget)
        return result(of: &parser)
    }

    static func result(of parser: inout Parser) -> ParseResult {
        let script = parser.parseAll()
        // A spent budget already makes the whole parse partial; the walk
        // below only adds sites for text that was read.
        let sites = parser.sites + unresolvedSites(in: script, budget: parser.budget)
        let ambiguous = parser.ambiguous || sites.contains { $0.site == .syntax }
        return ParseResult(script: script, coverage: sites.isEmpty ? .complete : .partial(sites), ambiguous: ambiguous)
    }
}
