import RVDomain

extension CommandLosses {
    /// Reads `command` (its literals written in place), each command of a
    /// chain, of a payload rv can read (`sh -c`, `eval`, `sudo`, `perl -i`)
    /// and of a substitution, in the folder the `cd`s before it leave.
    package static func of(
        _ command: ShellCommand, workingDirectory: WorkingDirectory, home: HomePath?
    ) -> CommandLosses {
        let context = FilesystemAnalysisContext(workingDirectory: workingDirectory, homeDirectory: home)
        var losses = CommandLosses()
        losses.read(command.rawValue, in: context)
        // The segments hold what `$( )` runs, not what backticks run.
        if command.rawValue.contains("`") {
            for hidden in hiddenCommands(of: command)?.commands ?? [] { losses.read(hidden.rawValue, in: context) }
        }
        losses.expandBraces()
        var seen: Set<String> = []
        losses.deleted.removeAll { seen.insert($0.canonical).inserted == false }
        return losses
    }

    private mutating func read(_ text: String, in context: FilesystemAnalysisContext, nested: Int = 0) {
        // The text as written, not the view the packs match: there a quoted
        // name with a space is two words. The lines a heredoc feeds as data
        // are no commands.
        for segment in readFilesystemSegments(maskNonExecutingHeredocBodies(text), context: context) {
            if segment.words.first == "eval", nested < maxNestedEvals {
                read(segment.words.dropFirst().joined(separator: " "), in: segment.context, nested: nested + 1)
            } else {
                add(segment)
            }
        }
    }

    /// `src/{a,b}.py` as the two paths the shell makes of it. More than rv
    /// expands stays one path, which names nothing on disk.
    private mutating func expandBraces() {
        func expanded(_ target: FilesystemTarget) -> [FilesystemTarget] {
            guard target.canonical.contains("{"), let paths = braceExpanded(target.canonical) else { return [target] }
            return paths.map { path in
                var one = target
                one.canonical = path
                return one
            }
        }
        deleted = deleted.flatMap(expanded)
        landings = landings.flatMap { landing in
            let sources = landing.sources.flatMap { $0.contains("{") ? braceExpanded($0) ?? [$0] : [$0] }
            return expanded(landing.target).map { Landing(target: $0, sources: sources, isMove: landing.isMove) }
        }
    }

    private mutating func add(_ segment: FilesystemSegment) {
        guard let head = segment.words.first else { return }
        let verb = unescapeBackslashPairs(basename(head)).lowercased()
        if verb == "git" { addGit(segment) }
        let redirects = RedirectedFiles(segment.words)
        // The verb's own targets come first, then its redirects'. A head rv
        // can't name (`$TOOL x`) is claimed as a write to that word.
        let targets = (segment.action?.targets ?? []).filter { $0.apparent != head || isPlaced($0) }
        landings += placed(targets.suffix(redirects.count).filter { redirects.empties($0.apparent) })
            .map { Landing(target: $0) }
        let search = FindSearch(segment.whole)
        let own = targets.dropLast(redirects.count).filter { redirects.onlyFeeds($0.apparent) == false }
            .map { search?.narrowed($0, in: segment.context) ?? $0 }
        switch segment.action {
        case nil:
            addUnparsed(segment, verb: verb, search: search)
        case .read, .chmod:
            return
        case .delete:
            let deleting = placed(own)
            deleted += deleting
            // `rsync --delete` writes over what it doesn't remove.
            if verb == "rsync" { landings += deleting.map { Landing(target: $0, sources: sources(segment)) } }
        case .move:
            guard let destination = own.last, let target = placed([destination]).first else { return }
            landings.append(Landing(target: target, sources: Self.all(own.dropLast(), sourcePath), isMove: true))
        case .overwrite, .create:
            if verb == "touch" || verb == "mkdir" { return }
            if ["tee", "sponge"].contains(verb), segment.words.contains(where: appendsTee) { return }
            if verb == "sqlite3", onlyQueries(segment.words) { return }
            // `install -d` only makes folders.
            if verb == "install", case .create = segment.action { return }
            // `rsync x host:y` is claimed as a write anywhere; none is here.
            let writing = placed(verb == "rsync" ? own.filter { $0.apparent != unboundedWriteSentinel } : own)
            landings += writing.map { Landing(target: $0, sources: sources(segment)) }
            if verb == "sqlite3" { landings += writing.map { Landing(target: Self.log(of: $0)) } }
            if verb == "tar", segment.words.contains("--remove-files") { deleted += archivedMembers(segment, besides: writing) }
        }
    }

    /// Those of `targets` rv can place. One it can't (`$F`, a name in a
    /// folder it lost track of) may be any file here, unless it is a
    /// temporary one.
    private mutating func placed(_ targets: some Sequence<FilesystemTarget>) -> [FilesystemTarget] {
        targets.filter { target in
            if isPlaced(target) { return true }
            if ["$TMPDIR", "${TMPDIR"].contains(where: target.apparent.hasPrefix) == false { unplaced = true }
            return false
        }
    }

    /// The segment's sources. None when rv can't place one, or it is on
    /// another machine: it may land on any file in the folder it goes to.
    private func sources(_ segment: FilesystemSegment) -> [String] {
        let isRemote = segment.sources.contains { source in
            source.apparent.contains("://") == false && source.apparent.prefix { $0 != "/" }.contains(":")
        }
        return isRemote ? [] : Self.all(segment.sources, sourcePath)
    }

    private static func all<T, U>(_ values: some Sequence<T>, _ read: (T) -> U?) -> [U] {
        var found: [U] = []
        for value in values {
            guard let one = read(value) else { return [] }
            found.append(one)
        }
        return found
    }

    /// The work a git command throws away: what a reset, a checkout or a
    /// clean drops, and the files `git rm` and `git mv -f` remove or replace.
    private mutating func addGit(_ segment: FilesystemSegment) {
        let call = Argv(program: "git", args: Array(segment.words.dropFirst()))
        let words = ["git"] + WriterRedirectFold(call).stripped.args
        var context = segment.context
        var index = 1
        while index < words.count, words[index].hasPrefix("-") {
            // Another repository than the folder's: rv doesn't follow it.
            if ["--git-dir", "--work-tree"].contains(where: words[index].hasPrefix) { return }
            guard let next = consumeGitGlobal(words, at: index) else { return }
            if words[index] == "-C" {
                context.workingDirectory = WorkingDirectory(validating: classifyFilesystemTarget(
                    words[index + 1], context: context).canonical)
            }
            index = next
        }
        guard index < words.count else { return }
        let options = Set(words[(index + 1)...].prefix { $0 != "--" }.filter { $0.hasPrefix("-") })
        func has(_ letter: Character, _ long: String) -> Bool {
            options.contains { $0 == long || ($0.hasPrefix("--") == false && $0.contains(letter)) }
        }
        let named = words[(index + 1)...].filter { $0 != "--" && $0.hasPrefix("-") == false }
            .map { classifyFilesystemTarget($0, context: context) }
        let everyFile = GitAction.discardWorktree(pathspecs: ["."], source: nil)
        let action: GitAction?
        switch words[index].lowercased() {
        case "rm":
            if options.contains("--cached") == false, has("n", "--dry-run") == false { deleted += placed(named) }
            return
        case "mv":
            guard has("n", "--dry-run") == false, let destination = placed(named.suffix(1)).first else { return }
            landings.append(Landing(
                target: destination, sources: Self.all(named.dropLast(), sourcePath), isMove: true))
            return
        case "apply":
            // Any file the patch names, tracked or not.
            if options.isDisjoint(with: ["--check", "--cached", "--stat", "--numstat", "--summary"]) { unplaced = true }
            return
        // The plumbing under a forced checkout.
        case "checkout-index":
            action = has("f", "--force") ? everyFile : nil
        case "read-tree":
            action = options.contains("--reset") || has("u", "-u") ? everyFile : nil
        // Every file goes back to what it was before, half a conflict's
        // worth of work with it.
        case "merge", "rebase", "cherry-pick", "revert", "am":
            action = options.contains("--abort") || options.contains("--skip") ? everyFile : nil
        default:
            action = parseGitInvocation(words, context: .empty, dropPlumbing: true)
        }
        if let action { gitRuns.append(GitRun(action: action, folder: context.workingDirectory?.rawValue)) }
    }

    /// Programs no verdict reads a file from: an awk program that prints
    /// over a file, `find -delete`, a delete or a write fed its names by
    /// `xargs`, and the npm stand-ins for `rm -rf`.
    private mutating func addUnparsed(_ segment: FilesystemSegment, verb: String, search: FindSearch?) {
        func classified(_ words: some Sequence<String>) -> [FilesystemTarget] {
            words.map { classifyFilesystemTarget($0, context: segment.context) }
        }
        switch verb {
        case "awk", "gawk", "mawk", "nawk":
            let files = awkOverwrittenFiles(segment.words)
            if files.contains(nil) { unplaced = true }
            landings += placed(classified(files.compactMap(\.self))).map { Landing(target: $0) }
            return
        case "xargs", "gxargs", "parallel":
            // One that only reads is peeled down to the program it runs.
            if segment.words.dropFirst().contains(where: startsLosingVerb) { unplaced = true }
            return
        default:
            if let search, search.deletes {
                deleted += placed(classified(search.folders).map { search.narrowed($0, in: segment.context) })
                return
            }
        }
        // `rimraf dist`, `npx rimraf@5 dist`, `pnpm dlx del-cli dist`.
        let program = segment.words.prefix(4).firstIndex { word in
            ["rimraf", "del", "del-cli"].contains(basename(word).prefix(while: { $0 != "@" }))
        }
        guard let program, program == 0 || packageRunnerWords.contains(verb) else { return }
        deleted += placed(classified(segment.words[(program + 1)...].filter { $0.hasPrefix("-") == false }))
    }

    /// `app.db-wal`: what SQLite has written of `app.db`, while a program
    /// has it open.
    private static func log(of database: FilesystemTarget) -> FilesystemTarget {
        var log = database
        log.canonical += "-wal"
        return log
    }

    /// The words of `tar --remove-files` that name what it packs, and then
    /// removes: every one that is no flag and not the archive. A word that
    /// is neither (a flag's value) names nothing on disk.
    private mutating func archivedMembers(
        _ segment: FilesystemSegment, besides archive: [FilesystemTarget]
    ) -> [FilesystemTarget] {
        let named = Set(archive.map(\.apparent))
        return placed(
            segment.words.dropFirst()
                .filter { $0.hasPrefix("-") == false && named.contains($0) == false && isRedirectOperator($0) == false }
                .map { classifyFilesystemTarget($0, context: segment.context) })
    }
}

private let maxNestedEvals = 4

/// The first words of what runs an npm package's program.
private let packageRunnerWords: Set<String> = ["npx", "bunx", "pnpx", "npm", "pnpm", "yarn", "bun"]

/// Programs that delete or write over the files they are given, and the
/// ones that run any program.
private let losingVerbs: Set<String> = [
    "rm", "srm", "unlink", "shred", "truncate", "mv", "cp", "dd", "ln", "install", "tee", "rsync", "ditto", "tar", "unzip",
    "sed", "gsed", "perl", "patch", "git", "sh", "bash", "zsh", "dash", "ksh",
]

/// `rm`, `/bin/rm`, `'rm {}'`.
private func startsLosingVerb(_ word: String) -> Bool {
    losingVerbs.contains(basename(String(word.prefix { $0 != " " })))
}

/// `sqlite3 app.db "select …"`: SQL in its words that only reads.
private func onlyQueries(_ words: [String]) -> Bool {
    let given = words.dropFirst().filter { $0.hasPrefix("-") == false }
    let writing = [
        "insert", "update", "delete", "replace", "drop", "alter", "create", "vacuum", "reindex", "pragma", "attach",
        ".import", ".read", ".restore", ".open",
    ]
    let sql = given.dropFirst().joined(separator: " ").lowercased()
    return given.count > 1 && writing.contains(where: sql.contains) == false
}

/// `tee -a`, `tee --append`: what the file holds stays.
private func appendsTee(_ word: String) -> Bool {
    if word.hasPrefix("--") { return word.count > 2 && "--append".hasPrefix(word) }
    return word.hasPrefix("-") && word.dropFirst().contains("a")
}

/// An absolute path from no variable or substitution, below `/`.
private func isPlaced(_ target: FilesystemTarget) -> Bool {
    target.canonical.hasPrefix("/") && target.canonical != "/" && target.apparent != unboundedWriteSentinel
        && target.canonical.contains(where: { $0 == "$" || $0 == "`" }) == false
}

/// A source's absolute path, with a trailing `/` when its contents may be
/// what is copied (`src/`, `src/.`, `.`). Of a download, the address up to
/// its query: its last part is the file's name.
private func sourcePath(_ source: FilesystemTarget) -> String? {
    guard isPlaced(source) else { return nil }
    let written = source.apparent
    if written.contains("://") { return String(source.canonical.prefix { $0 != "?" && $0 != "#" }) }
    let contents = written.hasSuffix("/") || written.hasSuffix("/.") || written == "."
    return contents ? source.canonical + "/" : source.canonical
}

/// What a `find` looks through and for.
private struct FindSearch {
    /// As written; `.` when it names none.
    let folders: [String]
    /// The pattern of its one `-name`. Nil when it may choose otherwise.
    private let name: String?
    /// `-delete`, or several `-exec`s one of which deletes or writes over
    /// its file (a single one is read as the command it runs). What is empty
    /// is no loss.
    let deletes: Bool

    init?(_ whole: String) {
        guard whole.contains("find") || whole.contains("bfs") else { return nil }
        let words = tokenizeFilesystemWords(whole)
        guard let verb = words.firstIndex(where: { ["find", "gfind", "bfs"].contains(basename($0)) }) else { return nil }
        let rest = words[(verb + 1)...].drop { ["-H", "-L", "-P", "-E", "-X", "-x", "-s", "-d"].contains($0) }
        let named = rest.prefix { word in ["-", "(", "!", ")"].contains(where: word.hasPrefix) == false }
        folders = named.isEmpty ? ["."] : Array(named)
        let choice = rest.dropFirst(named.count)
        let names = choice.indices.filter { choice[$0] == "-name" && $0 + 1 < choice.endIndex }
        let mayDiffer = choice.contains { ["-o", "-or", "!", "-not", ","].contains($0) }
        name = names.count == 1 && mayDiffer == false ? choice[names[0] + 1] : nil
        let isEmptyOnly = mayDiffer == false && choice.contains("-empty")
        deletes = isEmptyOnly == false && (choice.contains("-delete") || choice.indices.contains { index in
            choice[index].hasPrefix("-exec") && index + 1 < choice.endIndex && startsLosingVerb(choice[index + 1])
        })
    }

    /// `src/**/*.log` for `src`, when it looks only for `*.log`.
    func narrowed(_ target: FilesystemTarget, in context: FilesystemAnalysisContext) -> FilesystemTarget {
        guard let name, folders.contains(target.apparent) else { return target }
        return classifyFilesystemTarget(target.apparent + "/**/" + name, context: context)
    }
}

/// The files a segment's redirects open, and which of them lose what they
/// hold: `>> log` only adds to its file, `< log` reads it.
private struct RedirectedFiles {
    /// How many the output redirects name.
    private(set) var count = 0
    private var emptied: Set<String> = []
    private var fed: Set<String> = []

    init(_ words: [String]) {
        guard let head = words.first else { return }
        count = writerRedirectDests(Argv(program: head, args: Array(words.dropFirst()))).count
        for (index, word) in words.enumerated() where Self.adds(word) == false {
            let next = index + 1 < words.count ? words[index + 1] : nil
            if isRedirectOperator(word), let next {
                emptied.insert(next)
            } else if RedirectOperatorLexer.classify(word) == .input, let next {
                // Named only there: an operand of the same name is written.
                if words.count(where: { $0 == next }) == 1 { fed.insert(next) }
            } else if let target = RedirectOperatorLexer.attachedTarget(word) {
                emptied.insert(target)
            }
        }
    }

    func empties(_ target: String) -> Bool { emptied.contains(target) }

    /// The word after `<`: the verb reads it, and writes nothing there.
    func onlyFeeds(_ target: String) -> Bool { fed.contains(target) }

    /// `>>`, `2>>`, `&>>`, alone or with the file attached.
    private static func adds(_ word: String) -> Bool {
        word.drop(while: { $0.isNumber || $0 == "&" }).hasPrefix(">>")
    }
}
