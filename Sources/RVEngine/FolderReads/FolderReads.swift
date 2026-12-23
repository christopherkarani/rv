import RVDomain

/// Reads a command for the files whose text it prints without naming them.
/// rv stops `cat .env` by its name; `grep -r KEY .`, `ls -A | xargs cat` and
/// `for f in $(find .); do cat "$f"; done` print the same line and never say
/// `.env`. This finds what they look through; whether a secret file is there
/// is for whoever can look (`SecretFolderStop`).
///
/// It walks the parsed command the way a shell runs it and follows two
/// things from one program to the next: names of files, and text from them.
/// A program it does not know prints no names' text. A word it can't tell is
/// taken for the folder the command starts in.
package struct FolderReads {
    package struct Place: Sendable {
        package var folder: String
        package var home: String
        /// The project's top folder, when it is in one.
        package var project: String?
        /// `grep` is no program in this shell but a function that passes over
        /// ignored files: `ugrep --ignore-files`, as Claude Code sets it.
        package var hasOwnGrep: Bool

        package init(folder: String, home: String, project: String?, hasOwnGrep: Bool = false) {
            self.folder = folder
            self.home = home
            self.project = project
            self.hasOwnGrep = hasOwnGrep
        }
    }

    /// What a pipe, a variable or a word carries.
    struct Flow {
        /// Word for word. Nil when rv can't tell.
        var text: String?
        /// Files it names.
        var names: [ListedFiles] = []
        /// Text it holds from files nobody named.
        var prints: [FolderPrint] = []

        static func word(_ text: String) -> Flow { Flow(text: text) }

        var isOption: Bool { text.map { $0.hasPrefix("-") && $0.count > 1 } ?? false }
        var isEmpty: Bool { names.isEmpty && prints.isEmpty }

        /// Both, one after the other. Each list once, so a variable that
        /// doubles itself does not grow without end.
        static func + (a: Flow, b: Flow) -> Flow {
            var both = Flow(names: a.names, prints: a.prints)
            both.names += b.names.filter { a.names.contains($0) == false }
            both.prints += b.prints.filter { a.prints.contains($0) == false }
            return both
        }

        static func all(_ flows: [Flow]) -> Flow { flows.count == 1 ? flows[0] : flows.reduce(Flow(), +) }

        /// This word, and the files it stands for.
        static func & (word: Flow, files: Flow) -> Flow {
            var both = word + files
            both.text = word.text
            return both
        }

        /// The same names, as a filter that rewrites its lines passes them on.
        var rewritten: Flow {
            var flow = Flow(names: names, prints: prints)
            for index in flow.names.indices { flow.names[index].style = .rewritten }
            return flow
        }
    }

    let place: Place
    /// The folder the command is in now.
    var folder: String
    var variables: [String: Flow] = [:]
    /// `$1`, `"$@"`.
    var given = Flow()
    /// Words that stand for a file name: `{}`.
    var standIns: [String: Flow] = [:]
    /// What words written into other text hold (`sh -c "cat $f"`): a mark
    /// with the number here stands in that text.
    var kept: [Flow] = []
    /// What the command wrote to a file it may read back.
    var written: [String: Flow] = [:]
    var functions: [String: ShellSyntax.Script] = [:]
    /// The functions being run, outermost first.
    var running: [String] = []
    /// `shopt -s dotglob`: `*` takes hidden files too.
    var globsTakeHidden = false
    /// `Place.hasOwnGrep`, where the shell itself runs the command: not under
    /// `xargs`, `find -exec` or another shell.
    var hasOwnGrep: Bool
    /// Commands inside commands read so far (`sh -c`, `eval`, `$( )`).
    var depth = 0
    /// Everything that reaches the screen, a file or another program.
    var shown: [FolderPrint] = []

    /// What is left to spend: one for each command and each 50 bytes read.
    /// Functions that call themselves twice would never end.
    private var budget = 40_000

    static let maxDepth = 8
    private static let mark: Character = "\u{E000}"

    /// Nil: the command is too long or too nested to read to its end.
    package static func prints(by command: ShellCommand, in place: Place) -> [FolderPrint]? {
        var reads = FolderReads(place: place, folder: place.folder)
        reads.show(reads.run(command.rawValue, Flow()))
        guard reads.budget > 0 else { return nil }
        return reads.shown.reduce(into: []) { if $0.contains($1) == false { $0.append($1) } }
    }

    init(place: Place, folder: String) {
        self.place = place
        self.folder = folder
        hasOwnGrep = place.hasOwnGrep
    }

    mutating func show(_ flow: Flow) {
        shown += flow.prints
    }

    func path(_ written: String) -> String {
        lexicalFilesystemPath(
            written, workingDirectory: WorkingDirectory(validating: folder), homeDirectory: HomePath(validating: place.home))
    }

    // MARK: Running

    /// Reads `text` as a shell would and returns what it writes out.
    mutating func run(_ text: String, _ input: Flow) -> Flow {
        budget -= text.utf8.count / 50
        guard budget > 0 else { return Flow() }
        let parsed = ShellSyntax.parse(text, budget: ShellSyntax.ParseBudget(maxDepth: Self.maxDepth - depth))
        if parsed.unresolved.contains(where: { $0.site == .limit }) { budget = 0 }
        return run(parsed.script, input)
    }

    mutating func run(_ script: ShellSyntax.Script, _ input: Flow) -> Flow {
        if depth >= Self.maxDepth { budget = 0 }
        guard budget > 0 else { return Flow() }
        depth += 1
        defer { depth -= 1 }
        return .all(script.lists.flatMap(\.pipelines).map { pipeline in
            let before = folder
            var flow = input
            for command in pipeline.commands { flow = run(command, flow) }
            // A piped `cd` moves only its own part of the pipe.
            if pipeline.commands.count > 1 { folder = before }
            return flow
        })
    }

    private mutating func run(_ command: ShellSyntax.Command, _ piped: Flow) -> Flow {
        budget -= 1
        guard budget > 0 else { return Flow() }
        switch command {
        case .simple(let simple):
            let input = fed(by: simple.redirects, piped)
            for assignment in simple.assignments { assign(assignment) }
            let output = run(simple.words, input)
            return writing(output, to: simple.redirects)
        case .subshell(let script, let bounds):
            let before = folder
            defer { folder = before }
            return writing(run(script, fed(by: bounds.redirects, piped)), to: bounds.redirects)
        case .group(let script, let bounds):
            return writing(run(script, fed(by: bounds.redirects, piped)), to: bounds.redirects)
        case .function(let name, let body, _):
            functions[name] = body
            return Flow()
        case .compound(let keyword, let words, let parts, let bounds):
            let input = fed(by: bounds.redirects, piped)
            if keyword == "for" || keyword == "select", let name = words.first?.staticText {
                variables[name] = words.count > 1 ? .all(words.dropFirst(2).flatMap { flows(of: $0) }) : given
            } else {
                _ = words.map { flow(of: $0) }
            }
            return writing(.all(parts.map { run($0, input) }), to: bounds.redirects)
        }
    }

    private mutating func run(_ words: [ShellSyntax.Word], _ input: Flow) -> Flow {
        guard let head = words.first else { return Flow() }
        // `local f=$(find .)` sets `f`.
        if ["export", "local", "declare", "typeset", "readonly"].contains(head.staticText) {
            for word in words.dropFirst() {
                guard case .literal(let text)? = word.parts.first, let cut = text.firstIndex(of: "=") else { continue }
                var value = flow(of: word)
                value.text = value.text.map { String($0.dropFirst(text[...cut].count)) }
                variables[String(text[..<cut])] = value
            }
            return Flow()
        }
        let written = words.flatMap { flows(of: $0) }
        defer { variables["_"] = written.last.map(namingSecrets) }
        return run(written, input)
    }

    private mutating func assign(_ assignment: ShellSyntax.Assignment) {
        let name = String(assignment.name.prefix { $0 != "[" })
        let value = assignment.array.map { .all($0.flatMap { flows(of: $0) }) } ?? flow(of: assignment.value)
        variables[name] = assignment.appends ? (variables[name] ?? Flow()) + value : value
    }

    // MARK: Redirects

    /// What a command reads: the pipe, or what its redirects name.
    private mutating func fed(by redirects: [ShellSyntax.Redirect], _ piped: Flow) -> Flow {
        var input = piped
        for redirect in redirects {
            switch redirect.op {
            case .input, .readWrite:
                if let target = redirect.target { input = contents(of: flow(of: target)) }
            case .hereString:
                if let target = redirect.target { input = flow(of: target) }
            case .heredoc, .heredocStrippingTabs:
                guard let heredoc = redirect.heredoc else { continue }
                input = heredoc.literal ? .word(heredoc.body) : flow(of: heredoc.parts)
            case .output, .append, .clobber, .duplicateOutput, .duplicateInput, .outputAndError, .appendOutputAndError:
                continue
            }
        }
        return input
    }

    /// What is left of a command's output once its redirects took theirs.
    private mutating func writing(_ output: Flow, to redirects: [ShellSyntax.Redirect]) -> Flow {
        for redirect in redirects where (redirect.fd ?? 1) == 1 {
            switch redirect.op {
            case .output, .append, .clobber, .outputAndError, .appendOutputAndError, .duplicateOutput:
                guard let target = redirect.target else { continue }
                if case .processSubstitution(let script, out: true)? = target.parts.first {
                    show(run(script, output))
                    return Flow()
                }
                let file = flow(of: target).text.map(path)
                if file == "/dev/null" { return Flow() }
                show(output)
                if let file { written[file] = written[file].map { $0 + output } ?? output }
                return Flow()
            case .input, .readWrite, .hereString, .heredoc, .heredocStrippingTabs, .duplicateInput:
                continue
            }
        }
        return output
    }

    /// The text of the file `word` names: what the command wrote there, or
    /// the text of the files on a list.
    mutating func contents(of word: Flow) -> Flow {
        if let text = word.text, let kept = written[path(text)] { return kept }
        return Flow(prints: word.names.map { FolderPrint(files: $0) })
    }

    // MARK: Words

    /// The words `word` becomes: one for each `{a,b}`.
    mutating func flows(of word: ShellSyntax.Word) -> [Flow] {
        var words = [word]
        while words.count < 256, let at = words.firstIndex(where: { $0.brace != nil }), let (index, choices) = words[at].brace {
            words.replaceSubrange(at...at, with: choices.prefix(256).map { choice in
                var word = words[at]
                word.parts.replaceSubrange(index...index, with: choice)
                return word
            })
        }
        return words.map { flow(of: $0) }
    }

    mutating func flow(of word: ShellSyntax.Word) -> Flow {
        var flow = flow(of: word.parts)
        if word.hasUnquotedGlob, let pattern = flow.text { flow.names.append(files(like: pattern)) }
        return flow
    }

    private mutating func flow(of parts: [ShellSyntax.WordPart]) -> Flow {
        guard parts.count != 1 else { return flow(of: parts[0]) }
        var (whole, text) = (Flow(), String?.some(""))
        for part in parts {
            let next = flow(of: part)
            text = text.flatMap { sofar in next.text.map { sofar + $0 } }
            whole = whole + next
        }
        whole.text = text.flatMap { $0.utf8.count > 100_000 ? nil : $0 }
        return whole
    }

    private mutating func flow(of part: ShellSyntax.WordPart) -> Flow {
        switch part {
        case .literal(let text), .singleQuoted(let text), .glob(let text):
            return read(text)
        case .escaped(let character):
            return .word(String(character))
        case .lineContinuation:
            return .word("")
        case .ansiC(_, let decoded):
            return Flow(text: decoded)
        case .doubleQuoted(let parts):
            return parts.isEmpty ? .word("") : flow(of: parts)
        case .tilde(let user):
            return Flow(text: user == nil ? place.home : nil)
        case .arithmetic, .brace:
            return Flow()
        case .parameter(let parameter):
            return keeping(flow(of: parameter))
        case .processSubstitution(let script, _):
            // A file that holds what the command writes: named here, so
            // that whoever opens it finds it (`contents`).
            let name = "/dev/fd/rv\(written.count)"
            written[name] = output(of: script)
            return .word(name)
        case .commandSubstitution(let script, _):
            return keeping(namingSecrets(output(of: script)))
        }
    }

    /// `flow`, where its text is known and another command made it
    /// (`$(echo .env)`, `$_`, `echo .env | xargs cat`), with the secret
    /// files that text names: no word of the command itself says them where
    /// they are read.
    func namingSecrets(_ flow: Flow) -> Flow {
        guard let text = flow.text, flow.isEmpty else { return flow }
        var flow = flow
        flow.names = text.split(whereSeparator: \.isWhitespace).prefix(256).map(String.init).compactMap { word in
            let path = path(word)
            guard SecretPathCatalog.dayOne.firstMatch(of: path) != nil, let cut = path.lastIndex(of: "/") else { return nil }
            return ListedFiles(
                cut == path.startIndex ? "/" : String(path[..<cut]), depth: 1, style: .path(""),
                test: .name(String(path[path.index(after: cut)...]), foldsCase: false))
        }
        return flow
    }

    /// `text` with the files its marks stand for.
    private func read(_ text: String) -> Flow {
        var flow = Flow.word(text)
        for (word, files) in standIns where text.contains(word) { flow = Flow(text: text) & files }
        if text.contains(Self.mark) {
            for piece in text.split(separator: Self.mark) {
                if let number = Int(piece), kept.indices.contains(number) { flow = flow & kept[number] }
            }
        }
        return flow
    }

    /// `flow` as part of a word: where its text is not known, a mark stands
    /// for it.
    private mutating func keeping(_ flow: Flow) -> Flow {
        guard flow.text == nil, flow.isEmpty == false else { return flow }
        var flow = flow
        flow.text = "\(Self.mark)\(kept.count)\(Self.mark)"
        kept.append(flow)
        return flow
    }

    private mutating func output(of script: ShellSyntax.Script) -> Flow {
        let before = folder
        defer { folder = before }
        // One command's words may be known: `$(pwd)`.
        if case .simple(let only)? = script.topLevelCommands.first, script.topLevelCommands.count == 1 {
            switch only.words.map(\.staticText) {
            case ["pwd"]: return .word(folder)
            case ["git", "rev-parse", "--show-toplevel"]: return .word(place.project ?? folder)
            default: break
            }
        }
        var output = run(script, Flow())
        while output.text?.last?.isNewline ?? false { output.text?.removeLast() }
        return output
    }

    private mutating func flow(of parameter: ShellSyntax.Parameter) -> Flow {
        let name = String(parameter.name.prefix { $0 != "[" })
        if name.hasPrefix("#") { return Flow() }
        let value: Flow? = switch name {
        case "PWD": .word(folder)
        case "HOME": .word(place.home)
        case "@", "*": given
        default: name.allSatisfy(\.isNumber) ? given : variables[name]
        }
        switch parameter.op {
        case nil: return value ?? Flow()
        case ":-", "-", ":=", "=": return value ?? flow(of: parameter.operand)
        // `${f%.*}`: the same files, written another way.
        default: return value?.rewritten ?? Flow()
        }
    }

    /// `src/*/.e*`: the files a shell puts in its place.
    func files(like glob: String, takesHidden: Bool? = nil) -> ListedFiles {
        let parts = glob.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let fixed = parts.prefix { part in part.contains { "*?[".contains($0) } == false }
        let start = (glob.hasPrefix("/") ? "/" : "") + fixed.map { $0 + "/" }.joined()
        let globs = Array(parts.dropFirst(fixed.count))
        return ListedFiles(
            path(start.isEmpty ? "." : start), depth: globs.contains("**") ? nil : globs.count, style: .path(start),
            test: .shell(globs, whole: true, takesHidden: takesHidden ?? globsTakeHidden))
    }
}

extension ShellSyntax.Word {
    /// Its first `{a,b}`, and where that stands.
    fileprivate var brace: (index: Int, choices: [[ShellSyntax.WordPart]])? {
        for (index, part) in parts.enumerated() {
            if case .brace(let choices) = part { return (index, choices) }
        }
        return nil
    }
}
