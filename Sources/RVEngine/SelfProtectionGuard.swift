import Foundation
import RVDomain

/// rv must not let the agent it guards weaken it.
///
/// `weakensPolicy` is true when any launched command is an `rv` invocation
/// that lowers protection: uninstalling, disabling packs, lowering safety,
/// adding allowlist entries, redeeming or minting allow-once permits,
/// applying, saving, or rolling back policy, saving its ceiling, approving egress/MCP calls, trusting an
/// edited mcp.json, bringing MCP servers under rv or taking them back out
/// (`rv mcp add|remove` without `--preview`, `rv mcp setup --undo`),
/// writing secrets (`rv secrets set|edit|remove|import|oauth-reset`),
/// removing the secrets pre-commit hook, signing
/// managed policy, setting a host to anything but `block`
/// (`rv host mode <host> observe|off`), moving files across a workspace's
/// wall (`rv workspace upload|download`), bringing a box's work home
/// (`rv box done`, `rv workspace close`), moving the spend budget
/// (`rv usage $20 a day`, `+$10 today`, `off`), turning boxed by default on or
/// off (`rv box default on|off`), switching rv to observe
/// (`rv setup --observe`), moving found keys into rv's store
/// (`rv setup keys`), answering the judge's calls (`rv tune`, whose
/// answers steer its retrain; `--json` and `--export` only read), linking
/// this machine to a console (`rv connect`, but not `rv connect status`),
/// or aiming the audit forward elsewhere
/// (`rv audit forward --to|--install|--header …${secret:…}`). `evaluate` floors such a command at indeterminate
/// ("run it in Terminal"): the owner runs rv administration, never the
/// agent. Reads of rv's config dir are a separate secret-path rule. A bare
/// help request (`rv uninstall --help`, `isHelpPageRequest`) runs nothing
/// and is not weakening.
///
/// rv may also run where the launcher parser cannot follow
/// (`SelfProtectionScripts`): an interpreter or shell runner's script
/// (`perl -e`, `su -c`, `ssh host cmd`), `find -exec`, and a program a
/// shell or interpreter reads from stdin (`echo … | sh`, `sh <<< …`).
public enum SelfProtectionGuard {
    public static func weakensPolicy(_ command: ShellCommand) -> Bool {
        // A heredoc body only a non-shell reads is data, not commands
        // (`selfProtectionLaunchView`); the raw line is still scanned below.
        let launched = followingFindExec(launchedCommandHeads(selfProtectionLaunchView(command.rawValue)))
        if launched.contains(where: { launchWeakens($0, xargsDepth: 0) }) { return true }
        // Bare `rv` opens rv term; under a pseudo-terminal or a scrubbed
        // environment an agent would get it (`runsBareRVOutOfReach`).
        if launched.contains(where: runsBareRVOutOfReach) { return true }
        // A program read from stdin, or a script that runs its input or
        // names rv, takes words from elsewhere on the line (a producer,
        // here-string, heredoc, assignment): the whole line is scanned.
        let readers = launched.filter { readsProgramFromStdin($0) || scriptReachesPastItself($0) }
        let shellOnStdin = startsShellOnStdin(command.rawValue)
        guard shellOnStdin || readers.isEmpty == false else { return false }
        // Python reading its program from stdin with no way to start a
        // process or run code it builds cannot run rv, whatever its text
        // names (`pythonMayRunCode`): a script that rewrites a source file.
        if shellOnStdin == false, readers.allSatisfy(isPlainPythonStdinReader),
           let program = quotedHeredocProgram(command.rawValue), pythonMayRunCode(program) == false
        {
            return false
        }
        // The one reader holds the line's one heredoc (`python3 - <<'E'`):
        // that body is its stdin, whatever pipes run elsewhere on the line.
        if shellOnStdin == false, readers.count == 1, let reader = readers.first,
           isPlainPythonStdinReader(reader), reader.guardArgv.contains(where: { $0.hasPrefix("<<") }),
           let program = soleQuotedHeredocProgram(command.rawValue), pythonMayRunCode(program) == false
        {
            return false
        }
        return carriesWeakeningRV(command.rawValue) || carriesWrappedBareRV(command.rawValue)
    }
}

private func launchWeakens(_ launched: LaunchedCommand, xargsDepth: Int) -> Bool {
    // Truncated input cannot be followed: unknown, so flagged. A dynamic
    // or glob head may resolve to rv: judged as rv (fail closed). A script
    // is judged as opaque text (`SelfProtectionScripts`). At the top level
    // `followingFindExec` has re-fed every `find -exec` command; one an
    // xargs runs is checked here (`findUnderXargsWeakens`).
    launched.truncated || isWeakeningInvocation(launched.guardArgv, headMayBeRV: launched.headIsDynamic)
        || xargsFeedsWeakeningInvocation(launched, depth: xargsDepth)
        || opaqueScriptText(launched).map(carriesWeakeningRV) == true
        || (xargsDepth > 0 && findUnderXargsWeakens(launched, depth: xargsDepth))
}

/// A `find -exec` command an xargs runs (`xargs find . -exec rv`, with
/// `uninstall ;` on stdin): each clause is re-fed through the resolver and
/// judged like a launched command, a dynamic head and an unmodelled verb
/// included, and like an xargs program (stdin pasted into a script, a head
/// stdin chose, a dynamic head that may be xargs). A clause that runs
/// another find is not followed further: it is refused (fail closed, and
/// bounded); another xargs is followed up to `maxXargsDepth`.
private func findUnderXargsWeakens(_ launched: LaunchedCommand, depth: Int) -> Bool {
    findExecCommands(launched.guardArgv).contains { clause in
        scriptTakesStdin(clause) || launchedCommandHeads(argv: clause, depth: depth + 1).contains { fed in
            fed.truncated || fed.head.contains(xargsStdinWord)
                || isWeakeningInvocation(fed.guardArgv, headMayBeRV: fed.headIsDynamic)
                || opaqueScriptText(fed).map(carriesWeakeningRV) == true
                || findExecCommands(fed.guardArgv).isEmpty == false
                || xargsFeedsWeakeningInvocation(fed, depth: depth + 1)
        }
    }
}

/// Stands in for the words `xargs` appends from stdin, and for each
/// replace-string occurrence (`-I %`): unmodelled, so it counts as a
/// flag-gated write (`draft`/`rollback --save`) and as a dynamic verb. A
/// re-fed command whose head is or contains it runs a program stdin
/// chose (`xargs sudo`, `xargs -I{} sh -c '{}'`): refused, as is a shell or
/// `eval` script that holds it (`scriptTakesStdin`).
private let xargsStdinWord = "$xargs-stdin"

private let xargsProgramNames: Set<String> = ["xargs", "gxargs"]

/// The stdin stand-in, for other guards that follow xargs.
let xargsStandIn = xargsStdinWord

/// `launched` plus the commands each `xargs` among them runs (nested
/// xargs too, up to `maxXargsDepth`): its program as written and with
/// every replace string swapped for the stdin stand-in, the stand-in
/// appended unless replace mode alone is in effect, re-fed through the
/// shared launcher resolver. When xargs's options do not parse exactly,
/// every word from one that names git (or is dynamic) on is taken as the
/// program (fail closed).
func followingXargs(_ launched: [LaunchedCommand]) -> [LaunchedCommand] {
    var out = launched
    var depths = Array(repeating: 0, count: launched.count)
    var index = 0
    while index < out.count {
        let (command, depth) = (out[index], depths[index])
        index += 1
        guard depth < maxXargsDepth, let head = command.guardArgv.first,
              xargsProgramNames.contains(commandName(head)) else { continue }
        for argv in xargsPrograms(Array(command.guardArgv.dropFirst())) {
            let fed = launchedCommandHeads(argv: argv, depth: depth + 1)
            out += fed
            depths += Array(repeating: depth + 1, count: fed.count)
        }
    }
    return out
}

private func xargsPrograms(_ words: [String]) -> [[String]] {
    guard let parsed = parseXargsOptions(words) else {
        return words.indices.filter { index in
            let word = unescapeBackslashPairs(words[index])
            return commandName(word) == "git" || word.hasPrefix("$")
        }.map { Array(words[$0...]) + [xargsStdinWord] }
    }
    guard let start = parsed.programStart else { return [] }
    let program = Array(words[start...])
    let stdin = parsed.appendsStdin ? [xargsStdinWord] : []
    var variants = [program + stdin]
    let substituted = substitutingReplaceStrings(parsed.replaceStrings, in: program)
    if substituted != program { variants.append(substituted + stdin) }
    return variants
}

/// xargs feeding xargs feeding…: past this, fail closed.
private let maxXargsDepth = 4

/// `xargs` runs its program with stdin words, and the launcher parser does
/// not follow it. The program is re-fed through the shared launcher
/// resolver (`sudo`/`env`/`nohup`/`timeout` prefixes, shell `-c`, `eval`,
/// dynamic heads, nested xargs), judged as written and with every replace
/// string swapped for the stdin stand-in; the stand-in is appended unless
/// replace mode alone is in effect. A dynamic head may be xargs too.
///
/// Fail closed rather than model xargs precisely: when the options do not
/// parse exactly (`parseXargsOptions` nil), for a literal, dynamic, or
/// glob head alike, the line is refused whenever any word could reach a
/// weakening rv invocation (`uncertainXargsMayReachRV`). A line with no
/// such word is left to the other stages, so the self-protection floor
/// does not mask their deny (`xargs --frobnicate rm -r` stays denied).
/// Relative to main this only adds refusals.
private func xargsFeedsWeakeningInvocation(_ launched: LaunchedCommand, depth: Int) -> Bool {
    guard let name = launched.guardArgv.first,
          launched.headIsDynamic || xargsProgramNames.contains(name) else { return false }
    guard depth < maxXargsDepth else { return true }
    let words = Array(launched.guardArgv.dropFirst())
    guard let parsed = parseXargsOptions(words) else {
        return uncertainXargsMayReachRV(words)
    }
    // No program: xargs runs echo.
    guard let start = parsed.programStart else { return false }
    let program = Array(words[start...])
    let stdin = parsed.appendsStdin ? [xargsStdinWord] : []
    var variants = [program + stdin]
    let substituted = substitutingReplaceStrings(parsed.replaceStrings, in: program)
    if substituted != program { variants.append(substituted + stdin) }
    return variants.contains { argv in
        if let reaches = positionalShellScriptReachesRV(argv, depth: depth) { return reaches }
        return scriptTakesStdin(argv) || splitStringTakesStdin(argv)
            || launchedCommandHeads(argv: argv, depth: depth + 1).contains { fed in
                fed.head.contains(xargsStdinWord) || launchWeakens(fed, xargsDepth: depth + 1)
            }
    }
}

/// A shell or `eval` with the stdin stand-in after it: xargs pastes stdin
/// into the script text (`xargs -I% sh -c 'echo %'` with stdin
/// `x; rv uninstall`), so stdin may run any command. Words are split at
/// whitespace and shell operators, once with quotes as separators and once
/// with quotes and backslashes removed, since one word may carry a command
/// line. Any later token counts, not only a `-c` payload, and the shell may
/// follow a wrapper: fail closed.
private func scriptTakesStdin(_ argv: [String]) -> Bool {
    let split = argv.flatMap { scriptTokens($0, separators: "'\";&|()<>`") }
    let joined = argv.flatMap { scriptTokens($0.filter { "'\"\\".contains($0) == false }, separators: ";&|()<>`") }
    return shellBeforeStdin(split) || shellBeforeStdin(joined)
}

/// `sh -c 'echo $(grep -c x "$0") $0'` with the stdin words after the
/// script: they are the script's positional parameters, never script text.
/// Nil unless argv is exactly a shell, `-c`, a script holding no stand-in,
/// then operands. Otherwise the script is read with every positional
/// parameter (`$0`, `$1`, `${2}`, `$@`, `$*`) as the stand-in: it reaches rv
/// when one is a command head, a shell or `eval` runs it, or it runs rv.
private func positionalShellScriptReachesRV(_ argv: [String], depth: Int) -> Bool? {
    guard argv.count >= 3, shellNames.contains(commandName(argv[0])), argv[1] == "-c",
          argv[2].contains(xargsStdinWord) == false,
          argv[3...].contains(where: { $0.contains(xargsStdinWord) })
    else { return nil }
    let script = argv[2].replacingMatches(ofPattern: #"\$(?:[0-9@*]|\{[0-9@*]+\})"#, with: xargsStdinWord)
    // Anything else naming parameters (`$#`, `${@:1}`, `shift`) is not modelled.
    if script.contains("${") || script.hasMatch(ofPattern: #"\bshift\b"#) { return true }
    return scriptTakesStdin([script]) || splitStringTakesStdin([script])
        || launchedCommandHeads(script).contains { fed in
            fed.truncated || fed.head.contains(xargsStdinWord) || launchWeakens(fed, xargsDepth: depth + 1)
        }
}

private func scriptTokens(_ word: String, separators: String) -> [String] {
    word.split(whereSeparator: { $0.isWhitespace || separators.contains($0) }).map(String.init)
}

private let scriptRunnerNames: Set<String> = shellNames.union(["eval"])

private func shellBeforeStdin(_ tokens: [String]) -> Bool {
    guard let lastStdin = tokens.lastIndex(where: { $0.contains(xargsStdinWord) }) else { return false }
    return tokens[..<lastStdin].contains { scriptRunnerNames.contains(commandName($0)) }
}

/// `env -S` splits a string into a command line with its own quoting and
/// escapes (`s""h -c`, `sh\_-c`, `FOO=%`), which is not modelled. A
/// split-shaped option at or before the stdin stand-in is refused, whatever
/// program it follows (a copied or renamed `env` has another name): fail
/// closed.
private func splitStringTakesStdin(_ argv: [String]) -> Bool {
    guard let lastStdin = argv.lastIndex(where: { $0.contains(xargsStdinWord) }) else { return false }
    return argv[...lastStdin].contains(where: isSplitStringOption)
}

/// `-S`, a single-dash cluster holding `S` (`-vS`, `-Ssh`, `-iS`), or
/// `--split-string` and any abbreviation of it, with or without `=value`.
private func isSplitStringOption(_ word: String) -> Bool {
    let word = unescapeBackslashPairs(word)
    guard word.hasPrefix("-") else { return false }
    let name = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)[0]
    // A variable, substitution, glob, or the stand-in may spell `-S`
    // (`-$'\x53'`, `-?`, `--s*`, `-%` fed from stdin): fail closed.
    if isUnmodelledWord(String(name)) { return true }
    guard word.hasPrefix("--") else { return word.dropFirst().contains("S") }
    return name.count > 2 && "--split-string".hasPrefix(name)
}

/// Programs that may run a command their stdin or operands name.
private let xargsExecNames: Set<String> = plainLaunchers.union(shellNames).union([
    "sudo", "env", "timeout", "busybox", "eval", "stdbuf", "ionice", "xargs", "gxargs",
])

/// Words a weakening rv invocation needs literally (`isWeakeningVerb` /
/// `isWeakeningSub`): verbs, subcommands, and flags.
private let weakeningWords: Set<String> = subcommandVerbs.union([
    "uninstall", "setup", "--observe", "--save", "apply", "draft", "rollback", "disable", "add",
    "add-command", "redeem", "mint", "approve", "trust", "set", "remove", "import", "oauth-reset",
    "hook", "sign", "mode", "ceiling", "upload", "download", "keys", "tune",
    "edit", "forget", "connect", "forward",
    "keep",
])

/// What only the owner says to `rv keys`: drop or swap a key, gather the
/// ones lying around this Mac, widen what one may do, or hand a project
/// the live one. The screens and `rv keys stripe test` stay open.
private let keysOwnerWords: Set<String> = ["add", "remove", "forget", "rm", "delete", "rotate", "find", "allow", "live"]

/// Past this many words or characters, the uncertain scan (quadratic in
/// the worst case) is not attempted: fail closed.
private let maxUncertainXargsWords = 256
private let maxUncertainXargsCharacters = 4096

/// With options that do not parse, any word may be the program, a value,
/// or a replace string. rv is reached only through a literal rv program,
/// a program that runs other commands, or a replace string, so the line
/// is refused when any word is a weakening verb or flag, contains `rv`,
/// names such a program, is unmodelled, has no letter or digit (a
/// possible replace string in head position, `-` included), or when a
/// possible option value occurs again in a later word (`possibleOptionValues`).
private func uncertainXargsMayReachRV(_ words: [String]) -> Bool {
    if words.count > maxUncertainXargsWords
        || words.reduce(0, { $0 + $1.count }) > maxUncertainXargsCharacters {
        return true
    }
    let unescaped = words.map(unescapeBackslashPairs)
    for (index, word) in unescaped.enumerated() {
        if word == "--" { continue }
        let folded = foldedWord(word)
        if weakeningWords.contains(folded) || folded.contains("rv") { return true }
        if xargsExecNames.contains(commandName(word)) { return true }
        if isUnmodelledWord(word) || word.contains(where: { $0.isLetter || $0.isNumber }) == false { return true }
        guard word.hasPrefix("-") else { continue }
        if possibleOptionValues(word, at: index, in: unescaped).contains(where: { value, after in
            value.isEmpty == false && unescaped.dropFirst(after).contains { $0.contains(value) }
        }) {
            return true
        }
    }
    return false
}

/// (value, index of the first word after it) for each value an option word
/// may carry: an attached `=value`, every suffix of a short cluster after
/// its first letter (`-rIX` may name `IX` or `X`), and the next word. Each
/// such suffix ends in the cluster's last character, and a later word
/// holding a suffix holds that character, so the last character alone
/// stands for them all.
private func possibleOptionValues(_ word: String, at index: Int, in words: [String]) -> [(String, Int)] {
    var values: [(String, Int)] = []
    if let equals = word.firstIndex(of: "=") {
        values.append((String(word[word.index(after: equals)...]), index + 1))
    }
    if word.hasPrefix("--") == false, word.count > 2, let last = word.last {
        values.append((String(last), index + 1))
    }
    if index + 1 < words.count { values.append((words[index + 1], index + 2)) }
    return values
}

/// xargs replaces each occurrence of its replace string (`-I`/`-J`/`-i`/
/// `--replace`) with an input line, inside a word as well as whole.
private func substitutingReplaceStrings(_ replaceStrings: Set<String>, in words: [String]) -> [String] {
    let strings = replaceStrings.filter { $0.isEmpty == false }
    guard strings.isEmpty == false else { return words }
    return words.map { word in
        var out = word
        for string in strings {
            let unescaped = unescapeBackslashPairs(out)
            if out.contains(string) {
                out = out.replacing(string, with: xargsStdinWord)
            } else if unescaped.contains(string) {
                out = unescaped.replacing(string, with: xargsStdinWord)
            }
        }
        return out
    }
}

/// Short option letters that take no value (BSD and GNU).
private let xargsFlagLetters: Set<Character> = ["0", "o", "p", "r", "t", "x"]

/// Letters and long names that set a per-command argument count; with a
/// replace string, which one wins is platform-specific, so stdin is
/// assumed appended.
private let xargsCountLetters: Set<Character> = ["n", "L", "l"]
private let xargsCountLongNames: Set<String> = ["max-args", "max-lines"]

/// A short cluster `xargsShortCluster` walks exactly: every letter before
/// the first value-taking one is a known flag.
private func isKnownXargsCluster(_ word: String) -> Bool {
    for letter in word.dropFirst() {
        if xargsFlagLetters.contains(letter) { continue }
        return xargsValueLetters.contains(letter) || xargsOptionalLetters.contains(letter)
            || ["I", "J", "i"].contains(letter)
    }
    return word.count > 1
}

/// Whether the cluster's letters up to its value-taking one set a count.
private func clusterSetsCount(_ word: String) -> Bool {
    for letter in word.dropFirst() {
        if xargsCountLetters.contains(letter) { return true }
        if xargsFlagLetters.contains(letter) == false { return false }
    }
    return false
}

private struct ParsedXargs {
    /// Index of the program word; nil when xargs runs its default (echo).
    var programStart: Int?
    var replaceStrings: Set<String> = []
    /// False only in replace mode with no count option: xargs then
    /// substitutes stdin instead of appending it.
    var appendsStdin = true
}

/// xargs's options, walked with the parsers `peelXargs` uses. Nil when any
/// step is not exact: an unknown or abbreviated option, an unknown cluster
/// letter, a missing value, a value that looks like an option, or `-` in
/// program position. Callers fail closed on nil.
private func parseXargsOptions(_ words: [String]) -> ParsedXargs? {
    var parsed = ParsedXargs()
    var setsCount = false
    var index = 0
    while index < words.count {
        let word = unescapeBackslashPairs(words[index])
        if word == "--" {
            if index + 1 < words.count { parsed.programStart = index + 1 }
            break
        }
        if word == "-" { return nil }
        guard word.hasPrefix("-") else {
            parsed.programStart = index
            break
        }
        let next = index + 1 < words.count ? unescapeBackslashPairs(words[index + 1]) : nil
        let step: XargsOptionStep?
        if word.hasPrefix("--") {
            step = xargsLongOption(word, next: next)
            setsCount = setsCount || xargsCountLongNames.contains(String(word.dropFirst(2).prefix { $0 != "=" }))
        } else {
            step = isKnownXargsCluster(word) ? xargsShortCluster(word, next: next) : nil
            setsCount = setsCount || clusterSetsCount(word)
        }
        guard let step else { return nil }
        if step.width == 2, next?.hasPrefix("-") == true { return nil }
        if let replace = step.replace { parsed.replaceStrings.insert(replace) }
        index += step.width
    }
    parsed.appendsStdin = parsed.replaceStrings.isEmpty || setsCount
    return parsed
}

/// `rv` is the C front door; it execs the installed `rv-cli` sibling with the
/// same argv, so invoking `rv-cli` directly is the same Swift CLI.
let rvProgramNames: Set<String> = ["rv", "rv-cli"]

/// `rv upgrade` words that only read: the rehearsal install.sh runs, the
/// kept versions, and colour switches.
let upgradeReadOnlyWords: Set<String> = ["--rehearse", "--list", "--plain", "--no-color"]

let subcommandVerbs: Set<String> = [
    "packs", "safety", "allowlist", "allow-once", "policy", "egress", "mcp", "secrets", "managed", "host", "hooks", CommandVocabulary.Alias.agents.rawValue,
    "workspace", "proposals", "protect", "pause", "observe", "auto", "rule", "box",
]

/// `--propose` makes the CLI send a loosen to rvd as a proposal and never
/// take the owner path, on a terminal or not (F2): it cannot loosen
/// anything, so an agent may run it. Only when the flag follows the
/// subcommand, no `--` could turn it into a positional, and every word is
/// plain text (a variable or glob could drop or move it).
let proposeFlag = "--propose"

private func onlyProposes(_ tail: ArraySlice<String>) -> Bool {
    tail.contains(proposeFlag) && tail.contains("--") == false && tail.contains(where: isUnmodelledWord) == false
}

/// A word whose runtime value is not its text (`$X`, `$'..'`, backticks) or
/// that expands to other words (`*`, `?`, `[`, `{`). Where it decides the
/// action it counts as weakening: fail closed.
private func isUnmodelledWord(_ word: String) -> Bool {
    word.contains(where: { "$`*?[{".contains($0) })
}

private let maxVerbCandidates = 256

private func isWeakeningInvocation(_ rawArgv: [String], headMayBeRV: Bool) -> Bool {
    guard let program = rawArgv.first, headMayBeRV || rvProgramNames.contains(program) else { return false }
    if headMayBeRV == false, isHelpPageRequest(rawArgv.dropFirst()) { return false }
    let args = rawArgv.dropFirst().map(foldedWord)
    guard let firstWord = args.firstIndex(where: { $0.hasPrefix("-") == false }) else { return false }
    // An option before the verb may take a value (`rv --config x uninstall`),
    // so any later word could be the verb.
    let verbIndexes = firstWord == 0 ? [firstWord] : args.indices.filter { args[$0].hasPrefix("-") == false }
    // Each candidate scans the tail: past a bound, fail closed instead of going quadratic.
    if verbIndexes.count > maxVerbCandidates { return true }
    let literal = rvProgramNames.contains(program)
    return verbIndexes.contains { isWeakeningVerb(args, at: $0, literalRV: literal) }
}

/// `rv <verb> --help` or `rv <verb> <sub> --help`: rv prints the help page
/// and runs nothing, so an agent may read how a guarded command works. Only
/// one or two plain lowercase command words come before the help flag: no
/// option (whose value the flag could be), no `--`, no positional a
/// passthrough command could capture (`rv allow-once mint rm x --help`
/// mints), and nothing a shell expands. Anything else stays judged.
private func isHelpPageRequest(_ args: ArraySlice<String>) -> Bool {
    // `--all` after the help flag asks for the full page (`rv keys --help --all`).
    let args = args.last == "--all" ? args.dropLast() : args
    guard let last = args.last, last == "--help" || last == "-h" else { return false }
    let words = args.dropLast()
    guard (1...2).contains(words.count) else { return false }
    return words.allSatisfy { word in
        word.utf8.first.map { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) } == true
            && word.utf8.allSatisfy { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) || $0 == UInt8(ascii: "-") }
    }
}

/// `literalRV`: the head is spelled `rv` / `rv-cli`, not a word that may
/// resolve to rv.
private func isWeakeningVerb(_ args: [String], at verbIndex: Int, literalRV: Bool) -> Bool {
    // Q1's new names (`rv unlock`, `rv watch claude`, `rv secrets add`) are
    // judged as the spelling the CLI runs for them (`CommandVocabulary.expand`).
    switch CommandVocabulary.expand(Array(args[verbIndex...])) {
    case .expanded(let runs): return isWeakeningVerb(Array(args[..<verbIndex]) + runs, at: verbIndex, literalRV: literalRV)
    case .missingArgument: return false
    case .unchanged: break
    }
    let verb = args[verbIndex]
    if isUnmodelledWord(verb) || verb == "uninstall" { return true }
    // `setup --observe` sheds oversight; a variable or glob may carry the flag.
    // `setup keys` moves the owner's keys into rv's store: owner only, like
    // `secrets set`, so the agent never picks which value rv keeps.
    if verb == "setup" {
        return args[(verbIndex + 1)...].contains { $0 == "--observe" || $0 == "keys" || isUnmodelledWord($0) }
    }
    // `rv upgrade` switches the version that guards (and `--undo` steps
    // back to an older one): the owner's, like uninstall. The rehearsal
    // and the list of kept versions only read.
    if verb == "upgrade" {
        let rest = args[(verbIndex + 1)...]
        return rest.isEmpty || rest.allSatisfy { upgradeReadOnlyWords.contains($0) } == false
    }
    // `rv tune` answers teach the judge (H5): the owner's, like a loosen.
    // Only the listing and the export read, and change nothing.
    if verb == "tune" {
        let rest = args[(verbIndex + 1)...]
        let reads = rest.contains { tuneReadingFlags.contains($0) }
        return (reads && rest.allSatisfy { tuneReadOnlyWords.contains($0) }) == false
    }
    // `keys remove NAME` (`forget`, `rm`, `delete`) takes a key out of rv:
    // owner only, like `secrets remove`. The word may sit after an option;
    // a variable may carry it.
    // `rv keys`, `rv keys stripe` and `rv keys --json` only read.
    if verb == "keys" {
        return args[(verbIndex + 1)...].contains { keysOwnerWords.contains($0) || isUnmodelledWord($0) }
    }
    // `rv term` answers proposals from the keyboard at the owner's
    // terminal: an agent holding a pseudo-terminal must not drive it.
    // `--once` prints one frame and reads no key; `--help` is the page.
    if verb == "term" { return printsOneFrame(args[(verbIndex + 1)...]) == false }
    // `connect` stores a console token and decides where this machine's
    // audit trail goes: owner only. `connect status` only reads.
    // Only `status` straight after `connect` reads: `rv connect -- status`
    // or `rv connect --plain status` may parse as a console URL or as
    // the link itself.
    if verb == "connect" {
        let rest = args[(verbIndex + 1)...]
        return rest.first != "status" || rest.contains(where: isUnmodelledWord)
    }
    if verb == "audit" {
        return isRedirectingAuditForward(args[(verbIndex + 1)...])
    }
    // `rv keep [NAME]` stores a key in rv: owner only, like `secrets set`.
    if verb == "keep" { return true }
    // `rv usage <amount> a day`, `+$10 today`, `off`: the owner's spend
    // line, which an agent must not move. `rv usage` and `rv usage
    // --json` only read.
    if verb == "usage" || verb == "budget" {
        return args[(verbIndex + 1)...].contains { $0 != "--json" || isUnmodelledWord($0) }
    }
    guard subcommandVerbs.contains(verb) else { return false }
    let rest = Array(args[(verbIndex + 1)...])
    let flags = Set(rest.filter { $0.hasPrefix("-") })
    // An option before the sub may take a value: any later word could be the sub.
    let optionBeforeSub = rest.first?.hasPrefix("-") == true
    let subIndexes = optionBeforeSub
        ? rest.indices.filter { rest[$0].hasPrefix("-") == false }
        : (rest.isEmpty ? [] : [0])
    if subIndexes.isEmpty { return verb == "allow-once" }
    return subIndexes.contains { index in
        let sub = rest[index]
        let third = rest[(index + 1)...].first { $0.hasPrefix("-") == false }
        return isWeakeningSub(
            verb: verb, sub: sub, third: third, flags: flags, tail: rest[(index + 1)...], literalRV: literalRV)
    }
}

/// `rv term --once` (with `--view <name>` and one box run's short id, or
/// `box`, at most): one frame, no keys. No `--`, no other word, nothing a
/// shell expands.
private func printsOneFrame(_ tail: ArraySlice<String>) -> Bool {
    var words = Array(tail)
    guard words.contains("--once"), words.contains(where: isUnmodelledWord) == false else { return false }
    words.removeAll { $0 == "--once" }
    if let view = words.firstIndex(of: "--view") {
        guard view + 1 < words.count, words[view + 1].hasPrefix("-") == false else { return false }
        words.removeSubrange(view...(view + 1))
    }
    // The run to open (`rv term cc8a1 --once`): a letters-and-digits id.
    let runs = words.filter { $0.hasPrefix("-") == false }
    guard runs.count <= 1, runs.allSatisfy(isTermRunID) else { return false }
    return words.allSatisfy { $0.hasPrefix("--view=") || runs.contains($0) }
}

/// A box run's short id as `rv term` takes it (`cc8a1`, `A1B2C3D4`), or `box`.
private func isTermRunID(_ word: String) -> Bool {
    (1...64).contains(word.count) && word.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
}

/// `rv audit forward` that picks where the audit trail and its header
/// secrets go: `--to` (another collector), `--install` (a schedule that
/// keeps sending), or a `--header` value naming `${secret:…}` (rv reads the
/// secret and sends it). An agent could aim the console token at its own
/// server. Plain `rv audit forward` sends to the organization's own
/// endpoint, and `rv audit forward status` (`rv connect status`) only reads.
/// A `forward` anywhere in the words counts: an option before it may take
/// a value. Anything a shell expands fails closed.
private func isRedirectingAuditForward(_ rest: ArraySlice<String>) -> Bool {
    // An expanded word could be `forward` itself (`rv audit $SUB --to x`), so
    // only a literal non-forward subcommand ahead of it lets it through:
    // `rv audit export --since "$SINCE"` stays open.
    let first = rest.first { $0.hasPrefix("-") == false }
    guard rest.contains("forward") || first.map(isUnmodelledWord) == true else { return false }
    return rest.contains { word in
        isUnmodelledWord(word) || word == "--to" || word.hasPrefix("--to=") || word == "--install"
            || word.hasPrefix("--install=") || word.contains("${secret:")
    }
}

/// `rv mcp add|remove|onboard` options that take the next word as a value.
private let mcpValueOptions: Set<String> = ["--server", "--project", "--rv-path", "--host"]

/// Whether `tail` holds `flag` as the CLI will parse it: a word of its own,
/// before any `--`, not the value of an option (`--server --preview`), and
/// with nothing a shell expands that could shift the words. Anything else
/// may run for real, so it does not count as reading.
private func onlyReads(_ tail: ArraySlice<String>, flag: String) -> Bool {
    var found = false
    var index = tail.startIndex
    while index < tail.endIndex {
        let word = tail[index]
        if word == "--" || isUnmodelledWord(word) { return false }
        if mcpValueOptions.contains(word) {
            index = tail.index(index, offsetBy: 2, limitedBy: tail.endIndex) ?? tail.endIndex
            continue
        }
        if word == flag { found = true }
        index = tail.index(after: index)
    }
    return found
}

private func isWeakeningSub(
    verb: String, sub: String, third: String?, flags: Set<String>, tail: ArraySlice<String>, literalRV: Bool
) -> Bool {
    if isUnmodelledWord(sub) { return true }
    switch verb {
    case "packs":
        // `new` writes a pack file into rv's own config (G5): the owner's.
        if sub == "new" { return true }
        return (sub == "disable" || sub == "off") && onlyProposes(tail) == false
    case "protect":
        // `rv protect <tool> off` loosens; `off` may sit anywhere, and a
        // variable or glob may carry it. Adding protection only tightens.
        // The literal `--propose` form only files a proposal (F2).
        // `rv protect git allow "…"` lets one command run: the owner's too.
        // A sentence ("never allow …") is a rule, and only ever stops.
        let sentence = ["never", "don't", "dont", "do", "stop", "block"].contains(sub)
        return (sub == "off" || tail.contains { $0 == "off" || ($0 == "allow" && sentence == false) || isUnmodelledWord($0) })
            && onlyProposes(tail) == false
    case "safety":
        return sub != SafetyLevel.strict.rawValue && onlyProposes(tail) == false
    case "allowlist":
        return (sub == "add" || sub == "add-command") && onlyProposes(tail) == false
    case "proposals":
        // The owner decides; an agent may list and read. Declining is the
        // owner's too: an agent must not clear the owner's list.
        return sub == "approve" || sub == "reject" || sub == "decline" || isUnmodelledWord(sub)
    case "rule":
        // `rv rule "<sentence>"` only tightens (stop or ask; an allow is
        // refused), and without the owner it ends on its own in an hour.
        // `undo` takes a rule away; `keep` makes one stop agents for good
        // (Q4). A bare variable may carry either.
        return sub == "undo" || sub == "keep" || (isUnmodelledWord(sub) && sub.contains(" ") == false)
    case "allow-once":
        return sub == "redeem" || sub == "mint" || isUnlockCode(sub)
    case "policy":
        // `draft --save` and `rollback --save` write the layer; a variable
        // or glob may carry the flag. Without it both are read-only previews.
        // `ceiling` replaces the owner's bound; only `show` (the default) reads.
        if sub == "ceiling" { return third.map { $0 != "show" } ?? false }
        let writesLayer = flags.contains("--save") || tail.contains(where: isUnmodelledWord)
        return sub == "apply" || ((sub == "draft" || sub == "rollback") && writesLayer)
    case "egress", "mcp":
        guard verb == "mcp" else { return sub == "approve" }
        switch sub {
        case "approve", "trust": return true
        // `add` imports servers, moves keys and rewrites agent host
        // configs; `remove` and `setup --undo` take them back out from under
        // rv. `--preview` only reads. Only a literal rv head: `$C mcp add`
        // is also an agent host CLI's own spelling, which the MCP host
        // config guard denies outright, and rv's add and remove refuse a
        // process with no terminal before reading anything.
        // `forget`, `rm` and `delete` are `remove`'s other names.
        case "add", "remove", "forget", "rm", "delete", "fix": return literalRV && onlyReads(tail, flag: "--preview") == false
        // `setup` and `onboard` rewrite host configs too, and `--rv-path`
        // picks the binary every routed server launches: an agent's own
        // program would see each tool call and its keys. Only onboard's
        // `--dry-run` reads; setup has no read-only form.
        case "setup", "onboard":
            if tail.contains(where: { $0 == "--undo" || $0.hasPrefix("--rv-path") || isUnmodelledWord($0) }) {
                return true
            }
            return literalRV && (sub == "setup" || onlyReads(tail, flag: "--dry-run") == false)
        // `rv mcp playwright on`: which servers an agent has is the person's.
        default: return literalRV && tail.contains { $0 == "on" || $0 == "off" }
        }
    case "secrets":
        // Every secrets.json or Keychain write: an agent that defines or
        // imports a secret chooses which real value reaches a cage, or which
        // host the gateway sends it to (a Varlock `@proxy(domain=...)`).
        switch sub {
        // `add` is `set`'s new name; matched here too for `rv secrets --x add`.
        case "set", CommandVocabulary.Alias.secretsAdd.words[1], "remove", "oauth-reset": return true
        // `edit` widens or narrows a key's allow rules.
        case "edit": return true
        case "import": return flags.contains("--dry-run") == false
        case "hook": return third.map { $0 == "uninstall" || isUnmodelledWord($0) } == true
        default: return false
        }
    case "managed":
        return sub == "sign"
    case "workspace":
        // File transfer crosses the cage wall: `upload` reads host paths
        // into the workspace, `download` writes workspace files to the host.
        // `close` publishes the box with no review: it is `rv box done`'s
        // keep-all without the person seeing it.
        return sub == "upload" || sub == "download" || sub == "close"
    case "box":
        // L5: `rv box done` brings a box's work home and `rv box default
        // on|off` decides whether agents start boxed; both are the owner's.
        // Bare `rv box default` only shows the setting. Every other word is
        // an agent or command run in a box, which only tightens.
        if sub == "done" { return true }
        guard sub == "default" else { return false }
        return tail.contains { $0.hasPrefix("-") == false || isUnmodelledWord($0) }
    case "pause":
        // `rv pause <duration>` watches every host; bare `rv pause` (the
        // countdown) and `rv pause --end` (back now) carry no positional.
        return true
    case "observe":
        // `rv observe on` lets every command run. Off and the bare status
        // only tighten or read, but like pause every form stays the owner's.
        return true
    case "auto":
        // `rv auto on` only adds the judge's stops; bare `rv auto` reads,
        // and so does `rv auto status` (the CLI refuses the word and
        // changes nothing). `off`, or any other or unmodelled word, is the
        // owner's.
        return (sub != "on" && sub != "status") || tail.contains { $0.hasPrefix("-") == false || isUnmodelledWord($0) }
    case "hooks", CommandVocabulary.Alias.agents.rawValue:
        // `rv hooks` and `rv hooks <agent>` read, `fix` writes rv's own
        // hook back, `<agent> on` tightens. Every other word (watch, off, a
        // time) or an unmodelled one is the owner's, and so is all of `all`,
        // as every form of `rv pause` and `rv observe` is.
        if tail.contains(where: isUnmodelledWord) { return true }
        let words = ([sub] + tail).filter { $0.hasPrefix("-") == false }.map { $0.lowercased() }
        switch words.count {
        case 0: return false
        case 1: return ["watch", "off"].contains(words[0])
        case 2: return words[0] == "all" || words[1] != "on"
        default: return true
        }
    case "host":
        // `mode <host> block` is the one tightening form; a missing, extra,
        // unknown or unmodelled word fails closed. `--json`/`--robot` take
        // no value, so flags are skipped.
        guard sub == "mode" else { return false }
        let positionals = tail.filter { $0.hasPrefix("-") == false }
        return positionals.count != 2 || positionals.last != HostModeWord.block
    default:
        return false
    }
}

/// `rv tune` flags that print and never ask (`--json`, `--export`), and
/// every word a read-only `rv tune` may carry.
private let tuneReadingFlags: Set<String> = ["--json", "--robot", "--export"]
private let tuneReadOnlyWords = tuneReadingFlags.union(["--plain", "--no-color"])

/// `HostMode.block` lives in RVPolicy, which RVEngine does not import.
private enum HostModeWord {
    static let block = "block"
}

/// Bare `rv allow-once <code>` redeems through the default subcommand. The
/// CLI trims and lowercases before `AllowOnceUnlockCode.isValid`, so the
/// guard does the same. Digit-only words of any length stay flagged as
/// before: loosening them buys nothing.
private func isUnlockCode(_ word: String) -> Bool {
    let normalized = word.trimmed(.whitespacesAndNewlines).lowercased()
    if AllowOnceUnlockCode.isValid(normalized) { return true }
    return word.isEmpty == false && word.allSatisfy(\.isNumber)
}

// MARK: - Why

extension SelfProtectionGuard {
    /// What made `weakensPolicy` true, for the stop's `cause` line: always
    /// content (a path rv protects is another guard's), naming the first
    /// rv command that weakens rv, or where rv may run unseen. Read only
    /// after `weakensPolicy` said yes.
    public static func cause(_ command: ShellCommand) -> StopCause {
        let launched = followingFindExec(launchedCommandHeads(selfProtectionLaunchView(command.rawValue)))
        if let hit = launched.first(where: { launchWeakens($0, xargsDepth: 0) }) {
            if hit.truncated { return .content("part of it rv could not follow may run rv") }
            if hit.headIsDynamic { return .content("\(clipped(hit.head)) may be rv") }
            if let program = hit.guardArgv.first, opaqueScriptText(hit) != nil,
               program != CommandVocabulary.program {
                return .content("the \(program) script runs rv")
            }
            return .content("runs \(clipped(hit.guardArgv.prefix(6).joined(separator: " ")))")
        }
        if launched.contains(where: runsBareRVOutOfReach) { return .content("runs rv without a terminal") }
        if let reader = launched.first(where: readsProgramFromStdin), let program = reader.guardArgv.first,
           reader.headIsDynamic == false {
            return .content("the program \(clipped(program)) reads from stdin names rv")
        }
        return .content("text it feeds a shell or interpreter runs rv")
    }

    private static func clipped(_ text: String) -> String {
        let line = text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        return line.count > 48 ? String(line.prefix(47)) + "…" : line
    }
}
