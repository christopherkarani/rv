import RVDomain

/// How many words an option takes as its value. The value is neither the
/// pattern nor a file (`grep -C 2 "id_rsa" docs` searches `docs` for
/// `id_rsa`), except `fileSecond`, whose second word names a file it reads
/// (`jq --rawfile v .env`).
enum OptionArity: Equatable {
    case one
    case two
    case fileSecond
}

/// One grep-family head's argument grammar, as data: the options that take
/// separate value words. The pattern/file roles of `-e`, `-f`, `-g` and
/// their long forms are shared by every head (`operandFlag`).
struct GrepArgvSpec {
    var options: [String: OptionArity] = [:]
    /// `-e` is a switch, not a pattern (jq).
    var bareE = false

    init(one: [String] = [], two: [String] = [], fileSecond: [String] = []) {
        for option in one { options[option] = .one }
        for option in two { options[option] = .two }
        for option in fileSecond { options[option] = .fileSecond }
    }

    static func of(_ head: String) -> GrepArgvSpec {
        switch head {
        case "grep", "egrep", "fgrep":
            return GrepArgvSpec(one: [
                "-A", "-B", "-C", "-m", "-d", "-D", "--context", "--after-context", "--before-context",
                "--max-count", "--exclude", "--exclude-dir", "--exclude-from", "--binary-files", "--label",
                "--devices", "--directories", "--group-separator",
            ])
        case "rg", "ripgrep":
            return GrepArgvSpec(one: [
                "-A", "-B", "-C", "-m", "-t", "-T", "-M", "-j", "-E", "-d", "--type", "--type-not", "--type-add",
                "--type-clear", "--context", "--after-context", "--before-context", "--max-count", "--max-columns",
                "--max-depth", "--max-filesize", "--threads", "--sort", "--sortr", "--encoding", "--pre", "--pre-glob",
                "--colors", "--color", "--engine", "--replace", "--context-separator", "--field-match-separator",
                "--path-separator", "--ignore-file", "--dfa-size-limit", "--regex-size-limit",
            ])
        case "ag":
            return GrepArgvSpec(one: [
                "-A", "-B", "-C", "-m", "-G", "-g", "--after", "--before", "--context", "--max-count", "--depth",
                "--ignore", "--ignore-dir", "--file-search-regex", "--pager", "--path-to-ignore",
            ])
        case "ack":
            return GrepArgvSpec(one: [
                "-A", "-B", "-C", "-m", "--after-context", "--before-context", "--context", "--max-count", "--type",
                "--ignore-dir", "--ignore-file", "--output", "--pager",
            ])
        case "jq":
            var spec = GrepArgvSpec(
                one: ["--indent"], two: ["--arg", "--argjson"], fileSecond: ["--slurpfile", "--rawfile"])
            spec.bareE = true
            return spec
        case "awk", "gawk", "mawk", "nawk":
            return GrepArgvSpec(one: ["-v", "-F", "--assign", "--field-separator"])
        default:
            return GrepArgvSpec()
        }
    }
}

/// What the previous word says the next one is. One case at a time: the
/// old walker's separate flags (`expectRegexp`, `expectFile`, `expectGlob`,
/// `skipValues`, `fileAfterSkip`) could not all be meaningful together.
private enum GrepPending: Equatable {
    case none
    case pattern
    case file
    case glob(fold: Bool)
    /// `count` value words still to skip; then a file word when `thenFile`.
    case skip(count: Int, thenFile: Bool)
}

/// The walk's whole state, threaded through `step` as one value.
private struct GrepArgvScan {
    var pending = GrepPending.none
    /// The first positional is still the pattern: no `-e`/`-f`/`--files`
    /// gave one and no positional took the role yet.
    var patternIsPositional = true
    var afterDoubleDash = false

    /// Reads one word. A pending value consumes it verbatim (even `--` or a
    /// dash-led word); after `--` every word is positional.
    mutating func step(_ word: String, spec: GrepArgvSpec, into scan: inout SecretPathGuard.OperandScan) {
        switch pending {
        case .skip(let count, let thenFile):
            pending = count > 1 ? .skip(count: count - 1, thenFile: thenFile) : (thenFile ? .file : .none)
            return
        case .pattern:
            pending = .none
            return
        case .file:
            pending = .none
            scan.add(word, expands: true)
            return
        case .glob(let fold):
            pending = .none
            addGlob(word, fold: fold, into: &scan)
            return
        case .none:
            break
        }
        if afterDoubleDash {
            positional(word, into: &scan)
            return
        }
        if let arity = spec.options[word] {
            skipValue(arity)
            return
        }
        // Classified lazily so the token work stops at the loop boundary
        // once every remaining word is a non-candidate.
        let token = FlagToken.classify(word)
        if case .terminator = token {
            afterDoubleDash = true
            return
        }
        guard let flag = operandFlag(for: token, spec: spec) else {
            positional(word, into: &scan)
            return
        }
        switch flag {
        case .regexp(let attached):
            patternIsPositional = false
            if attached == nil { pending = .pattern }
        case .file(let attached):
            patternIsPositional = false
            if let attached { scan.add(attached, expands: true) } else { pending = .file }
        case .files:
            patternIsPositional = false
        case .glob(let attached, let fold):
            if let attached { addGlob(attached, fold: fold, into: &scan) } else { pending = .glob(fold: fold) }
        case .equalsValue(let value, let givesPattern):
            if givesPattern { patternIsPositional = false }
            scan.add(value, expands: false)
        case .takes(let arity):
            skipValue(arity)
        case .ignore:
            break
        }
    }

    private mutating func skipValue(_ arity: OptionArity) {
        switch arity {
        case .one: pending = .skip(count: 1, thenFile: false)
        case .two: pending = .skip(count: 2, thenFile: false)
        case .fileSecond: pending = .skip(count: 1, thenFile: true)
        }
    }

    private mutating func positional(_ word: String, into scan: inout SecretPathGuard.OperandScan) {
        if patternIsPositional {
            patternIsPositional = false
        } else {
            scan.add(word, expands: true)
        }
    }

    /// `!` negates a glob: an exclusion names files the search skips. A
    /// search glob matches names with no dotfile rule (`-g '*env'` reads
    /// `.env`).
    private func addGlob(_ glob: String, fold: Bool, into scan: inout SecretPathGuard.OperandScan) {
        guard glob.hasPrefix("!") == false else { return }
        scan.add(glob, expands: true, matching: fold ? .findNameFolded : .findName)
    }
}

/// Grep-family candidate extraction: one fold of `GrepArgvScan.step` over
/// the words, read against the head's `GrepArgvSpec`. Newline words count
/// as positionals.
func grepCandidates(_ words: [String], head: String) -> SecretPathGuard.OperandScan {
    let spec = GrepArgvSpec.of(head)
    var scan = SecretPathGuard.OperandScan.empty
    var walk = GrepArgvScan()
    for word in words {
        walk.step(word, spec: spec, into: &scan)
    }
    return scan
}
