import RVDomain

/// The programs that list what is in a folder: `ls`, `find`, `fd`, `git`.
extension FolderReads {
    /// Nil: `program` lists nothing.
    mutating func list(_ program: String, _ args: [Flow]) -> Flow? {
        switch program {
        case "ls", "gls", "dir", "exa", "eza", "lsd": return ls(args)
        case "tree", "du", "gdu": return tree(program, args)
        case "find", "gfind", "bfs": return find(args)
        case "fd", "fdfind": return fd(args)
        case "git": return git(args)
        default: return nil
        }
    }

    /// The folder a word names: as it is written, and where it is. A word rv
    /// can't tell is the folder the command starts in.
    func root(_ word: Flow) -> (written: String, path: String) {
        guard let text = word.text, word.isEmpty else { return ("", place.folder) }
        return (text, path(text))
    }

    // MARK: ls, tree, du

    private func ls(_ args: [Flow]) -> Flow {
        let options = ProgramOptions(args, valued: "wTI", longValued: ["--ignore", "--level"])
        let takesHidden = options.has("-a", "-A", "-f", "--all", "--almost-all")
        let style: ListedFiles.Style = options.has("-l", "-o", "-n", "-g", "--long") ? .long : .bare
        // `ls .*` names what the shell found.
        let named = options.operands.filter { $0.isEmpty == false }
        let folders = options.operands.filter(\.isEmpty)
        if options.has("-d", "--directory") || (folders.isEmpty && named.isEmpty == false) { return .all([Flow()] + named) }
        let depth = options.has("-R", "--recursive", "--tree") ? nil : 1
        let lists = (folders.isEmpty ? [.word(".")] : folders).map {
            ListedFiles(root($0).path, depth: depth, takesHidden: takesHidden, style: style)
        }
        return .all([Flow(names: lists)] + named)
    }

    private func tree(_ program: String, _ args: [Flow]) -> Flow {
        let options = ProgramOptions(args, valued: program == "tree" ? "LIPo" : "dBtI", longValued: [])
        // `du` alone and `tree -d` name folders only.
        guard program == "tree" ? options.has("-d") == false : options.has("-a", "--all") else { return Flow() }
        let depth = options.values("-L").first?.text.flatMap { Int($0) }
        let leftOut = options.values("-I").compactMap(\.text).flatMap { $0.split(separator: "|") }
            .map { NameTest.name(String($0), foldsCase: false) }
        let folders = options.operands.isEmpty ? [.word(".")] : options.operands
        return Flow(names: folders.map {
            ListedFiles(
                root($0).path, depth: depth, takesHidden: program != "tree" || options.has("-a"), style: .rewritten,
                test: leftOut.isEmpty ? .yes : .not(.any(leftOut)), leavesOut: leftOut)
        })
    }

    // MARK: fd

    private mutating func fd(_ args: [Flow]) -> Flow {
        // `-x cat {} ;` and `-X cat`: the rest is another command.
        let runs = ["-x", "-X", "--exec", "--exec-batch"]
        let cut = args.firstIndex { runs.contains($0.text ?? "") } ?? args.endIndex
        let options = ProgramOptions(
            Array(args[..<cut]), valued: "etEdoScj",
            longValued: ["--extension", "--type", "--exclude", "--max-depth", "--exact-depth", "--size", "--color", "--search-path"])
        let everything = options.has("-u", "--unrestricted")
        var tests: [NameTest] = []
        if let pattern = options.operands.first, let text = pattern.text, text != ".", text.isEmpty == false {
            if options.has("-g", "--glob") {
                tests.append(.name(text, foldsCase: true))
            } else {
                let looks = LinePattern(
                    texts: pattern.isEmpty ? [text] : [], dialect: options.has("-F", "--fixed-strings") ? .fixed : .extended,
                    foldsCase: options.has("-s", "--case-sensitive") == false && text.contains(where: \.isUppercase) == false)
                tests.append(options.has("-p", "--full-path") ? .line(looks) : .named(looks))
            }
        }
        let endings = options.values("-e", "--extension").compactMap(\.text)
        if endings.isEmpty == false { tests.append(.any(endings.map { .name("*." + $0, foldsCase: true) })) }
        let leftOut = options.values("-E", "--exclude").compactMap(\.text).flatMap(globTests)
        if leftOut.isEmpty == false { tests.append(.not(.any(leftOut))) }
        let folders = options.operands.dropFirst() + options.values("--search-path")
        let names = Flow(names: (folders.isEmpty ? [.word("")] : Array(folders)).map { folder in
            let root = root(folder)
            return ListedFiles(
                root.path, depth: options.values("-d", "--max-depth", "--exact-depth").first?.text.flatMap { Int($0) },
                takesHidden: everything || options.has("-H", "--hidden"),
                git: everything || options.has("-I", "--no-ignore", "--no-ignore-vcs") ? .all : .notIgnored,
                links: options.has("-L", "--follow") ? .followed : options.values("-t", "--type").isEmpty ? .listed : .leftOut,
                style: .path(Self.lead(root.written)),
                test: tests.isEmpty ? .yes : .all(tests), leavesOut: leftOut)
        })
        guard cut < args.endIndex else { return names }
        let words = Array(args[(cut + 1)...].prefix { $0.text != ";" })
        let stand = words.contains { $0.text?.contains("{}") ?? false }
        return started { stand ? $0.run(words, putting: names, for: "{}") : $0.run(words + [names], Flow()) }
    }

    /// `src/` for a folder written `src`.
    static func lead(_ folder: String) -> String {
        folder.isEmpty || folder.hasSuffix("/") ? folder : folder + "/"
    }

    /// The tests a glob of `rg -g`, `fd -E` or a git path makes: one per
    /// `{a,b}`. A glob with a `/` names a path from the top.
    func globTests(_ glob: String) -> [NameTest] {
        (SecretPathGlob.expandBraces(glob, limit: 64) ?? ["*"]).map { glob in
            let bare = glob.hasSuffix("/") ? String(glob.dropLast()) : glob
            guard bare.contains("/") else { return .name(bare, foldsCase: false) }
            return .shell(bare.split(separator: "/").map(String.init), whole: false, takesHidden: true)
        }
    }

    // MARK: git

    private mutating func git(_ args: [Flow]) -> Flow {
        var rest = args[...]
        let before = folder
        defer { folder = before }
        while let option = rest.first, option.isOption {
            rest = rest.dropFirst()
            if option.text == "-C" { folder = root(rest.popFirst() ?? Flow()).path }
            if ["-c", "--git-dir", "--work-tree"].contains(option.text) { rest = rest.dropFirst() }
        }
        guard let verb = rest.popFirst()?.text else { return Flow() }
        let options = ProgramOptions(Array(rest), valued: "e", longValued: ["--exclude"])
        switch verb {
        case "ls-files":
            let others = options.has("-o", "--others")
            let view: ListedFiles.GitView = if options.has("-i", "--ignored") { others ? .onlyIgnored : .tracked }
                else if others { options.has("--exclude-standard") ? .notIgnored : .all } else { .tracked }
            return tracked(view, options.operands)
        case "status":
            return tracked(options.has("--ignored") ? .all : .notIgnored, options.operands, .marked("??"))
        case "clean":
            let view: ListedFiles.GitView = options.has("-X") ? .onlyIgnored : options.has("-x") ? .all : .notIgnored
            return tracked(view, options.operands, .marked("Would remove"))
        case "check-ignore":
            var names = Flow.all([Flow()] + options.operands)
            for index in names.names.indices { names.names[index].git = .onlyIgnored }
            return names
        case "diff" where options.has("--no-index") && options.has("--name-only", "--stat", "--quiet") == false:
            return Flow(prints: options.operands.map { FolderPrint(files: ListedFiles(root($0).path)) })
        case "diff", "show", "log", "diff-tree", "ls-tree", "stash":
            guard options.has("--name-only", "--name-status") || verb == "ls-tree" else { return Flow() }
            return tracked(.tracked, [], verb == "ls-tree" ? .rewritten : .path(""))
        case "grep":
            return gitGrep(Array(rest))
        default:
            // Anything else may show what is put into its words.
            show(.all([Flow()] + rest))
            return Flow()
        }
    }

    /// What git lists from the folder it runs in, narrowed to `paths`.
    private func tracked(_ view: ListedFiles.GitView, _ paths: [Flow], _ style: ListedFiles.Style = .path("")) -> Flow {
        Flow(names: [ListedFiles(folder, git: view, style: style, test: gitPaths(paths))])
    }

    /// `git ls-files '*.py' src ':!.env*'`.
    func gitPaths(_ paths: [Flow]) -> NameTest {
        var (taken, leftOut): ([NameTest], [NameTest]) = ([], [])
        for path in paths {
            guard let text = path.text, path.names.isEmpty else { taken.append(.unknown); continue }
            let isLeftOut = [":!", ":^", ":(exclude)"].first(where: text.hasPrefix)
            let glob = isLeftOut.map { String(text.dropFirst($0.count)) } ?? text
            // A `*` here takes in `/` too, and a folder's name all in it.
            let test: NameTest = glob == "." || glob == "" ? .yes : .any([.below(glob), .below(Self.lead(glob) + "*")])
            if isLeftOut == nil { taken.append(test) } else { leftOut.append(test) }
        }
        return .all([taken.isEmpty ? .yes : .any(taken), leftOut.isEmpty ? .yes : .not(.any(leftOut))])
    }
}
