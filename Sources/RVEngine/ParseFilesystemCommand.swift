import RVDomain

struct ParsedFilesystemCommand {
    var operation: FilesystemOperation
    var paths: [String]
    var recursive: Bool
    var force: Bool
    var mode: String?
    /// What a copy, link or sync puts at its destination, as written: in a
    /// folder each keeps its own name. None when that depends on more than
    /// the names (`rsync -R`, `cp --parents`). The undo copy
    /// (`CommandLosses`) and the guard of rv's wiring (`WiringWrites`) read it.
    var sources: [String] = []
}

enum FilesystemOperation {
    case delete
    case move
    case overwrite
    case chmod
    case create
    case read
}

/// The filesystem-command seam. Redirect stripping before the verb
/// scan and the redirect union after it happen exactly once here, in
/// `WriterRedirectFold`; verb parsers take the stripped argv and own
/// only their destination grammar. Redirects are shell-side: when the
/// verb parse fails (unknown flags, help, dangling values) the shell
/// still truncated the redirect target, so the fold falls back to the
/// redirect-only overwrite for every verb, known or not.
///
/// The word after a `<` is read both ways, as the file fed in and as an
/// operand: `cp a b < c` writes `b`, and so does `cp a '<' b`, whose quotes
/// are gone here.
func parseFilesystemCommand(_ argv: Argv) -> ParsedFilesystemCommand? {
    let fold = WriterRedirectFold(argv)
    let verb = parseFilesystemVerb(fold.stripped)
    guard let unfed = fold.strippedOfInputs else { return fold.union(verb) }
    return fold.union(claims(of: parseFilesystemVerb(unfed), and: verb))
}

/// What either reading claims, `likely`'s places last: there a copy or a
/// move names where it goes.
private func claims(of likely: ParsedFilesystemCommand?, and other: ParsedFilesystemCommand?) -> ParsedFilesystemCommand? {
    guard var both = likely, let other else { return likely ?? other }
    if both.operation != .move, Set(other.paths).isSuperset(of: both.paths) { return other }
    both.paths = other.paths.filter { both.paths.contains($0) == false } + both.paths
    return both
}

/// The program `word` runs, without its folder and under its plain name:
/// `rm` for `/bin/rm`, and for the `grm` Homebrew installs GNU's `rm` as.
func filesystemVerb(_ word: String) -> String {
    let name = unescapeBackslashPairs(basename(word)).lowercased()
    return otherVerbNames[name] ?? name
}

private let otherVerbNames: [String: String] = [
    "grm": "rm", "gunlink": "unlink", "grmdir": "rmdir", "gmv": "mv", "gcp": "cp", "gln": "ln", "ginstall": "install",
    "gtee": "tee", "gdd": "dd", "gchmod": "chmod", "gtruncate": "truncate", "gshred": "shred", "gtouch": "touch",
    "gmkdir": "mkdir", "gsplit": "split", "gsort": "sort", "gshuf": "shuf", "gsed": "sed", "gpatch": "patch", "gtar": "tar", "bsdtar": "tar",
    "7za": "7z", "7zz": "7z", "7zr": "7z", "bsdcpio": "cpio", "gcpio": "cpio",
]

private func parseFilesystemVerb(_ argv: Argv) -> ParsedFilesystemCommand? {
    let verb = filesystemVerb(argv.program)
    return filesystemParsers[verb]?(argv) ?? parseFedRsync(argv, runBy: verb)
}

/// `echo . | xargs rsync -a --delete empty/`: a delete in whatever folder
/// it is fed. The other programs `xargs` may run have rules of their own.
private func parseFedRsync(_ argv: Argv, runBy verb: String) -> ParsedFilesystemCommand? {
    let programs: [[String]]
    switch verb {
    case "xargs", "gxargs": programs = xargsPrograms(argv.args)
    case "parallel":
        // `parallel rsync -a --delete empty/ ::: .`
        guard let start = argv.args.firstIndex(where: { filesystemVerb($0) == "rsync" }) else { return nil }
        let words = argv.args[start...].prefix { $0.hasPrefix(":::") == false }
        programs = [words.map { $0.replacing("{}", with: xargsStandIn) } + [xargsStandIn]]
    default: return nil
    }
    // The reading with what is fed in its place comes last.
    for words in programs.reversed() {
        guard let program = words.first, filesystemVerb(program) == "rsync" else { continue }
        if let fed = parseRsync(Argv(program: program, args: Array(words.dropFirst()))), fed.operation == .delete { return fed }
    }
    return nil
}

/// Whether rv reads what `verb` (`filesystemVerb`) does to its operands.
func hasFilesystemParser(_ verb: String) -> Bool { filesystemParsers[verb] != nil }

private let filesystemParsers: [String: @Sendable (Argv) -> ParsedFilesystemCommand?] = [
    "rm": parseRm, "unlink": parseUnlink, "rmdir": parseRmdir,
    "mv": parseMv, "cp": parseCp, "install": parseInstall, "ln": parseLn,
    "rsync": parseRsync, "scp": parseScp, "ditto": parseDitto,
    "tar": parseTar, "unzip": parseUnzip, "zip": parseZip, "7z": parse7z, "cpio": parseCpio,
    "gzip": parseInplaceCompress, "gunzip": parseInplaceCompress,
    "bzip2": parseInplaceCompress, "bunzip2": parseInplaceCompress,
    "xz": parseInplaceCompress, "unxz": parseInplaceCompress,
    "compress": parseInplaceCompress, "uncompress": parseInplaceCompress,
    "curl": parseCurl, "wget": parseWget,
    "tee": parseTee, "sponge": parseSponge, "dd": parseDd, "split": parseSplit, "sort": parseSort, "shuf": parseShuf,
    "iconv": parseIconv, "patch": parsePatch, "sed": parseSed, "sqlite3": parseSqlite3,
    "chmod": parseChmod, "truncate": parseTruncate, "shred": parseShred,
    "touch": parseTouch, "mkdir": parseMkdir, "cat": parseCat,
]

func parseFilesystemCommand(_ tokens: [String]) -> ParsedFilesystemCommand? {
    // `2>/dev/null cp a b` runs `cp a b 2>/dev/null`.
    var leading = 0
    while leading < tokens.count, case let count = redirectWordCount(tokens[leading]), count > 0 { leading += count }
    let words = leading > 0 && leading < tokens.count ? Array(tokens[leading...] + tokens[..<leading]) : tokens
    guard let first = words.first else { return nil }
    return parseFilesystemCommand(Argv(program: first, args: Array(words.dropFirst())))
}
