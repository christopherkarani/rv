import RVDomain

/// A database client a command starts, and what its own words give it to
/// run: `psql -c '\! ls'`, `sqlite3 a.db '.shell ls'`, `mysql -e 'system ls'`.
struct ClientCall {
    let client: HeredocClient
    /// Read by the client as a heredoc's body is, each on its own.
    private(set) var scripts: [String] = []
    /// `psql -o '|cmd'`, `mysql --pager=cmd`.
    private(set) var programs: [ClientEscape] = []
    /// `psql -v name=value`.
    private(set) var variables: [String: ClientVariable] = [:]

    /// Programs whose words name a client without starting one.
    private static let namers: Set<String> = [
        "echo", "printf", "print", "grep", "egrep", "fgrep", "rg", "ag", "git", "gh", "man", "which", "type", "cat",
        "ls", "head", "tail", "jq",
    ]

    /// A call for each word that is a client's name: it may be a wrapper's
    /// program (`sudo -u postgres psql`), or a user or a container called
    /// after one (`docker exec mysql psql`).
    static func all(in words: [ShellSyntax.Word]) -> [ClientCall] {
        let texts = words.map(\.writtenText)
        guard let head = texts.first, namers.contains(basename(head).lowercased()) == false else { return [] }
        return texts.indices.compactMap { index in
            heredocDatabaseClients[basename(texts[index]).lowercased()].map {
                ClientCall(client: $0, arguments: Array(words[(index + 1)...]))
            }
        }
    }

    private init(client: HeredocClient, arguments: [ShellSyntax.Word]) {
        self.client = client
        read(arguments)
    }

    /// What the client runs, `input` read after its own words.
    func escapes(input: [String]) -> [ClientEscape] {
        // One after another too: `-c '\cd ~' -c '\! ls'`.
        let texts = scripts.count > 1 ? scripts + [scripts.joined(separator: "\n")] : scripts
        return programs + (texts + input).flatMap { clientEscapes(in: Array($0), client: client, variables: variables) }
    }

    private mutating func read(_ words: [ShellSyntax.Word]) {
        switch client {
        case .sqlite:
            // The database first, then each word a command or a query;
            // `-cmd` takes one too.
            scripts = words.map(\.writtenText)
        case .psql:
            readOptions(words, letters: "cov", names: ["command", "output", "set", "variable"]) { call, name, value in
                switch name {
                case "c", "command": call.scripts.append(value.writtenText)
                case "o", "output":
                    if value.writtenText.hasPrefix("|") {
                        call.programs.append(.command(String(value.writtenText.dropFirst())))
                    }
                case "v", "set", "variable": call.setVariable(value)
                default: break
                }
            }
        case .mysql:
            readOptions(words, letters: "e", names: ["execute", "init-command", "pager"]) { call, name, value in
                switch name {
                case "e", "execute", "init-command": call.scripts.append(value.writtenText)
                case "pager": call.programs.append(.command(value.writtenText))
                default: break
                }
            }
        case .sqlcmd:
            readOptions(words, letters: "Qq", names: ["query", "initial-query"]) { call, name, value in
                if ["Q", "q", "query", "initial-query"].contains(name) { call.scripts.append(value.writtenText) }
            }
        case .mongo:
            readOptions(words, letters: "", names: ["eval"]) { call, name, value in
                if name == "eval" { call.scripts.append(value.writtenText) }
            }
        }
    }

    /// An option's value: the rest of its word, or the next word.
    private struct Value {
        var writtenText: String
        var isDynamic: Bool
    }

    /// The options asked about, by letter or by name, a name also under a
    /// shorter spelling. Every word is looked at, also one that may be
    /// another option's value: which options take one differs by version.
    private mutating func readOptions(
        _ words: [ShellSyntax.Word], letters: String, names: [String], _ take: (inout ClientCall, String, Value) -> Void
    ) {
        for (index, word) in words.enumerated() {
            let text = word.writtenText
            let following = index + 1 < words.count
                ? Value(writtenText: words[index + 1].writtenText, isDynamic: words[index + 1].isDynamic) : nil
            if text.hasPrefix("--"), text.count > 2 {
                let parts = text.dropFirst(2).split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let written = parts.first, let name = names.first(where: { $0.hasPrefix(written) }) else { continue }
                let attached = parts.count > 1 ? Value(writtenText: String(parts[1]), isDynamic: word.isDynamic) : nil
                // mysql's `--pager` takes a program only after `=`.
                if let value = attached ?? (name == "pager" ? nil : following) { take(&self, name, value) }
            } else if text.hasPrefix("-") {
                let cluster = text.dropFirst()
                // A cluster of letters (`-Atc`), or a value glued to one (`-Uecho`).
                for at in cluster.indices.prefix(8) where letters.contains(cluster[at]) {
                    let attached = cluster[cluster.index(after: at)...]
                    let value = attached.isEmpty ? following : Value(writtenText: String(attached), isDynamic: word.isDynamic)
                    if let value { take(&self, String(cluster[at]), value) }
                }
            }
        }
    }

    private mutating func setVariable(_ value: Value) {
        let parts = value.writtenText.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.first else { return }
        let held = value.isDynamic ? ClientVariable.unknown : ClientVariable(text: parts.count > 1 ? parts[1] : "")
        variables[name] = held
        if held.text.contains("\\!") { scripts.append(held.text) }
    }
}

/// What a command prints, each way a shell may read it; none when the text
/// does not say.
struct PrintedText {
    var texts: [String] = []
    /// It prints more than is read here.
    var isUnread = false

    static let none = PrintedText()
    static let maxLength = 1 << 16

    /// One after another, as one text.
    static func joined(_ parts: [PrintedText]) -> PrintedText {
        let known = parts.filter { $0.texts.isEmpty == false }
        guard known.isEmpty == false else { return PrintedText(isUnread: parts.contains(where: \.isUnread)) }
        let texts = [known.compactMap(\.texts.first), known.compactMap(\.texts.last)].map { $0.joined(separator: "\n") }
        return PrintedText(texts: texts[0] == texts[1] ? [texts[0]] : texts, isUnread: parts.contains(where: \.isUnread))
    }
}

extension ShellSyntax.Pipeline {
    /// The shell lines the database clients of this pipeline run
    /// (`commandLines`), from their own words, a here-string, or what an
    /// `echo` or `printf` before them prints, and such a text where a shell
    /// reads it (`echo 'ls' | sh`). A heredoc is read where it is masked
    /// (`heredocClientEscapeLines`).
    func fedCommandLines(given input: PrintedText = .none) -> [String] {
        var lines: [String] = []
        var printed = input
        for command in commands {
            switch command {
            case .simple(let simple):
                let own = simple.redirects.printedInput
                let input = own.texts.isEmpty && own.isUnread == false ? printed : own
                let calls = ClientCall.all(in: simple.words)
                for call in calls { lines += commandLines(call.escapes(input: input.texts)) }
                let isShell = simple.isShellReadingInput
                if isShell { lines += input.texts }
                if input.isUnread, isShell || calls.isEmpty == false { lines.append(unscannableSegment) }
            case .subshell(let script, let bounds), .group(let script, let bounds):
                lines += Self.lines(of: script, given: .joined([printed, bounds.redirects.printedInput]))
            case .compound(_, _, let parts, let bounds):
                let input = PrintedText.joined([printed, bounds.redirects.printedInput])
                lines += parts.flatMap { Self.lines(of: $0, given: input) }
            case .function:
                break
            }
            printed = Self.printed(by: command, given: printed)
        }
        return lines
    }

    /// Any command of `script` may be the one that reads the input. What
    /// each is told in its own words is read with `script`.
    private static func lines(of script: ShellSyntax.Script, given input: PrintedText) -> [String] {
        guard input.texts.isEmpty == false || input.isUnread else { return [] }
        return script.lists.flatMap(\.pipelines).flatMap { $0.fedCommandLines(given: input) }
    }

    private static func printed(by script: ShellSyntax.Script, given input: PrintedText) -> PrintedText {
        .joined(script.lists.flatMap(\.pipelines).map { pipeline in
            pipeline.commands.reduce(input) { printed(by: $1, given: $0) }
        })
    }

    private static func printed(by command: ShellSyntax.Command, given input: PrintedText) -> PrintedText {
        switch command {
        case .simple(let simple):
            guard let program = simple.program else { return .none }
            let arguments = program.arguments.map(\.writtenText)
            switch program.name {
            case "cat", "tee":
                let own = simple.redirects.printedInput
                let documents = PrintedText(texts: simple.redirects.compactMap { $0.heredoc == nil ? nil : $0.inputText })
                return .joined([input, own, documents])
            case "echo", "print":
                let text = arguments.drop { $0 == "--" || $0.wholeMatch(of: /-[neErR]+/) != nil }.joined(separator: " ")
                let plain = readingEscapes(text)
                return PrintedText(texts: plain == text ? [text] : [text, plain])
            case "printf":
                return formatted(arguments.first == "--" ? Array(arguments.dropFirst()) : arguments)
            default: return .none
            }
        case .subshell(let script, _), .group(let script, _):
            return printed(by: script, given: input)
        case .compound(_, _, let parts, _):
            return .joined(parts.map { printed(by: $0, given: input) })
        case .function:
            return .none
        }
    }

    fileprivate static func printed(by script: ShellSyntax.Script) -> PrintedText { printed(by: script, given: .none) }

    /// `text` with the escapes `echo -e` and `printf` read.
    private static func readingEscapes(_ text: some StringProtocol) -> String {
        guard text.contains("\\") else { return String(text) }
        return String(text).replacing(/\\(?:([\\nrt])|(0?[0-7]{1,3})|x([0-9A-Fa-f]{1,2}))/) { match in
            let (_, letter, octal, hex) = match.output
            if let code = octal.flatMap({ Int($0, radix: 8) }) ?? hex.flatMap({ Int($0, radix: 16) }) {
                return Unicode.Scalar(UInt32(code)).map { String(Character($0)) } ?? ""
            }
            return switch letter {
            case "n": "\n"
            case "r": "\r"
            case "t": "\t"
            default: "\\"
            }
        }
    }

    /// What `printf` prints: its format with the arguments filled in, used
    /// again until none is left. Padding is left out.
    private static func formatted(_ arguments: [String]) -> PrintedText {
        guard let format = arguments.first else { return .none }
        let fields = format.matches(of: /%(?:%|[-+ #0-9.*]*([a-zA-Z]))/)
        var values = arguments.dropFirst()
        var text = ""
        repeat {
            let left = values.count
            var index = format.startIndex
            for field in fields {
                text += readingEscapes(format[index..<field.range.lowerBound])
                index = field.range.upperBound
                switch field.output.1 {
                case nil: text += "%"
                case "b": text += readingEscapes(values.popFirst() ?? "")
                default: text += values.popFirst() ?? ""
                }
            }
            text += readingEscapes(format[index...])
            if text.utf8.count > PrintedText.maxLength { return PrintedText(isUnread: true) }
            // A format that takes no argument is printed once.
            if values.count == left { break }
        } while values.isEmpty == false
        return PrintedText(texts: [text])
    }
}

extension [ShellSyntax.Redirect] {
    /// What a here-string or `< <(echo …)` feeds a command.
    fileprivate var printedInput: PrintedText {
        .joined(flatMap { redirect -> [PrintedText] in
            if let text = redirect.hereStringText { return [PrintedText(texts: [text])] }
            guard redirect.op == .input else { return [] }
            let file = ShellSyntax.Command.simple(ShellSyntax.SimpleCommand(words: [], redirects: [redirect], span: redirect.span))
            return file.substitutionBodies.map { ShellSyntax.Pipeline.printed(by: $0) }
        })
    }
}
