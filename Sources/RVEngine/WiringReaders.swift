import RVDomain

/// What `WiringWrites` asks of one command: which of its words it may write
/// to, and whether it writes to names it is fed.
extension FilesystemSegment {
    /// The words given to the program: no option, and no redirect's file.
    var operands: [String] { wordsWithoutRedirects.dropFirst().filter { $0.hasPrefix("-") == false } }

    private var wordsWithoutRedirects: [String] {
        var found: [String] = []
        var index = 0
        while index < words.count {
            let word = words[index]
            let isOperator = RedirectOperatorLexer.classify(word) != nil
            if isOperator == false, RedirectOperatorLexer.isAttachedRedirectWord(word) == false { found.append(word) }
            index += isOperator ? 2 : 1
        }
        return found
    }

    /// `mkdir`, `touch`, `install -d`: nothing there changes.
    var makesOnlyNew: Bool {
        guard case .create = action else { return false }
        return ["mkdir", "touch", "install"].contains(verb)
    }

    /// What it puts in a folder may be a folder, or files in several.
    var copiesFolders: Bool {
        switch verb {
        case "cp", "scp": has(["r", "R", "a"], ["--recursive", "--archive", "--parents"])
        case "install", "curl", "tee", "dd": false
        case "wget": has(["r", "m", "p", "x"], ["--recursive", "--mirror", "--page-requisites", "--force-directories"])
        default: true
        }
    }

    /// `ln -sfn x ~/.claude`: where that is a link, `x` takes its place.
    var replacesLink: Bool {
        verb == "ln" && has(["n", "h", "F", "T"], ["--no-dereference", "--no-target-directory"])
    }

    /// The folder it fills with what it fetches or unpacks:
    /// `python3 -m zipfile -e x.zip ~/.claude`.
    var filledFolder: String? {
        if verb == "gh" {
            guard let option = words.firstIndex(where: { $0 == "-D" || $0.hasPrefix("--dir") }) else { return nil }
            let attached = words[option].split(separator: "=", maxSplits: 1).dropFirst().first.map(String.init)
            return attached ?? words[(option + 1)...].first
        }
        let unpacks = words.contains("-m") && words.contains("-e") && words.contains { ["tarfile", "zipfile"].contains($0) }
        return unpacks || fillers.contains(verb) ? operands.last : nil
    }

    private func has(_ shorts: Set<Character>, _ longs: [String]) -> Bool {
        words.contains { word in
            word.hasPrefix("--")
                ? word.count > 3 && longs.contains { $0.hasPrefix(word) }
                : word.hasPrefix("-") && word.dropFirst().contains(where: shorts.contains)
        }
    }

    // MARK: A program rv has no parser for

    /// The words that may name a file this program writes, options and their
    /// values included (`--out=x.json`). None for a program that only reads
    /// (`jq . x.json`), and never the script an interpreter runs.
    ///
    /// Code in the words (`python3 -c …`) names none: its writes are read
    /// where the code is (`UnreadWriteScan`).
    func wordsMayBeWritten() -> [String] {
        var rest = wordsWithoutRedirects[...]
        // `npx -y prettier@3 --write x.json` runs `prettier`.
        while let head = rest.first, packageRunners.contains(basename(head)) {
            rest = rest.dropFirst().drop { $0.hasPrefix("-") || ["exec", "dlx", "x", "run"].contains($0) }
        }
        guard let head = rest.first, head.contains("=") == false else { return [] }
        let name = filesystemVerb(String(head.prefix(1) + head.dropFirst().prefix { $0 != "@" }))
        rest = rest.dropFirst()
        // `uniq in out`: the second file is written.
        if ["uniq", "xxd"].contains(name) {
            let files = rest.filter { $0.hasPrefix("-") == false && $0.allSatisfy(\.isNumber) == false }
            return files.count > 1 ? Array(files.suffix(1)) : []
        }
        if isReader(name, Array(rest)) || scriptedLines.isEmpty == false { return [] }
        guard interpreters.contains(name) else {
            // `zstd -d x.json.zst` writes `x.json`.
            return Array(rest) + rest.compactMap { word in
                [".zst", ".lz4", ".br", ".lzo"].first(where: word.hasSuffix).map { String(word.dropLast($0.count)) }
            }
        }
        let options = rest.prefix { $0.hasPrefix("-") }
        let editsInPlace = ["ruby", "perl"].contains(name) && options.contains { $0.hasPrefix("--") == false && $0.contains("i") }
        if editsInPlace { return Array(rest) }
        if options.contains(where: { word in inlineCode.contains { word == $0 } || word.hasPrefix("--eval") }) { return [] }
        let given = rest.dropFirst(options.count)
        // Python's own: `json.tool in out` writes its second file.
        if options.last == "-m", given.first == "json.tool" {
            return Array(given.dropFirst().filter { $0.hasPrefix("-") == false }.dropFirst())
        }
        return Array(given.dropFirst())
    }

    /// The shell lines an AppleScript in its words runs:
    /// `osascript -e 'do shell script "cp x ~/.claude/"'`.
    var scriptedLines: [ShellCommand] {
        guard verb == "osascript", appleScriptRunsCommand(words.joined(separator: " ")) else { return [] }
        return words.flatMap(OpaqueExecution.quotedStrings).map(ShellCommand.init(rawValue:))
    }

    /// The words a program known only to read is given. What `$( )` runs
    /// stands in a segment of its own.
    var wordsOnlyRead: [String] {
        guard isReader(verb, Array(words.dropFirst())) else { return [] }
        return words.filter { $0.contains("$(") == false }
    }

    /// An agent's own command that switches rv's hook or plugin off in its
    /// settings, or may: `codex features disable hooks`, `openclaw reset`.
    var switchesHookOff: Bool {
        let given = operands
        let named = given.dropFirst(2)
        switch (verb, given.first ?? "", given.dropFirst().first ?? "") {
        case ("codex", "features", "disable"):
            return named.contains { $0.contains("hooks") || $0.contains("$") }
        case ("openclaw", "plugins", let way), ("hermes", "plugins", let way):
            return ["disable", "uninstall", "remove", "rm"].contains(way)
                && named.contains { $0.contains("rv-guard") || $0.contains("$") }
        case ("openclaw", "config", let way), ("hermes", "config", let way):
            // `config patch` and `config set --batch-file` change any setting.
            if way == "patch" || (way == "set" && words.contains { $0.hasPrefix("--batch") }) { return true }
            return ["set", "unset"].contains(way) && named.prefix(1).contains(where: maySetPluginOff)
        case ("openclaw", "reset", _), ("openclaw", "uninstall", _):
            return true
        default:
            return false
        }
    }

    // MARK: Names it is fed

    /// The variables a loop sets, one name after another: `f` in
    /// `for f in *.json` and `while read -r f`.
    var loopNames: [String] {
        switch verb {
        case "for", "select": Array(words.dropFirst().prefix(1))
        case "read": operands
        case "while", "until": words.dropFirst().first == "read" ? words.dropFirst(2).filter { $0.hasPrefix("-") == false } : []
        default: []
        }
    }

    /// The command it runs on names it is fed or finds, whose names rv
    /// can't tell: `cp {} ~/.claude/` for `xargs -I{} cp {} ~/.claude/`.
    var fedCommand: FilesystemSegment? {
        var index = 1
        if ["fd", "fdfind"].contains(verb) {
            guard let run = words.firstIndex(where: { ["-x", "--exec", "-X", "--exec-batch"].contains($0) }) else { return nil }
            index = run + 1
        } else {
            guard ["xargs", "gxargs", "parallel"].contains(verb) else { return nil }
            while index < words.count, words[index].hasPrefix("-") {
                index += xargsValues.contains(words[index]) ? 2 : 1
            }
        }
        guard index < words.count else { return nil }
        var fed = filesystemSegment(Array(words[index...]), whole: whole, context: context)
        fed.sources = []
        return fed
    }

    /// It is given the names it runs its command on: `fd -e json -x rm`.
    var feedsItself: Bool { ["fd", "fdfind", "parallel"].contains(verb) }

    /// It deletes or writes to what a pipe, a substitution or a loop names.
    func writesWhatItIsFed(_ looped: [String]) -> Bool {
        if let fedCommand { return isReader(fedCommand.verb, Array(fedCommand.words.dropFirst())) == false }
        func isFed(_ word: String) -> Bool {
            word.contains("$(") || word.contains("`") || word == "{}"
                || looped.contains { word.contains("$" + $0) || word.contains("${" + $0) }
        }
        if let action, makesOnlyNew == false {
            if case .read = action {} else if action.targets.contains(where: { isFed($0.apparent) }) { return true }
        }
        return hasFilesystemParser(verb) == false && wordsMayBeWritten().contains(where: isFed)
    }
}

/// Whether `name` given `words` only reads the files it names.
private func isReader(_ name: String, _ words: [String]) -> Bool {
    // `launchctl print gui/$(id -u)/dev.rv.rvd; ls -l ~/Library/LaunchAgents`.
    if name == "launchctl" { return words.first.map(launchctlReaders.contains) ?? true }
    guard let writing = writesWhenTold[name] else {
        return readerPrograms.contains(name) || quietPrograms.contains(name) || shellWords.contains(name)
    }
    return words.contains { word in
        writing.contains { flag in
            guard flag.count == 2, word.hasPrefix("--") == false else { return word.hasPrefix(flag) }
            // `-Pi` for `-P -i`.
            return word.hasPrefix("-") && word.prefix { $0 != "=" }.contains(flag.dropFirst())
        }
    } == false
}

/// Git's own commands that change no file they are given.
let gitReaders: Set<String> = gitReadOnly.union([
    "commit", "push", "fetch", "describe", "branch", "tag", "remote", "ls-tree", "ls-remote", "hash-object",
    "check-attr", "name-rev", "rev-list", "reflog", "whatchanged", "difftool", "update-index", "stash",
])

/// What `launchctl` only shows. The rest starts, stops or switches a service.
private let launchctlReaders: Set<String> = [
    "print", "print-cache", "print-disabled", "list", "blame", "procinfo", "hostinfo", "resolveport", "dumpstate",
    "getenv", "managerpid", "manageruid", "managername", "error", "version", "help",
]

/// Besides `readerPrograms`: what lists, checks, compares or shows a file,
/// posts its words elsewhere, or opens it for the person.
private let quietPrograms: Set<String> = [
    "nl", "column", "tac", "rev", "cut", "paste", "tr", "fold", "comm", "join", "fmt", "expand", "look",
    "awk", "gawk", "mawk", "nawk", "du", "df", "fd", "fdfind", "exa", "eza", "lsd",
    "mdls", "mdfind", "otool", "ldd", "nm", "objdump", "readelf", "size", "cksum", "sum", "b2sum",
    "sha224sum", "sha384sum", "spctl", "lsof", "fuser", "pgrep", "ps", "which", "whereis", "type",
    "fswatch", "inotifywait", "watch", "open", "xdg-open", "code", "cursor", "subl", "zed", "delta", "difft", "colordiff",
    "sdiff", "vimdiff", "glab", "hub", "say", "notify-send", "sleep", "date", "seq", "shellcheck",
    // Agents: which one may start is judged on its own (`AgentWithoutRV`).
    "claude", "codex", "gemini", "cursor-agent", "opencode", "pi", "rvd",
]

private let shellWords: Set<String> = [
    "", "if", "then", "elif", "else", "fi", "for", "select", "while", "until", "do", "done", "case", "esac", "in", "function",
    "time", "!", "[[", "{", "}", "((", "export", "local", "declare", "typeset", "readonly", "set", "unset", "shift", "read",
    "mapfile", "readarray", "let", "alias", "unalias", "command", "hash", "source", ".", "trap", "wait", "return", "exit",
    "break", "continue", "kill",
]

/// Formatters, linters and the like, with the options that make them write
/// a file they are given.
private let writesWhenTold: [String: [String]] = [
    "find": ["-fprint", "-fls"], "gfind": ["-fprint", "-fls"], "bfs": ["-fprint", "-fls"], "tree": ["-o"],
    "less": ["-o", "-O", "--log-file", "--LOG-FILE"], "base64": ["-o", "--output"], "xmllint": ["-o", "--output"],
    "gh": ["-O", "--output"], "ssh": ["-E"], "lipo": ["-output"], "codesign": ["-s", "--sign", "--remove-signature"],
    "yq": ["-i", "--in-place", "--inplace"], "jaq": ["-i", "--in-place"], "jsonlint": ["-i", "--in-place"],
    "prettier": ["-w", "--write"], "shfmt": ["-w", "--write"], "biome": ["--write", "--fix", "--apply"],
    "eslint": ["-o", "--output-file", "--fix"], "ajv": ["-o"], "openssl": ["-out"], "xattr": ["-w", "-d", "-c"],
    "plutil": ["-replace", "-insert", "-remove", "-convert", "-create", "-extract"],
]

/// Fill a folder with what they fetch or unpack.
private let fillers: Set<String> = ["aws", "gsutil", "gcloud", "rclone", "sftp", "s3cmd", "s5cmd", "unar", "unrar", "pax"]

/// The agents whose own commands may switch rv's hook or plugin off
/// (`switchesHookOff`).
let hookSwitchers: Set<String> = ["codex", "openclaw", "hermes"]

/// Whether the setting `key` decides if rv's plugin loads: any under
/// `plugins` but another plugin's own (`plugins.entries.other.enabled`).
private func maySetPluginOff(_ key: String) -> Bool {
    let parts = key.split { ".[]\"'".contains($0) }
    guard let first = parts.first, first == "plugins" || first.contains("$") else { return false }
    return parts.count < 3 || parts[1] != "entries" || parts[2] == "rv-guard" || parts[2].contains("$")
}

private let interpreters: Set<String> = [
    "python", "python3", "node", "deno", "bun", "ruby", "perl", "php", "lua", "Rscript", "tclsh",
    "sh", "bash", "zsh", "dash", "ksh", "fish",
]

private let inlineCode: Set<String> = ["-c", "-e", "-p", "-pe", "-E", "-r", "-ne", "-n", "-"]

private let packageRunners: Set<String> = ["npx", "bunx", "pnpx", "uvx", "npm", "pnpm", "yarn", "pipx"]

/// The options of `xargs` whose value is the next word.
private let xargsValues: Set<String> = ["-n", "-I", "-P", "-L", "-d", "-E", "-s", "-a", "-J", "-R", "-S"]
