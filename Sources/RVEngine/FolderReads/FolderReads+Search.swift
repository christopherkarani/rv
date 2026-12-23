import RVDomain

/// `grep -r`, `rg`, `ag`, `ack`, `git grep`: the lines they print, or the
/// files they name.
extension FolderReads {
    /// Nil: `program` searches nothing.
    mutating func search(_ program: String, _ args: [Flow], _ input: Flow, isOwnGrep: Bool) -> Flow? {
        guard var kind = SearchKind(program) else { return nil }
        let options = ProgramOptions(args, valued: kind.valued, longValued: SearchKind.longValued)
        kind.read(options)
        // Its settings file may lift what `rg` passes over.
        if program == "rg", variables["RIPGREP_CONFIG_PATH"] != nil { (kind.takesHidden, kind.git) = (true, .all) }
        if isOwnGrep, args.allSatisfy({ SearchKind.staysInOwnGrep($0.text) }) { kind.git = .notIgnoredBelow }
        return search(kind, options, options.operands, input, paths: .yes)
    }

    mutating func gitGrep(_ args: [Flow]) -> Flow {
        // `git grep X HEAD -- '*.py'`: paths come after `--`.
        let dash = args.firstIndex { $0.text == "--" } ?? args.endIndex
        var kind = SearchKind.git
        let options = ProgramOptions(Array(args[..<dash]), valued: kind.valued, longValued: SearchKind.longValued)
        kind.read(options)
        if options.has("--no-index") {
            kind.git = options.has("--exclude-standard") ? .notIgnored : .all
        } else if options.has("--untracked") {
            kind.git = options.has("--no-exclude-standard") ? .all : .notIgnored
        }
        let patterns = options.values("-e").isEmpty ? 1 : 0
        let paths = args[dash...].dropFirst() + options.operands.dropFirst(patterns)
        return search(kind, options, Array(options.operands.prefix(patterns)), Flow(), paths: gitPaths(Array(paths)))
    }

    private mutating func search(
        _ kind: SearchKind, _ options: ProgramOptions, _ operands: [Flow], _ input: Flow, paths: NameTest
    ) -> Flow {
        var places = operands[...]
        var looks: [Flow] = options.values("-e", "--regexp")
        if looks.isEmpty, options.values("-f", "--file").isEmpty, options.has("--files") == false {
            guard let first = places.popFirst() else { return Flow() }
            looks = [first]
        }
        let isTold = options.values("-f", "--file").isEmpty && looks.allSatisfy { $0.text != nil && $0.isEmpty }
        let texts = isTold ? looks.compactMap(\.text) : []
        let pattern = LinePattern(
            texts: texts, dialect: kind.dialect, foldsCase: kind.foldsCase(texts), wholeWords: options.has("-w", "--word-regexp"),
            wholeLines: options.has("-x", "--line-regexp"))
        let context = [["-A", "--after-context"], ["-B", "--before-context"], ["-C", "--context"]].map { names in
            min(options.given.last { names.contains($0.name) }?.value?.text.flatMap { Int($0) } ?? 0, 10_000)
        }
        // `rg --passthru X` marks what it finds and prints every line.
        let step = LineStep.search(options.has("--passthru", "--passthrough") ? LineSearch(pattern: .untold) : LineSearch(
            pattern: pattern, isInverted: options.has("-v", "--invert-match"),
            printsMatchOnly: options.has("-o", "--only-matching"), before: max(context[1], context[2]), after: max(context[0], context[2])))

        var files: [ListedFiles] = []
        var read = Flow()
        if places.isEmpty, kind.isRecursive {
            files = [ListedFiles(folder, takesHidden: kind.takesHidden, git: kind.git, links: kind.links, test: paths)]
        } else if places.isEmpty {
            read = input
        }
        for place in places {
            if place.text == "-" { read = read + input; continue }
            // A file rv saw the command write.
            if let text = place.text, let kept = written[path(text)] { read = read + kept; continue }
            if place.names.isEmpty == false {
                files += kind.isRecursive ? place.names.map(\.withFoldersOpened) : place.names
            } else if kind.isRecursive {
                let root = root(place)
                files.append(ListedFiles(
                    root.path, takesHidden: kind.takesHidden, git: kind.git, links: kind.links,
                    style: .path(Self.lead(root.written)), test: paths))
            }
        }
        files = files.map { kind.narrow($0, options, globs: globTests) }
        if options.has("--files") { return Flow(names: files) }
        return report(files, step, options, kind) + told(read.keeping(step), options)
    }

    /// What it prints of the lines it finds in `files`.
    private func report(_ files: [ListedFiles], _ step: LineStep, _ options: ProgramOptions, _ kind: SearchKind) -> Flow {
        if options.has("-q", "--quiet", "--silent") { return Flow() }
        let without = options.has("--files-without-match") || (options.has("-L") && kind.listsWithout)
        if options.has("-l", "--files-with-matches") || without {
            return Flow(names: files.map { list in
                var list = list
                list.holding.append(ListedFiles.Holding(steps: [step], finds: without == false))
                return list
            })
        }
        if options.has("-c", "--count", "--count-matches") { return Flow(names: files).rewritten }
        let hidesName = options.has("-h", "--no-filename", "-I") && options.has("-H", "--with-filename") == false
        let number = options.has("-n", "--line-number") || kind.numbersLines
        return Flow(prints: files.map { list in
            FolderPrint(files: list, steps: [step, .label(path: hidesName == false, number: number)])
        })
    }

    /// The lines it finds in what it was fed.
    private func told(_ found: Flow, _ options: ProgramOptions) -> Flow {
        options.has("-q", "--quiet", "--silent", "-c", "--count", "-l", "--files-with-matches") ? Flow() : found
    }
}

/// How one search program looks through files when nobody tells it.
private struct SearchKind {
    var dialect = LinePattern.Dialect.basic
    var isRecursive = false
    var takesHidden = true
    var git = ListedFiles.GitView.all
    var links = ListedFiles.Links.leftOut
    var numbersLines = false
    /// `-L` lists the files without a match (`grep`), or follows links (`rg`).
    var listsWithout = true
    /// Capitals count only when the pattern has one (`ag`, `rg -S`).
    var smartCase = false
    var ignoresCase = false
    var valued = "efmABCdD"

    static let git = SearchKind(isRecursive: true, git: .tracked)

    /// The types of `rg -t` that a secret file can be of (`.env.json`). The
    /// others are endings no secret file has.
    static let endings = ["json": ["*.json"], "yaml": ["*.yml", "*.yaml"], "js": ["*.js"], "sh": ["*.sh"]]

    static let longValued: Set<String> = [
        "--regexp", "--file", "--max-count", "--after-context", "--before-context", "--context", "--include", "--exclude",
        "--exclude-dir", "--directories", "--glob", "--iglob", "--type", "--type-not", "--ignore", "--ignore-dir", "--max-depth",
        "--ignore-file", "--threads", "--sort", "--sortr", "--color", "--colors", "--replace", "--max-columns", "--encoding",
        "--engine", "--label", "--binary-files", "--depth", "--pre", "--pre-glob",
    ]
}

extension SearchKind {
    init?(_ program: String) {
        self.init()
        switch program {
        case "grep", "ggrep", "zgrep", "bzgrep", "xzgrep", "zstdgrep":
            break
        case "egrep", "pcregrep", "pcre2grep":
            dialect = .extended
        case "fgrep":
            dialect = .fixed
        case "rgrep":
            isRecursive = true
        case "ug", "ugrep":
            (dialect, isRecursive) = (.extended, true)
        case "rg":
            self = SearchKind(
                dialect: .extended, isRecursive: true, takesHidden: false, git: .notIgnored, listsWithout: false,
                valued: "efmABCgtTjrMEd")
        case "ag":
            self = SearchKind(
                dialect: .extended, isRecursive: true, takesHidden: false, git: .notIgnored, numbersLines: true, smartCase: true,
                valued: "mABCGpW")
        case "ack", "ack-grep":
            self = SearchKind(dialect: .extended, isRecursive: true, numbersLines: true, valued: "mABC")
        default:
            return nil
        }
    }

    mutating func read(_ options: ProgramOptions) {
        if options.has("-E", "--extended-regexp", "-P", "--perl-regexp") { dialect = .extended }
        if options.has("-F", "--fixed-strings", "-Q", "--literal") { dialect = .fixed }
        if options.has("-i", "--ignore-case") { ignoresCase = true }
        if listsWithout == false {
            // rg: `-u` once shows ignored files, twice hidden ones too.
            let lifts = options.given.count { $0.name == "-u" || $0.name == "--unrestricted" }
            if options.has("-S", "--smart-case") { smartCase = true }
            if options.has("-.", "--hidden") || lifts > 1 { takesHidden = true }
            if options.has("--no-ignore", "--no-ignore-vcs", "--no-ignore-files") || lifts > 0 { git = .all }
            if options.has("-L", "--follow") { links = .followed }
        } else if smartCase {
            if options.has("--hidden", "-u", "--unrestricted") { takesHidden = true }
            if options.has("-u", "--unrestricted", "-U", "--skip-vcs-ignores", "-a", "--all-types") { git = .all }
            if options.has("-f", "--follow") { links = .followed }
        } else {
            let descends = options.values("-d", "--directories").contains { $0.text == "recurse" }
            if options.has("-r", "-R", "--recursive", "--dereference-recursive") || descends { isRecursive = true }
            if options.has("-R", "--dereference-recursive", "-S") { links = .followed }
        }
    }

    /// Whether Claude Code's `grep` runs its own search when this word is
    /// among its words. One like `-rlZ` sends all of it to the system's
    /// `grep`, which knows no ignored files.
    static func staysInOwnGrep(_ word: String?) -> Bool {
        guard let word, word.hasPrefix("-"), word != "--" else { return true }
        guard word.hasPrefix("--") else { return word.lowercased().contains("z") == false }
        let usual: Set<String> = [
            "--regexp", "--max-count", "--after-context", "--before-context", "--context", "--include", "--exclude", "--exclude-dir",
            "--color", "--colour", "--recursive", "--dereference-recursive", "--line-number", "--ignore-case", "--with-filename",
            "--no-filename", "--files-with-matches", "--files-without-match", "--only-matching", "--word-regexp", "--line-regexp",
            "--extended-regexp", "--fixed-strings", "--basic-regexp", "--perl-regexp", "--invert-match", "--count", "--quiet",
            "--silent", "--no-messages", "--text", "--binary-files",
        ]
        return usual.contains(String(word.prefix { $0 != "=" }))
    }

    func foldsCase(_ texts: [String]) -> Bool {
        ignoresCase || smartCase && texts.allSatisfy { $0.contains(where: \.isUppercase) == false }
    }

    /// The options that say which files: `--include`, `--exclude`, `-g`.
    func narrow(
        _ files: ListedFiles, _ options: ProgramOptions, globs: (String) -> [NameTest]
    ) -> ListedFiles {
        func tests(_ names: String...) -> [NameTest] {
            options.given.filter { names.contains($0.name) }.compactMap(\.value?.text).flatMap(globs)
        }
        var files = files
        if let depth = options.given.last(where: { ["--max-depth", "--depth"].contains($0.name) })?.value?.text.flatMap({ Int($0) }) {
            files.depth = min(files.depth ?? depth, depth)
        }
        files.leavesOut += tests("--exclude-dir", "--ignore-dir", "--ignore")
        let included = tests("--include")
        if included.isEmpty == false { files = files.narrowed(by: .any(included)) }
        let excluded = tests("--exclude", "--ignore")
        if excluded.isEmpty == false { files = files.narrowed(by: .not(.any(excluded))) }
        let types = options.values("-t", "--type")
        if types.isEmpty == false, listsWithout == false {
            files = files.narrowed(by: .any(types.flatMap { type in
                type.text.map { Self.endings[$0] ?? [] }?.map { .name($0, foldsCase: false) } ?? [.unknown]
            }))
        }

        let chosen = options.values("-g", "--glob", "--iglob").compactMap(\.text)
        let leftOut = chosen.filter { $0.hasPrefix("!") }.map { String($0.dropFirst()) }.flatMap(globs)
        let taken = chosen.filter { $0.hasPrefix("!") == false }.flatMap(globs)
        if leftOut.isEmpty == false {
            files.leavesOut += leftOut
            files = files.narrowed(by: .not(.any(leftOut)))
        }
        if taken.isEmpty == false {
            // `rg -g '*'` opens what it names, hidden and ignored files too.
            (files.takesHidden, files.git) = (true, .all)
            files = files.narrowed(by: .any(taken))
        }
        return files
    }
}

extension ListedFiles {
    /// `src/*` given to a program that goes into folders.
    var withFoldersOpened: ListedFiles {
        guard case .shell(let globs, whole: true, let takesHidden) = test else { return self }
        var opened = self
        opened.depth = nil
        opened.test = .shell(globs, whole: false, takesHidden: takesHidden)
        return opened
    }
}
