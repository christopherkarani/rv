import RVDomain

// Part of the filesystem-writer parsers. Soundness rules shared by every
// writer parser live in the `ParseFilesystemWriters.swift` file header.

/// `unzip` extracts under the cwd or `-d dir`. Like `tar -x`, a default
/// extraction claims `"."` so `cd`-tracked outside cwds fail closed (M-05);
/// `.` resolves against the tracked cwd, so inside extraction stays quiet.
/// List/test/pipe modes never touch the disk and claim nothing. Residual:
/// archive-slip (`../../`) depends on member names, unknowable statically.
func parseUnzip(_ argv: Argv) -> ParsedFilesystemCommand? {
    if unzipListsOnly(argv.args) || unzipArchiveOperands(argv.args).isEmpty {
        return nil
    }
    var dests = extractOutputValues(argv.args, shorts: ["d"], longs: [])
    if dests.isEmpty {
        dests.append(".")
    }
    return writerParsed(operation: .overwrite, paths: dests)
}

/// True when `unzip` only lists, tests, or pipes members (`-l`, `-Z`, `-t`,
/// `-p`, `-c`, `-v`, `-h`): nothing is written, so no extraction root is
/// claimed. Scans clusters (`-Zl`) since unzip takes getopt-style shorts;
/// `-d` consumes its value (attached or next word), so a directory like
/// `/tmp/x` never misreads as flags.
private func unzipListsOnly(_ args: [String]) -> Bool {
    let query: Set<Character> = ["l", "Z", "t", "p", "c", "v", "h"]
    var index = args.startIndex
    while index < args.endIndex {
        let word = args[index]
        if word == "--" { return false }
        guard word.hasPrefix("-"), word.count > 1, word != "-",
            word.hasPrefix("--") == false
        else {
            args.formIndex(after: &index)
            continue
        }
        var consumesNext = false
        let letters = word.dropFirst()
        var letterIndex = letters.startIndex
        while letterIndex < letters.endIndex {
            if letters[letterIndex] == "d" {
                consumesNext = letters.index(after: letterIndex) == letters.endIndex
                break
            }
            if query.contains(letters[letterIndex]) { return true }
            letters.formIndex(after: &letterIndex)
        }
        args.formIndex(after: &index)
        if consumesNext, index < args.endIndex {
            args.formIndex(after: &index)
        }
    }
    return false
}

/// Non-flag operands (the archive plus optional member filters). A bare
/// `unzip` with no operands prints usage and extracts nothing.
private func unzipArchiveOperands(_ args: [String]) -> [String] {
    var operands: [String] = []
    var endOfFlags = false
    for word in args {
        if endOfFlags {
            operands.append(word)
            continue
        }
        if word == "--" {
            endOfFlags = true
            continue
        }
        if word.hasPrefix("-"), word.count > 1, word != "-" { continue }
        operands.append(word)
    }
    return operands
}

func parseUnzip(_ args: [String]) -> ParsedFilesystemCommand? {
    parseUnzip(Argv(program: "unzip", args: args))
}

/// `7z x a.7z` unpacks into the cwd or `-oDIR`, over what is there; `7z a
/// a.7z files` writes the archive. `l` and `t` only read.
func parse7z(_ argv: Argv) -> ParsedFilesystemCommand? {
    guard let command = argv.args.first else { return nil }
    let flags = argv.args.dropFirst().prefix { $0 != "--" }.filter { $0.hasPrefix("-") }
    switch command.lowercased() {
    case "x", "e":
        if flags.contains("-so") { return nil }
        let folder = flags.last { $0.hasPrefix("-o") }.map { String($0.dropFirst(2)) }
        return writerParsed(operation: .overwrite, paths: [folder ?? "."])
    case "a", "u", "d", "rn":
        let archive = argv.args.dropFirst().first { $0.hasPrefix("-") == false }
        return writerParsed(operation: .overwrite, paths: archive.map { [$0] } ?? [])
    default:
        return nil
    }
}

/// `cpio -i` unpacks its input into the cwd or `-D DIR`, `cpio -p DIR`
/// copies the files it is told of into `DIR`, and `cpio -o` writes the
/// archive of `-O`.
func parseCpio(_ argv: Argv) -> ParsedFilesystemCommand? {
    let scan = scanWriterArgs(
        argv.args,
        valueShorts: ["C", "D", "E", "F", "H", "I", "M", "O", "R"],
        valueLongs: ["directory", "format", "file", "pattern-file", "owner", "io-size", "message", "rsh-command"],
        bareShorts: [
            "0", "6", "A", "B", "L", "S", "V", "Z", "a", "b", "c", "d", "f", "i", "j", "k", "l", "m", "n", "o", "p", "q",
            "r", "s", "t", "u", "v", "y", "z",
        ],
        bareLongs: [
            "extract", "create", "pass-through", "list", "make-directories", "preserve-modification-time",
            "unconditional", "verbose", "quiet", "null", "link", "dereference", "sparse", "append", "reset-access-time",
            "absolute-filenames", "no-absolute-filenames", "nonmatching", "no-preserve-owner", "to-stdout", "dot",
        ])
    guard scan.failed == false, scan.sawHelp == false else { return nil }
    func has(_ letter: Character, _ long: String) -> Bool {
        scan.bareShortHits.contains(letter) || scan.bareLongHits.contains(long)
    }
    if has("o", "create") {
        return writerParsed(
            operation: .overwrite,
            paths: ["O", "F", "file"].flatMap { scan.flagValues[$0] ?? [] })
    }
    if has("t", "list") || scan.bareLongHits.contains("to-stdout") { return nil }
    let folders = (scan.flagValues["D"] ?? []) + (scan.flagValues["directory"] ?? [])
    if has("p", "pass-through") {
        return writerParsed(operation: .overwrite, paths: scan.operands.suffix(1) + folders)
    }
    guard has("i", "extract") else { return nil }
    return writerParsed(operation: .overwrite, paths: folders.isEmpty ? ["."] : folders)
}

private let dittoBareShorts: Set<Character> = ["v", "V", "X", "c", "z", "j", "x", "k", "h"]

private let dittoValueLongs: Set<String> = [
    "arch", "bom", "zlibCompressionLevel", "keepBinariesList",
    "keepBinariesPattern", "lang", "outBom", "option",
]

private let dittoBareLongs: Set<String> = [
    "keepParent", "keepBinaries", "acl", "extattr", "hfsCompression",
    "preserveHFSCompression", "qtn", "noacl", "nocache", "noclone",
    "noextattr", "nohfsCompression", "nonAtomicCopies", "nopersistRootless",
    "nopreserveHFSCompression", "noqtn", "norsrc", "clone", "help",
]

/// `ditto` (macOS) copies/extracts/archives with the destination as the last
/// operand in every mode (copy, `-c` create, `-x` extract), so only the last
/// operand is claimed. `--outBom` and `--keepBinariesList` name extra output
/// files and are claimed too. ditto takes no value shorts.
func parseDitto(_ argv: Argv) -> ParsedFilesystemCommand? {
    let scan = scanWriterArgs(
        argv.args,
        valueShorts: [],
        valueLongs: dittoValueLongs,
        bareShorts: dittoBareShorts,
        bareLongs: dittoBareLongs
    )
    var dests: [String] = []
    if scan.failed == false, scan.sawHelp == false, scan.operands.count >= 2,
        let last = scan.operands.last, last != "-"
    {
        dests.append(last)
        dests += scan.flagValues["outBom"] ?? []
        dests += scan.flagValues["keepBinariesList"] ?? []
        dests += scan.candidates
    }
    // It copies what is in a folder, never the folder itself: `src/`.
    return writerParsed(operation: .overwrite, paths: dests, sources: scan.operands.dropLast().map { $0 + "/" })
}

func parseDitto(_ args: [String]) -> ParsedFilesystemCommand? {
    parseDitto(Argv(program: "ditto", args: args))
}

private let inplaceCompressValueShorts: Set<Character> = ["S", "F", "C", "T", "M", "b"]

private let inplaceCompressValueLongs: Set<String> = [
    "suffix", "format", "check", "threads", "memory", "memlimit",
    "memlimit-compress", "memlimit-decompress", "block-size",
]

private let inplaceCompressBareShorts: Set<Character> = [
    "d", "k", "f", "t", "c", "l", "q", "v", "N", "n", "e", "r", "s", "h", "V",
    "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
]

private let inplaceCompressBareLongs: Set<String> = [
    "decompress", "keep", "force", "test", "list", "stdout", "to-stdout",
    "quiet", "verbose", "name", "no-name", "recursive", "fast", "best",
    "extreme", "rsyncable", "version", "help",
]

private let inplaceCompressNoWriteShorts: Set<Character> = ["c", "t", "l"]

private let inplaceCompressNoWriteLongs: Set<String> = [
    "stdout", "to-stdout", "test", "list",
]

/// In-place compressors (`gzip`/`gunzip`, `bzip2`/`bunzip2`, `xz`/`unxz`,
/// `compress`/`uncompress`) rewrite each operand in place plus a same-dir
/// sidecar (`.gz`/`.bz2`/`.xz`/`.Z`), so every operand is claimed: the
/// operand's own directory decides the verdict. Stdout (`-c`), test (`-t`),
/// and list (`-l`) modes write no files and claim nothing (shell redirects
/// are the fold's claim). `-r` marks the claim recursive.
func parseInplaceCompress(_ argv: Argv) -> ParsedFilesystemCommand? {
    let scan = scanWriterArgs(
        argv.args,
        valueShorts: inplaceCompressValueShorts,
        valueLongs: inplaceCompressValueLongs,
        bareShorts: inplaceCompressBareShorts,
        bareLongs: inplaceCompressBareLongs
    )
    var dests: [String] = []
    var recursive = false
    if scan.failed == false, scan.sawHelp == false,
        scan.bareShortHits.isDisjoint(with: inplaceCompressNoWriteShorts),
        scan.bareLongHits.isDisjoint(with: inplaceCompressNoWriteLongs)
    {
        dests += scan.operands
        dests += scan.candidates
        // `gunzip x.gz` writes `x`, over the one that is there.
        dests += dests.compactMap { file in
            compressedSuffixes.first(where: file.hasSuffix).map { String(file.dropLast($0.count)) }
        }
        recursive = scan.bareShortHits.contains("r")
            || scan.bareLongHits.contains("recursive")
    }
    guard dests.isEmpty == false else { return nil }
    return ParsedFilesystemCommand(
        operation: .overwrite,
        paths: dests,
        recursive: recursive,
        force: false,
        mode: nil
    )
}

private let compressedSuffixes = [".gz", ".xz", ".bz2", ".lzma", ".Z"]

func parseInplaceCompress(_ args: [String]) -> ParsedFilesystemCommand? {
    parseInplaceCompress(Argv(program: "gzip", args: args))
}

private let zipValueShorts: Set<Character> = ["b", "n", "P", "s", "O"]

private let zipValueLongs: Set<String> = [
    "temp-dir", "suffixes", "password", "split-size", "output-file", "out",
    "compression-method", "encrypt",
]

private let zipBareShorts: Set<Character> = [
    "r", "j", "m", "q", "v", "f", "u", "o", "d", "D", "X", "y", "R", "S", "g",
    "A", "c", "z", "e", "T", "h", "V", "x", "i", "l", "L", "k", "0", "1", "2",
    "3", "4", "5", "6", "7", "8", "9",
]

private let zipBareLongs: Set<String> = [
    "recurse-patterns", "grow", "adjust-sfx", "junk-paths", "move", "quiet",
    "verbose", "freshen", "update", "latest-time", "delete",
    "no-dir-entries", "strip-extra", "symlinks", "license", "help",
    "version", "test", "archive-comment",
]

/// `zip archive files...` writes the archive (first operand; `-` means
/// stdout and is skipped). `-O`/`--output-file` redirects the new archive
/// elsewhere and `-b` names a temp dir: both are claimed. `-m` (move) also
/// deletes the sources, so the sources join the claim. `-x`/`-i` patterns
/// are operands but never the first, so they stay unclaimed.
func parseZip(_ argv: Argv) -> ParsedFilesystemCommand? {
    let scan = scanWriterArgs(
        argv.args,
        valueShorts: zipValueShorts,
        valueLongs: zipValueLongs,
        bareShorts: zipBareShorts,
        bareLongs: zipBareLongs
    )
    var dests: [String] = []
    // Pure `-T`/`--test` with no file operands reads the archive;
    // there is nothing to update, so no archive claim (mirrors the
    // gzip `-t` no-write gate, but conditional: `zip -T archive files`
    // updates before testing and still claims). -m stays conservative.
    let testOnly = (scan.bareShortHits.contains("T") || scan.bareLongHits.contains("test"))
        && scan.operands.count == 1
        && scan.bareShortHits.contains("m") == false
        && scan.bareLongHits.contains("move") == false
    if scan.failed == false, scan.sawHelp == false,
        let archive = scan.operands.first, archive != "-"
    {
        if testOnly == false {
            dests.append(archive)
        }
        dests += scan.flagValues["O"] ?? []
        dests += scan.flagValues["output-file"] ?? []
        dests += scan.flagValues["out"] ?? []
        dests += scan.flagValues["b"] ?? []
        if scan.bareShortHits.contains("m") || scan.bareLongHits.contains("move") {
            dests += scan.operands.dropFirst()
        }
        dests += scan.candidates
    }
    return writerParsed(operation: .overwrite, paths: dests)
}

func parseZip(_ args: [String]) -> ParsedFilesystemCommand? {
    parseZip(Argv(program: "zip", args: args))
}
