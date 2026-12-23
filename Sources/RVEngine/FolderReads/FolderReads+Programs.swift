import RVDomain

/// What each program does with the files and the text it is given.
extension FolderReads {
    /// Runs one program on its words.
    mutating func run(_ words: [Flow], _ input: Flow) -> Flow {
        let tokens = words.map { ShellPipeline.Token(lexeme: $0.text ?? "$", wasQuoted: false) }
        guard case .at(let start) = OpaqueExecution.commandStart(tokens) else { return Flow() }
        let program = commandName(words[start].text ?? "")
        let args = Array(words[(start + 1)...])
        if let body = functions[program] {
            // One that calls itself does the same again, further in.
            guard running.count(where: { $0 == program }) < 2 else { return Flow() }
            let outer = given
            given = .all(args)
            running.append(program)
            defer { given = outer; running.removeLast() }
            return run(body, input)
        }
        let isTyped = words[start].text == program && words[..<start].allSatisfy { $0.text == "time" }
        return shellWord(program, args, input) ?? list(program, args)
            ?? search(program, args, input, isOwnGrep: hasOwnGrep && isTyped && program == "grep") ?? other(program, args, input)
    }

    /// Runs what another program starts, which knows none of this shell's
    /// functions.
    mutating func started(_ body: (inout Self) -> Flow) -> Flow {
        let before = hasOwnGrep
        hasOwnGrep = false
        defer { hasOwnGrep = before }
        return body(&self)
    }

    /// The shell's own commands, and those that run another. Nil: it is none.
    private mutating func shellWord(_ program: String, _ args: [Flow], _ input: Flow) -> Flow? {
        switch program {
        case "cd", "pushd", "chdir", "popd":
            let target = args.first { $0.isOption == false }
            let isTold = target.map { $0.text != nil && $0.text != "-" && $0.isEmpty } ?? (program == "cd")
            folder = isTold ? path(target?.text ?? place.home) : place.folder
            return Flow()
        case "echo", "printf", "print":
            let texts = args.compactMap(\.text)
            return texts.count == args.count ? .word(texts.joined(separator: " ")) & .all([Flow()] + args) : .all([Flow()] + args)
        case "read", "mapfile", "readarray":
            let names = args.compactMap(\.text).filter { $0.isEmpty == false && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" } }
            for name in names + ["REPLY", "MAPFILE"] { variables[name] = Flow(names: input.names, prints: input.prints) }
            return Flow()
        case "set":
            if let first = args.first, first.isOption == false || first.text == "--" { given = .all([Flow()] + args) }
            return Flow()
        case "shopt", "setopt":
            let named = args.compactMap(\.text).map { $0.lowercased().filter { $0 != "_" } }
            if named.contains("dotglob") || named.contains("globdots") { globsTakeHidden = named.contains("-u") == false }
            return Flow()
        case "unset", "unfunction":
            if args.contains(where: { $0.text == "grep" }) { hasOwnGrep = false }
            return Flow()
        case "eval":
            return run(args.compactMap(\.text).joined(separator: " "), input)
        case "tee":
            for file in args.compactMap(\.text) { written[path(file)] = input }
            return input
        case "xargs", "gxargs":
            return started { $0.feed(args, input) }
        case "parallel":
            return started { $0.feedParallel(args, input) }
        case _ where OpaqueExecution.shells.contains(program):
            return started { $0.shell(args, input) }
        default:
            return nil
        }
    }

    // MARK: Programs that run others

    /// `sh -c TEXT name args`, `… | sh`, `bash x.sh` for a script the same
    /// command wrote.
    private mutating func shell(_ args: [Flow], _ input: Flow) -> Flow {
        var rest = args[...]
        var takesText = false
        while let option = rest.first?.text, option.hasPrefix("-") || option.hasPrefix("+"), option.count > 1 {
            rest = rest.dropFirst()
            if option == "--" { break }
            if ["-o", "+o", "-O", "+O", "--rcfile", "--init-file"].contains(option) {
                if rest.first?.text == "dotglob" { globsTakeHidden = true }
                rest = rest.dropFirst()
            } else if option.hasPrefix("--") == false, option.contains("c") {
                takesText = true
            }
        }
        let first = rest.first
        let program = takesText ? first?.text : first.map { contents(of: $0).text } ?? input.text
        guard let program else { return Flow() }
        let (outer, before) = (given, folder)
        given = .all([Flow()] + rest.dropFirst())
        defer { (given, folder) = (outer, before) }
        return run(program, input)
    }

    /// `xargs cat`, `xargs -I{} sh -c 'cat {}'`.
    private mutating func feed(_ args: [Flow], _ input: Flow) -> Flow {
        let options = ProgramOptions(args, valued: "nIPLdEsaJRS", longValued: [
            "--max-args", "--replace", "--max-procs", "--max-lines", "--delimiter", "--eof", "--max-chars", "--arg-file",
        ], stopsAtOperand: true)
        let fed = namingSecrets(options.values("-a", "--arg-file").first.map { contents(of: $0) } ?? input)
        let names = Flow(names: fed.names, prints: fed.prints)
        let words = options.operands.isEmpty ? [.word("echo")] : options.operands
        let stand = options.values("-I", "-J", "--replace").first?.text ?? (options.has("-i") ? "{}" : nil)
        guard let stand, stand.isEmpty == false else { return run(words + [names], Flow()) }
        return run(words, putting: names, for: stand)
    }

    /// `parallel cat {} ::: *`, `parallel 'head {}'`: its words are a line
    /// of shell.
    private mutating func feedParallel(_ args: [Flow], _ input: Flow) -> Flow {
        let options = ProgramOptions(args, valued: "jnNaISP", longValued: ["--jobs", "--arg-file", "--max-args"], stopsAtOperand: true)
        let parts = options.operands.split { $0.text?.hasPrefix(":::") ?? false }
        let names: Flow = parts.count > 1 ? .all(parts.dropFirst().flatMap { $0 }) : input
        let line = (parts.first ?? []).compactMap(\.text).joined(separator: " ")
        let outer = standIns
        standIns["{}"] = Flow(names: names.names, prints: names.prints)
        defer { standIns = outer }
        return run(line.contains("{}") ? line : line + " {}", Flow())
    }

    /// Runs `words` where `stand` stands for the names in `files`.
    mutating func run(_ words: [Flow], putting files: Flow, for stand: String) -> Flow {
        let outer = standIns
        standIns[stand] = files
        defer { standIns = outer }
        return run(words.map { $0.text?.contains(stand) ?? false ? $0 & files : $0 }, Flow())
    }

    // MARK: Programs that read files

    private mutating func other(_ program: String, _ args: [Flow], _ input: Flow) -> Flow {
        if Self.quiet.contains(program) {
            // `cp $(find .) /tmp/x; cat /tmp/x`
            let operands = args.filter { $0.isOption == false }
            if ["cp", "mv", "ln"].contains(program), operands.count > 1, let copy = operands.last?.text {
                written[path(copy)] = .all([Flow()] + operands.dropLast().map { contents(of: $0) })
            }
            return Flow()
        }
        if program == "dd" {
            // `find . -type f -exec dd if={} \;`
            if args.contains(where: { $0.text?.hasPrefix("of=") ?? false }) { return Flow() }
            return .all([Flow()] + args.filter { $0.text?.hasPrefix("if=") ?? false }.map { contents(of: $0) })
        }
        if ["basename", "realpath", "readlink"].contains(program) { return Flow.all([Flow()] + args).rewritten }
        if ["diff", "colordiff", "gdiff"].contains(program), let compared = compare(args) { return compared }
        if Self.printers.contains(program) { return write(program, args, input) }
        if OpaqueExecution.isInterpreter(program) { return interpret(program, args, input) }
        if program == "curl" || program == "gh" { show(.all([Flow()] + sent(by: program, args).map { contents(of: $0) })) }
        // It may show what it is fed, and rv would not know.
        show(input)
        show(.all([Flow()] + args))
        return Flow()
    }

    /// `cat`, `head`, `sed`: writes out the files it is given and what it is
    /// fed.
    private mutating func write(_ program: String, _ args: [Flow], _ input: Flow) -> Flow {
        let operands = args.filter { $0.isOption == false }
        // `sed -i` changes its files and prints nothing.
        if program == "sed", args.contains(where: { $0.text.map { $0.hasPrefix("-i") || $0.hasPrefix("--in-place") } ?? false }) {
            return Flow()
        }
        let files = Flow.all([Flow()] + operands.map { contents(of: $0) + Flow(prints: $0.prints) })
        let fed = Self.keepsLines.contains(program) || input.isEmpty ? input : input.rewritten
        let whole = files.isEmpty ? fed : files + fed
        switch columns(program, args) {
        case nil:
            return whole
        case .fields(let fields)?:
            return whole.picking(fields)
        case .some(let step):
            return whole.keeping(step)
        }
    }

    /// What `cut`, `awk` and `sed` keep, for the forms that are easy to tell.
    private func columns(_ program: String, _ args: [Flow]) -> LineStep? {
        let options = ProgramOptions(args, valued: program == "cut" ? "dfcb" : "Fvfe", longValued: ["--delimiter", "--fields"])
        let script = options.values("-e").first?.text ?? options.operands.first?.text ?? ""
        switch program {
        case "cut":
            guard let list = options.values("-f", "--fields").first?.text else { return nil }
            let picked = list.split(separator: ",").compactMap(LineFields.range)
            return .fields(LineFields(separator: options.values("-d", "--delimiter").first?.text?.first ?? "\t", picked: picked))
        case "awk", "gawk", "mawk", "nawk":
            let separator = options.values("-F").first?.text
            guard separator.map({ $0.count == 1 }) ?? true else { return nil }
            let body = script.filter { $0 != " " }
            if body.hasPrefix("{print$"), body.hasSuffix("}") {
                let picked = body.dropFirst(7).dropLast().split(separator: "$", omittingEmptySubsequences: false).map { piece in
                    Int(piece.prefix(while: \.isNumber)).flatMap { $0 > 0 ? $0...$0 : nil }
                }
                if picked.contains(nil) == false { return .fields(LineFields(separator: separator?.first, picked: picked.compactMap { $0 })) }
            }
            return Self.pattern(between: script).map { .search(LineSearch(pattern: LinePattern(texts: [$0], dialect: .extended))) }
        case "sed" where script == "s/:.*//":
            return .fields(LineFields(separator: ":", picked: [1...1]))
        case "sed" where options.has("-n") && script.hasSuffix("/p"):
            let isExtended = options.has("-E") || options.has("-r")
            return Self.pattern(between: String(script.dropLast()))
                .map { .search(LineSearch(pattern: LinePattern(texts: [$0], dialect: isExtended ? .extended : .basic))) }
        default:
            return nil
        }
    }

    /// `X` in `/X/`.
    private static func pattern(between script: String) -> String? {
        guard script.count > 2, script.hasPrefix("/"), script.hasSuffix("/") else { return nil }
        let inside = String(script.dropFirst().dropLast())
        return inside.replacing("\\/", with: "").contains("/") ? nil : inside
    }

    /// The files `curl` or `gh` sends: `-T FILE`, `-d @FILE`, `gist create
    /// FILE`. A name in any other word is only text.
    private func sent(by program: String, _ args: [Flow]) -> [Flow] {
        if program == "gh" { return args.first?.text == "gist" ? args : [] }
        return ProgramOptions(args, valued: "TdFHoXu", longValued: ["--upload-file"]).values("-T", "--upload-file")
            + args.filter { $0.text?.contains("@") ?? false }
    }

    /// `diff -r a b` prints what differs in every file of both.
    private mutating func compare(_ args: [Flow]) -> Flow? {
        let options = ProgramOptions(args, valued: "xUCILS", longValued: ["--exclude"])
        guard options.has("-r", "--recursive"), options.has("-q", "--brief") == false else { return nil }
        let leftOut = options.values("-x", "--exclude").compactMap(\.text).map { NameTest.name($0, foldsCase: false) }
        return Flow(prints: options.operands.compactMap(\.text).map { root in
            FolderPrint(files: ListedFiles(
                path(root), style: .path(root + "/"), test: leftOut.isEmpty ? .yes : .not(.any(leftOut)), leavesOut: leftOut))
        })
    }

    // MARK: Programs written in the command

    private mutating func interpret(_ program: String, _ args: [Flow], _ input: Flow) -> Flow {
        show(input)
        let call = InterpreterCall(program, args)
        if call.editsInPlace { return Flow() }
        let names = Flow.all([Flow()] + call.given).names
        if call.readsEachLine { return Flow(prints: names.map { FolderPrint(files: $0) }) }
        let code = call.code ?? call.given.first.map { $0.text == "-" ? input.text : contents(of: $0).text } ?? input.text
        guard let code else { return Flow() }
        let script = FolderScript(code, isPerl: program == "perl")
        guard let steps = script.printed else { return Flow() }
        let files = script.lists(in: self) + (script.readsItsArguments ? names : [])
        return Flow(prints: files.map { FolderPrint(files: $0, steps: steps) })
    }
}

/// How an interpreter is started: `python3 -c CODE`, `perl -ne CODE FILES`.
private struct InterpreterCall {
    /// `-c CODE`, `-e CODE`. Nil: it runs a file, or what it is fed.
    var code: String?
    /// Every word after its options.
    var given: [FolderReads.Flow] = []
    /// `perl -ne`, `ruby -pe`: each line of the files it is given.
    var readsEachLine = false
    var editsInPlace = false

    init(_ program: String, _ args: [FolderReads.Flow]) {
        let codeLetters: String = switch program {
        case "perl": "eE"
        case "php": "r"
        case "node", "nodejs", "bun", "deno": "ep"
        case _ where program.hasPrefix("py"): "c"
        default: "e"
        }
        var rest = args[...]
        if program == "deno", rest.first?.text == "eval" { rest = [.word("-e")] + rest.dropFirst() }
        while let word = rest.first, word.isOption, let option = word.text, option != "--", option != "-m", code == nil {
            rest = rest.dropFirst()
            if option.hasPrefix("--") {
                if ["--eval", "--print"].contains(option) { code = rest.popFirst()?.text ?? "" }
                if option.hasPrefix("--eval=") { code = String(option.dropFirst(7)) }
                if ["--require", "--import", "--loader"].contains(option) { _ = rest.popFirst() }
                continue
            }
            // `-MFile::Find`, `-I lib`, `-r dotenv/config`, `-W ignore`.
            let letters = option.dropFirst()
            if program != "php", ["-r", "-W", "-X", "-I"].contains(option) { _ = rest.popFirst(); continue }
            if program == "perl", "MmI".contains(letters.first ?? " ") { continue }
            if ["perl", "ruby"].contains(program) {
                if letters.contains("i") { editsInPlace = true }
                if letters.contains("n") || letters.contains("p") { readsEachLine = true }
            }
            if let last = letters.last, codeLetters.contains(last) { code = rest.popFirst()?.text ?? "" }
        }
        given = Array(rest)
    }
}

// MARK: Which program does what

extension FolderReads {
    /// Say something about files, never their text. `wc`, `ls -l`, `rm`.
    private static let quiet: Set<String> = [
        "wc", "md5sum", "md5", "shasum", "sha1sum", "sha224sum", "sha256sum", "sha384sum", "sha512sum", "b2sum", "cksum",
        "sum", "file", "stat", "test", "[", "true", "false", ":", "touch", "chmod", "chown", "chgrp", "rm", "rmdir", "mv",
        "cp", "ln", "mkdir", "dirname", "unlink", "shred", "trash", "sleep", "wait", "exit", "return", "cmp",
    ]

    /// Write a file's text to the screen, some of it or another way.
    private static let printers: Set<String> = keepsLines.union([
        "nl", "less", "more", "most", "bat", "batcat", "sed", "gsed", "awk", "gawk", "mawk", "nawk", "cut", "paste", "rev",
        "fold", "fmt", "pr", "column", "expand", "unexpand", "tr", "comm", "join", "strings", "xxd", "hexdump", "hd", "od",
        "base64", "base32", "uuencode", "iconv", "diff", "colordiff", "sdiff", "jq", "yq", "jaq", "zcat", "gzcat", "bzcat",
        "xzcat", "zstdcat", "pygmentize", "highlight", "glow", "mdcat", "delta", "envsubst", "ts",
    ])

    /// The printers that pass lines on as they are.
    private static let keepsLines: Set<String> = ["cat", "tac", "head", "tail", "sort", "gsort", "uniq", "shuf", "tee"]
}

extension FolderReads.Flow {
    /// `| cut -d: -f1`: those columns of what it holds. The first column of
    /// what `grep -r` prints is a file's name.
    func picking(_ fields: LineFields) -> Self {
        var kept = Self(names: rewritten.names)
        for print in prints {
            if case .label(path: true, _)? = print.steps.last, fields.separator == ":", fields.picked == [1...1] {
                var files = print.files
                files.holding.append(ListedFiles.Holding(steps: print.steps.dropLast(), finds: true))
                kept.names.append(files)
            } else {
                kept.prints.append(print.through(.fields(fields)))
            }
        }
        return kept
    }

    /// `| grep X`: the lines with X, whether they are names or text.
    func keeping(_ step: LineStep) -> Self {
        guard case .search(let search) = step else { return self }
        let test = NameTest.line(search.pattern)
        return Self(
            names: names.map { files in
                var files = files.narrowed(by: search.isInverted ? .not(test) : test)
                if search.printsMatchOnly { files.style = .rewritten }
                return files
            }, prints: prints.map { $0.through(step) })
    }
}

extension LineFields {
    /// `3`, `2-4`, `3-`, `-2`.
    static func range(_ text: Substring) -> ClosedRange<Int>? {
        let ends = text.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard let first = ends.first, ends.count <= 2 else { return nil }
        let low = first ?? 1
        let high = ends.count == 1 ? low : ends[1] ?? Int.max
        return low <= high ? low...high : nil
    }
}

/// A program's words, told apart by the options that take a value.
struct ProgramOptions {
    private(set) var given: [(name: String, value: FolderReads.Flow?)] = []
    private(set) var operands: [FolderReads.Flow] = []

    /// `valued`: the letters of short options whose value is the rest of the
    /// word or the next one. `stopsAtOperand`: what follows the first
    /// operand belongs to another program (`xargs grep -r`).
    init(_ words: [FolderReads.Flow], valued: String, longValued: Set<String>, stopsAtOperand: Bool = false) {
        var rest = words[...]
        while let word = rest.popFirst() {
            guard word.isOption, let text = word.text else {
                operands.append(word)
                if stopsAtOperand { operands += rest; return }
                continue
            }
            if text == "--" { operands += rest; return }
            if text.hasPrefix("--") {
                let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                let value = parts.count > 1 ? FolderReads.Flow.word(parts[1]) & word : longValued.contains(text) ? rest.popFirst() : nil
                given.append((parts[0], value))
                continue
            }
            var letters = text.dropFirst()
            while let letter = letters.popFirst() {
                let takesValue = valued.contains(letter)
                let value = takesValue ? (letters.isEmpty ? rest.popFirst() : .word(String(letters)) & word) : nil
                given.append(("-" + String(letter), value))
                if takesValue { break }
            }
        }
    }

    func has(_ names: String...) -> Bool { given.contains { names.contains($0.name) } }

    func values(_ names: String...) -> [FolderReads.Flow] {
        given.filter { names.contains($0.name) }.compactMap(\.value)
    }
}
