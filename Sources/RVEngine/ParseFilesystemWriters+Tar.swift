import RVDomain

// Part of the filesystem-writer parsers. Soundness rules shared by every
// writer parser live in the `ParseFilesystemWriters.swift` file header.

// MARK: - tar

/// `tar` destination by mode. Create/append/update/delete write the `-f`
/// archive; extract writes every `-C` directory, `--one-top-level`, or the
/// working directory; `--recursive-unlink` extract parses as a recursive
/// `.delete` (it empties the tree first); list/compare parse to nil. Old-style
/// bundles (`tar xvf f.tar`) parse only as the FIRST word, matching tar, and
/// their values are the words after it, in order (`tar xfC f.tar dir`).
/// `--remove-files` deletes what it packs, so those members lead a recursive
/// `.delete`, each in the `-C` folder before it, with the archive after them.
/// `-P` extract, exec-flags (`-I`, `--to-command`, `--info-script`,
/// `--new-volume-script`, `--rsh-command`, `exec=...` checkpoint actions),
/// and the `-g` snapshot file fail closed or collect as documented below.
/// `--volno-file`/`--index-file` sidecars collect; `-G`/`--incremental`
/// reads the working directory. Longs resolve unique prefixes (both tars
/// abbreviate). Unknown shorts are SKIPPED (not failed) while every
/// value-taking short consumes: member operands never feed a destination,
/// so only `-f`/`-C`/`-g` values matter and they are consumed exactly like
/// the tool consumes them; an erroring invocation can only fail closed.
func parseTar(_ argv: Argv) -> ParsedFilesystemCommand? {
    // Nil when the tool errored or printed help: the dispatcher's fold
    // still claims any shell-side redirect target.
    guard let scan = tarScan(argv.args) else {
        return nil
    }
    return tarDecide(scan)
}

/// What `tar --remove-files` packs and then deletes, as `parseTar` names it;
/// empty for any other tar command.
func tarRemovedMembers(_ argv: Argv) -> [String] {
    guard let scan = tarScan(argv.args), scan.removesMembers else { return [] }
    return scan.members
}

/// Whether tar unpacks, or deletes what it packs: it changes files its words
/// name. A command it would refuse counts.
func tarChangesNamedFiles(_ args: [String]) -> Bool {
    guard let scan = tarScan(args) else { return true }
    return scan.mode == "x" || scan.removesMembers
}

private func tarScan(_ args: [String]) -> TarScan? {
    var scan = TarScan()
    var index = args.startIndex
    while index < args.endIndex {
        let word = args[index]
        if word == "--" {
            for member in args[(index + 1)...] { scan.addMember(member) }
            break
        }
        if word.hasPrefix("--"), word.count > 2 {
            guard let ok = tarLong(String(word.dropFirst(2)), args: args, index: &index, scan: &scan), ok else {
                return nil
            }
            continue
        }
        if word.hasPrefix("-"), word.count > 1 {
            // No `=` rejection: a value-led cluster consumes its `=` rest
            // (`-f=x.tar` reads archive `=x.tar`, exactly like the tool),
            // while a bare cluster with `=` fails when the walk meets a
            // mode conflict or skips into a mode-empty reading the tool's
            // error makes sound.
            if tarCluster(Array(word.dropFirst()), args: args, index: &index, scan: &scan) == false {
                return nil
            }
            continue
        }
        if index == args.startIndex, tarLooksLikeBundle(word) {
            if word.allSatisfy(\.isLetter) {
                guard tarBundle(word, args: args, index: &index, scan: &scan) else { return nil }
            } else if tarCluster(Array(word), args: args, index: &index, scan: &scan) == false {
                return nil
            }
            continue
        }
        scan.addMember(word)
        args.formIndex(after: &index)
    }
    return scan
}

func parseTar(_ args: [String]) -> ParsedFilesystemCommand? {
    parseTar(Argv(program: "tar", args: args))
}

private struct TarScan {
    var mode: Character?
    var archive: String?
    /// Every `-C` folder, in order: tar goes to each from the one before, so
    /// `-C /etc -C .` stays in `/etc`.
    var changeDirs: [String] = []
    var oneTopLevel: String?
    var snapshotFiles: [String] = []
    var absoluteNames = false
    var unboundedExec = false
    var recursiveUnlink = false
    var removeFiles = false
    /// The words that name what it packs or unpacks, each in the folder the
    /// `-C`s before it leave.
    var members: [String] = []
    private var memberFolder: String? { changeDirs.last }

    /// `--remove-files` while it packs: the members are deleted.
    var removesMembers: Bool {
        removeFiles && members.isEmpty == false && mode.map { "cru".contains($0) } == true
    }

    mutating func addMember(_ word: String) {
        guard let memberFolder, word.hasPrefix("/") == false, word.hasPrefix("~") == false else {
            members.append(word)
            return
        }
        members.append(memberFolder + "/" + word)
    }

    mutating func changeDirectory(to dir: String) {
        let isAbsolute = dir.hasPrefix("/") || dir.hasPrefix("~")
        changeDirs.append(isAbsolute ? dir : [memberFolder, dir].compactMap(\.self).joined(separator: "/"))
    }
}

private func tarLooksLikeBundle(_ word: String) -> Bool {
    // GNU attempts an old-style bundle read on any non-dash first word
    // (erroring on option-chars like `/`); attached values can carry any
    // bytes (`cf=/tmp/x.tar` reads archive `=/tmp/x.tar`), so only the
    // mode-letter trigger gates the bundle read. Non-bundle words are
    // members, which never feed a destination.
    // All letters is one even when a later word gives the mode
    // (`tar fC a.tar dir -x`).
    word.isEmpty == false
        && (word.allSatisfy(\.isLetter) || word.contains(where: { "cxrutdAD".contains($0) }))
}

/// An old-style first word (`xfC`): one option per letter, and those that
/// take a value take the words after it in turn. False when one is missing.
private func tarBundle(
    _ word: String, args: [String], index: inout Array<String>.Index, scan: inout TarScan
) -> Bool {
    for letter in word {
        if tarValueLetters.contains(letter) || letter == "I" || letter == "F" {
            guard index + 1 < args.endIndex else { return false }
            args.formIndex(after: &index)
            tarRecordValue(letter, value: args[index], scan: &scan)
            continue
        }
        if letter == "G" {
            scan.snapshotFiles.append(".")
            continue
        }
        // One letter read as a cluster of its own takes no further word.
        var stays = index
        guard tarCluster([letter], args: args, index: &stays, scan: &scan) else { return false }
    }
    args.formIndex(after: &index)
    return true
}

private let tarValueLetters: Set<Character> = ["f", "C", "b", "g", "H", "L", "V", "K", "N", "T", "X"]

/// One dashed cluster or old-style bundle. False only when the tool errors.
/// Unknown shorts skip (member operands never feed a destination), but every
/// value-taking short consumes: attached letters after a skipped taker would
/// otherwise re-read as mode letters (`-cHustar` mis-set update mode).
private func tarCluster(
    _ letters: [Character],
    args: [String],
    index: inout Array<String>.Index,
    scan: inout TarScan
) -> Bool {
    var letterIndex = letters.startIndex
    while letterIndex < letters.endIndex {
        let letter = letters[letterIndex]
        switch letter {
        case "c", "x", "r", "u", "t", "d", "A", "D":
            if let have = scan.mode, have != letter {
                return false
            }
            scan.mode = letter
        case _ where tarValueLetters.contains(letter):
            let rest = String(letters[letters.index(after: letterIndex)...])
            if rest.isEmpty == false {
                tarRecordValue(letter, value: rest, scan: &scan)
            } else {
                guard index + 1 < args.endIndex else {
                    return false
                }
                args.formIndex(after: &index)
                tarRecordValue(letter, value: args[index], scan: &scan)
            }
            // The value consumed the rest of the cluster (`-cf/tmp/x` must
            // not re-read `/tmp/x` as flags); the letter walk ends here.
            letterIndex = letters.endIndex
            continue
        case "P":
            scan.absoluteNames = true
        case "G":
            // `--incremental`, which takes no value. A plain word right after
            // it counts as written too, but stays a word of its own.
            let next = args.index(after: index)
            let isLast = letters.index(after: letterIndex) == letters.endIndex
            if isLast, next < args.endIndex, args[next].hasPrefix("-") == false {
                scan.snapshotFiles.append(args[next])
            } else {
                scan.snapshotFiles.append(".")
            }
        case "I", "F":
            scan.unboundedExec = true
            // The program/script value is an ignored member-word; only the
            // first word bundle-matches, so no consumption desync is possible.
            letterIndex = letters.endIndex
            continue
        default:
            break
        }
        letters.formIndex(after: &letterIndex)
    }
    args.formIndex(after: &index)
    return true
}

private func tarRecordValue(_ letter: Character, value: String, scan: inout TarScan) {
    switch letter {
    case "f":
        scan.archive = value
    case "C":
        scan.changeDirectory(to: value)
    case "g":
        scan.snapshotFiles.append(value)
    case "I", "F":
        scan.unboundedExec = true
    case "T":
        // The members a list file names are nowhere on the line.
        scan.members.append(unboundedWriteSentinel)
    default:
        // Non-location values (`-H` format, `-V` label,
        // `-X` excludes, `-K`/`-N` selectors, `-L` tape length): consumed
        // so attached mode letters cannot re-read, never collected.
        break
    }
}

/// One `--long`: true to continue, false when the tool errors, nil for
/// `--help`/`--version` (the caller maps both non-true outcomes to nil).
private func tarLong(
    _ rest: String,
    args: [String],
    index: inout Array<String>.Index,
    scan: inout TarScan
) -> Bool? {
    let name: String
    let attached: String?
    if let equals = rest.firstIndex(of: "=") {
        name = String(rest[..<equals])
        attached = String(rest[rest.index(after: equals)...])
    } else {
        name = rest
        attached = nil
    }
    func nextWord() -> String? {
        guard index + 1 < args.endIndex else { return nil }
        args.formIndex(after: &index)
        return args[index]
    }
    switch resolveTarLong(name) {
    case "file":
        guard let value = attached ?? nextWord() else { return false }
        scan.archive = value
    case "directory":
        guard let value = attached ?? nextWord() else { return false }
        scan.changeDirectory(to: value)
    case "volno-file", "index-file":
        // Written sidecars (multi-volume number, file index): collected
        // like snapshot files.
        guard let value = attached ?? nextWord() else { return false }
        scan.snapshotFiles.append(value)
    case "incremental":
        // Bare `--incremental` errors on create without `--listed-incremental`
        // and reads on extract, but a snapshot write cannot be ruled out;
        // the working directory evaluates silently inside the repository.
        scan.snapshotFiles.append(".")
    case "checkpoint":
        // Print-every-N, and N only as `--checkpoint=N`: the word after a
        // bare one is tar's own (`--checkpoint -C dir`, or nothing at all).
        break
    case "one-top-level":
        // Optional-`=` only: a bare `--one-top-level` extracts under the
        // working directory, so only the attached form names a directory.
        if let dir = attached {
            scan.oneTopLevel = dir
        }
    case "listed-incremental", "snapshot-file":
        guard let value = attached ?? nextWord() else { return false }
        scan.snapshotFiles.append(value)
    case "create":
        if tarSetMode("c", scan: &scan) == false { return false }
    case "extract", "get":
        if tarSetMode("x", scan: &scan) == false { return false }
    case "append":
        if tarSetMode("r", scan: &scan) == false { return false }
    case "update":
        if tarSetMode("u", scan: &scan) == false { return false }
    case "list":
        if tarSetMode("t", scan: &scan) == false { return false }
    case "compare", "diff":
        if tarSetMode("d", scan: &scan) == false { return false }
    case "delete":
        if tarSetMode("D", scan: &scan) == false { return false }
    case "catenate", "concatenate":
        if tarSetMode("A", scan: &scan) == false { return false }
    case "test-label":
        if tarSetMode("t", scan: &scan) == false { return false }
    case "absolute-names":
        scan.absoluteNames = true
    case "remove-files":
        scan.removeFiles = true
    case "add-file":
        guard let value = attached ?? nextWord() else { return false }
        scan.addMember(value)
    case "files-from":
        guard attached ?? nextWord() != nil else { return false }
        scan.members.append(unboundedWriteSentinel)
    case "recursive-unlink":
        scan.recursiveUnlink = true
    case "use-compress-program", "info-script", "new-volume-script",
        "rsh-command", "to-command":
        scan.unboundedExec = true
    case "checkpoint-action":
        let value = attached ?? ((index + 1 < args.endIndex) ? args[index + 1] : nil)
        if value?.contains("exec") == true {
            scan.unboundedExec = true
        }
    case "help", "version":
        return nil
    case _ where tarPlainValueLongs.contains(name):
        // A value that is no place: left as a word it would read as a member.
        if attached == nil { _ = nextWord() }
    default:
        break
    }
    args.formIndex(after: &index)
    return true
}

/// Longs that need a value in GNU tar, attached or as the next word, and
/// whose value names nothing tar writes or deletes. Spelled out in full only:
/// a shortened one is left unread, so its value counts as a member.
private let tarPlainValueLongs: Set<String> = [
    "exclude", "exclude-from", "exclude-tag", "format", "group", "label", "mode", "mtime", "owner",
    "strip-components", "transform", "xform",
]

/// Resolves a tar long against the handled universe (exact first, then the
/// unique prefix), matching getopt_long abbreviation on both GNU and BSD
/// tar. Unhandled longs (format selectors, member matchers, owner/mode
/// metadata) skip: they never name a write location, and skipping leaves
/// the tool's other words for the cases above.
private func resolveTarLong(_ name: String) -> String {
    if tarLongUniverse.contains(name) {
        return name
    }
    var match: String?
    for candidate in tarLongUniverse {
        guard candidate.hasPrefix(name) else { continue }
        guard match == nil else { return name }
        match = candidate
    }
    return match ?? name
}

private let tarLongUniverse: Set<String> = [
    "file", "directory", "one-top-level", "listed-incremental",
    "snapshot-file", "create", "extract", "get", "append", "update",
    "list", "compare", "diff", "delete", "catenate", "concatenate",
    "test-label", "absolute-names", "recursive-unlink",
    "use-compress-program", "info-script", "new-volume-script",
    "rsh-command", "to-command", "checkpoint-action", "volno-file",
    "index-file", "incremental", "checkpoint", "remove-files", "files-from",
    "add-file",
]

private func tarSetMode(_ mode: Character, scan: inout TarScan) -> Bool {
    if let have = scan.mode, have != mode {
        return false
    }
    scan.mode = mode
    return true
}

private func tarDecide(_ scan: TarScan) -> ParsedFilesystemCommand? {
    let named = tarNamedPlaces(scan)
    guard scan.unboundedExec else { return named }
    // The program tar runs may write anywhere, and tar still writes where
    // its own words say.
    guard var both = named else {
        return writerParsed(operation: .overwrite, paths: [unboundedWriteSentinel])
    }
    both.paths.append(unboundedWriteSentinel)
    return both
}

private func tarNamedPlaces(_ scan: TarScan) -> ParsedFilesystemCommand? {
    guard let mode = scan.mode else {
        return nil
    }
    switch mode {
    case "t", "d":
        // List/compare only read; a stdout redirect is the fold's claim.
        return nil
    case "c", "r", "u", "A", "D":
        var dests = scan.snapshotFiles
        if let archive = scan.archive {
            dests.append(archive)
        }
        if scan.removesMembers {
            return ParsedFilesystemCommand(
                operation: .delete, paths: scan.members + dests, recursive: true, force: true, mode: nil)
        }
        return writerParsed(operation: .overwrite, paths: dests)
    case "x":
        if scan.absoluteNames {
            return writerParsed(
                operation: .overwrite,
                paths: [unboundedWriteSentinel]
            )
        }
        var dirs = scan.snapshotFiles + scan.changeDirs
        if let top = scan.oneTopLevel {
            dirs.append(top)
        }
        if scan.changeDirs.isEmpty, scan.oneTopLevel == nil {
            dirs.append(".")
        }
        if scan.recursiveUnlink {
            guard dirs.isEmpty == false else { return nil }
            return ParsedFilesystemCommand(
                operation: .delete,
                paths: dirs,
                recursive: true,
                force: true,
                mode: nil
            )
        }
        return writerParsed(operation: .overwrite, paths: dirs)
    default:
        return nil
    }
}
