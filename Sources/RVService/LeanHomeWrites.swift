import Foundation
import RVDomain
import RVEngine
import RVUndo

/// Redirect writes into the home folder that the lean stop list lets run.
///
/// `core.filesystem:redirect-truncate-root-home` names any truncating
/// redirect to `~`, `$HOME` or a system folder. Into a folder of the
/// person's own (`> ~/runs/x/logs/qa.log`, `cat > ~/tools/x/run.sh <<EOF`)
/// it creates a file or replaces one rv can copy first, so it is cut when
/// every output redirect in the command is spelled out and lands:
/// - at least two levels below home, outside the shell startup files,
///   `~/.local/bin`, `~/.claude`, Claude's app folder and every protected
///   path (rv's own files, secrets, `.git`); or
/// - below a system temp folder, or on `/dev/null` and its kin.
/// A variable, glob, substitution or quoted `>` in a redirect, a target at
/// home itself, in `/etc`, `/usr` or `/`, and anything rv cannot place keep
/// the stop. A file the redirect replaces is copied first
/// (`homeRedirectCopies`): no whole copy, no run.
///
/// A new plist in `~/Library/LaunchAgents` (a login item) runs too, as the
/// owner decided; it is logged as a would-stop under this rule like every
/// cut, so `rv blocks` shows it. rv's own `dev.rv.*` agents stay protected.
extension LeanStops {
    static let homeRedirectRule = RuleID(pack: .coreFilesystem, pattern: "redirect-truncate-root-home")

    /// Whether every output redirect in `command` lands where lean may
    /// write (above), and every filesystem action it is read as writes
    /// without deleting or only reads (`homeRedirectCut`).
    static func cutsHomeRedirect(
        _ command: String, cwd: WorkingDirectory?, home: HomePath?,
        verdict: ((ShellCommand) -> EvaluationResult)? = nil
    ) -> Bool {
        homeRedirectCut(command, cwd: cwd, home: home, verdict: verdict) != nil
    }

    /// The copies a home-redirect cut of `command` runs only after, or nil
    /// when it stops. The command with its output redirects taken away
    /// (`withoutOutputRedirects`, read by `verdict`) must allow, or stop
    /// only on a write lean cuts and touch no git state: a log redirect
    /// never carries `git reset --hard > ~/x/a.log` past its own rule.
    /// Every write outside the repository lands where a redirect may
    /// (`homeRedirectPath`), and each file it replaces is copied first.
    static func homeRedirectCut(
        _ command: String, cwd: WorkingDirectory?, home: HomePath?,
        verdict: ((ShellCommand) -> EvaluationResult)?
    ) -> [CopyFirst]? {
        guard let cwd, let home, let targets = homeRedirectTargets(command, cwd: cwd.rawValue, home: home.rawValue),
              targets.isEmpty == false
        else { return nil }
        if let verdict {
            guard let bare = withoutOutputRedirects(command) else { return nil }
            let read = verdict(ShellCommand(rawValue: bare))
            switch read.decision {
            case .allow:
                break
            case .indeterminate:
                return nil
            case .deny(let deny):
                guard deny.ruleID != homeRedirectRule, read.analysis.gitAction == nil,
                      isCut(read, command: bare, cwd: cwd, home: home)
                else { return nil }
            }
        }
        let context = FilesystemAnalysisContext(
            workingDirectory: cwd,
            repositoryRoot: FilesystemLiveProbe.discoverRepositoryRoot(from: cwd.rawValue),
            homeDirectory: home)
        // A data heredoc's lines (`<?xml …?>`) are no commands.
        let read = ShellCommand(rawValue: maskNonExecutingHeredocBodies(command))
        let actions = directoryTrackedFilesystemActions(read, context: context)
        let heads = dynamicSegmentHeads(read)
        var written: [String] = []
        for action in actions {
            guard action.targets.contains(where: { heads.contains($0.apparent) }) == false else { return nil }
            if readsOnly(action) { continue }
            guard writesWithoutDeleting(action) else { return nil }
            if case .move = action { return nil }
            for target in action.targets where target.scope != .insideRepository {
                guard target.resolution != .uncertain,
                      let path = homeRedirectPath(target.canonical, cwd: cwd.rawValue, home: home.rawValue)
                else { return nil }
                written.append(path)
            }
        }
        let base = LexicalPath.normalized(home.rawValue)
        // macOS spells a temp home both ways (`/var/…`, `/private/var/…`).
        let bases = [base, "/private" + base, UndoKeeper.realPath(base) ?? base]
        var kept: [String] = []
        for path in targets + written where path.hasPrefix("/dev/") == false && kept.contains(path) == false {
            // A temp file (a log) is worth no copy; a test home below a temp
            // root still is home.
            if isBelowTemporaryRoot(path), bases.contains(where: { path.hasPrefix($0 + "/") }) == false { continue }
            kept.append(path)
        }
        let paths = kept.map { UndoPath(path: $0, isSecret: false) }
        return paths.isEmpty ? [] : [CopyFirst(cwd: cwd.rawValue, target: .outsidePaths(paths))]
    }

    /// The files the redirects in `command` replace, copied before it runs
    /// (`UndoTarget.outsidePaths` keeps only the ones that exist). Empty
    /// when every target is a device or below a temp folder.
    static func homeRedirectCopies(_ command: String, cwd: WorkingDirectory?, home: HomePath?) -> [CopyFirst] {
        guard let cwd, let home,
              let targets = homeRedirectTargets(command, cwd: cwd.rawValue, home: home.rawValue)
        else { return [] }
        let paths = targets.filter { $0.hasPrefix("/dev/") == false && isBelowTemporaryRoot($0) == false }
            .map { UndoPath(path: $0, isSecret: false) }
        return paths.isEmpty ? [] : [CopyFirst(cwd: cwd.rawValue, target: .outsidePaths(paths))]
    }

    /// Every output redirect target in `command`, resolved and normalized,
    /// or nil when one is not a place lean writes to (or cannot be read).
    /// The word after a bare operator is always its target, never an
    /// operator of its own (`> 2 > x` writes `2` and `x`); a digit target
    /// is a descriptor only after `>&`. Every unquoted `>` in the command
    /// must be one this read placed, or nothing is cut.
    static func homeRedirectTargets(_ command: String, cwd: String, home: String) -> [String]? {
        var targets: [String] = []
        // A heredoc body the shell feeds as data (`<?xml …?>`) holds no
        // redirect.
        let masked = maskNonExecutingHeredocBodies(command)
        let tokens = ShellPipeline.tokenize(masked)
        // A `cd` moves every later relative target: the segments are read
        // one by one in the folders it leaves (`demotion`).
        if tokens.contains(where: { ["cd", "pushd", "popd"].contains($0.lexeme) }) { return nil }
        var pending: RedirectWord?
        var operators = 0
        for token in tokens {
            let word = token.lexeme
            if let awaited = pending {
                pending = nil
                // The previous operator's word: its file, never an operator.
                guard token.isNewline == false else { return nil }
                if awaited == .input { continue }
                if awaited == .duplicate, word == "-" || (word.isEmpty == false && word.allSatisfy(\.isNumber)) {
                    continue
                }
                guard word.contains(">") == false, word.contains("<") == false,
                      token.wasQuoted == false || word.hasPrefix("~") == false,
                      let path = homeRedirectPath(word, cwd: cwd, home: home)
                else { return nil }
                targets.append(path)
                continue
            }
            guard token.isRedirectStructural, token.isNewline == false else { continue }
            if word.contains(">") == false {
                // An input operator alone (`<`, `3<`, `<<`, `<&`): its word is read.
                if token.wasQuoted == false, word.contains("<"),
                   word.drop(while: { $0.isNumber }).allSatisfy({ "<&-".contains($0) }) {
                    pending = .input
                }
                continue
            }
            // A quoted `>` beside the real one hides which is the shell's.
            guard token.wasQuoted == false, word.contains("$(") == false, word.contains("`") == false,
                  let first = word.firstIndex(of: ">")
            else { return nil }
            operators += 1
            var rest = word[word.index(after: first)...]
            if rest.hasPrefix(">") || rest.hasPrefix("|") { rest = rest.dropFirst() }
            var duplicate = false
            if rest.hasPrefix("&") {
                rest = rest.dropFirst()
                duplicate = true
            }
            // One operator per word; `>(cmd)` runs a command.
            guard rest.contains(">") == false, rest.contains("<") == false, rest.hasPrefix("(") == false else {
                return nil
            }
            if rest.isEmpty {
                pending = duplicate ? .duplicate : .output
                continue
            }
            let target = String(rest)
            // `2>&1`, `>&2`, `>&-`: a descriptor, not a file.
            if duplicate, target == "-" || target.allSatisfy(\.isNumber) { continue }
            guard let path = homeRedirectPath(target, cwd: cwd, home: home) else { return nil }
            targets.append(path)
        }
        guard pending == nil || pending == .input, operators == unquotedRedirectCount(masked) else { return nil }
        return targets
    }

    private enum RedirectWord { case input, output, duplicate }

    /// Unquoted `>` operators in `text` (`>>`, `>|`, `>&`, `&>` one each).
    private static func unquotedRedirectCount(_ text: String) -> Int {
        var count = 0
        var quote: Character?
        var previous: Character = " "
        var escaped = false
        for char in text {
            defer { previous = char }
            if escaped {
                escaped = false
                continue
            }
            if char == "\\", quote != "'" {
                escaped = true
                continue
            }
            if let open = quote {
                if char == open { quote = nil }
                continue
            }
            if char == "'" || char == "\"" {
                quote = char
                continue
            }
            if char == ">", previous != ">" { count += 1 }
        }
        return count
    }

    /// `command` with every output redirect and its word taken away
    /// (`git reset --hard > ~/x/a.log 2>&1` → `git reset --hard`), or nil
    /// when a quote is left open.
    static func withoutOutputRedirects(_ command: String) -> String? {
        let chars = Array(maskNonExecutingHeredocBodies(command))
        var out: [Character] = []
        var index = 0
        func skipWord() {
            while index < chars.count, chars[index] == " " || chars[index] == "\t" { index += 1 }
            var quote: Character?
            while index < chars.count {
                let char = chars[index]
                if let open = quote {
                    if char == open { quote = nil }
                    index += 1
                    continue
                }
                if char == "'" || char == "\"" {
                    quote = char
                    index += 1
                    continue
                }
                if char == "\\" {
                    index += 2
                    continue
                }
                if char.isWhitespace || ";|&<>()".contains(char) { break }
                index += 1
            }
        }
        var quote: Character?
        while index < chars.count {
            let char = chars[index]
            if let open = quote {
                if char == "\\", open == "\"", index + 1 < chars.count {
                    out += [char, chars[index + 1]]
                    index += 2
                    continue
                }
                if char == open { quote = nil }
                out.append(char)
                index += 1
                continue
            }
            if char == "\\", index + 1 < chars.count {
                out += [char, chars[index + 1]]
                index += 2
                continue
            }
            if char == "'" || char == "\"" {
                quote = char
                out.append(char)
                index += 1
                continue
            }
            let ampersandOut = char == "&" && index + 1 < chars.count && chars[index + 1] == ">"
            guard char == ">" || ampersandOut else {
                out.append(char)
                index += 1
                continue
            }
            // Descriptor digits written right before the operator are its own.
            var start = out.count
            while start > 0, out[start - 1].isNumber { start -= 1 }
            if start == 0 || out[start - 1].isWhitespace { out.removeSubrange(start...) }
            if out.last == "<" { out.removeLast() }
            index += ampersandOut ? 2 : 1
            if index < chars.count, ">|&".contains(chars[index]) { index += 1 }
            skipWord()
            out.append(" ")
        }
        return quote == nil && index <= chars.count ? String(out) : nil
    }

    /// Where a redirect (or a write beside one) lands, when lean may write
    /// there: `/dev/null` and its kin, below a temp folder, or two levels
    /// below home outside every startup place; nil otherwise. The deepest
    /// folder on the way that exists is followed through symlinks, and the
    /// place it reaches must pass too (`~/w/b` → `~/.local/bin` stops).
    static func homeRedirectPath(_ word: String, cwd: String, home: String) -> String? {
        guard let path = lexicalHomeRedirectPath(word, cwd: cwd, home: home) else { return nil }
        if path.hasPrefix("/dev/") { return path }
        var parent = (path as NSString).deletingLastPathComponent
        var rest = [(path as NSString).lastPathComponent]
        while parent != "/", FileManager.default.fileExists(atPath: parent) == false {
            rest.insert((parent as NSString).lastPathComponent, at: 0)
            parent = (parent as NSString).deletingLastPathComponent
        }
        guard let real = UndoKeeper.realPath(parent) else { return nil }
        let reached = LexicalPath.normalized(real + "/" + rest.joined(separator: "/"))
        if reached == path || reached == "/private" + path { return path }
        let lexicalHome = LexicalPath.normalized(home)
        let realHome = UndoKeeper.realPath(home).map(LexicalPath.normalized) ?? lexicalHome
        for base in Set([lexicalHome, realHome]) {
            if reached == base || isStartupPlace(reached, home: base) || RVWiringPaths.matches(reached, home: base) {
                return nil
            }
            // Below home, it must be a place a redirect may write as spelled.
            if reached.hasPrefix(base + "/"), lexicalHomeRedirectPath(reached, cwd: cwd, home: base) == nil {
                return nil
            }
        }
        if namesStartupPlace(reached) || RVInstallPathGuard.isInstallFile(reached, home: HomePath(validating: home))
            || RVInstallPathGuard.isInstallFile(reached, home: HomePath(validating: realHome)) {
            return nil
        }
        return path
    }

    private static func lexicalHomeRedirectPath(_ word: String, cwd: String, home: String) -> String? {
        guard word.isEmpty == false, word.contains(where: { "$`*?[]{}\\'\"\n()<>;|&".contains($0) }) == false else {
            return nil
        }
        let written: String
        if word == "~" || word.hasPrefix("~/") {
            written = home + word.dropFirst()
        } else if word.hasPrefix("~") {
            return nil
        } else {
            written = word.hasPrefix("/") ? word : cwd + "/" + word
        }
        let path = LexicalPath.normalized(written)
        if ["/dev/null", "/dev/stdout", "/dev/stderr", "/dev/tty"].contains(path) { return path }
        let base = LexicalPath.normalized(home)
        // Home's own startup places stop wherever home is (a test home sits
        // below a temp root).
        if path == base || isStartupPlace(path, home: base) || RVWiringPaths.matches(path, home: base) { return nil }
        if isBelowTemporaryRoot(path) { return path }
        guard path.hasPrefix(base + "/") else { return nil }
        let depth = path.dropFirst(base.count + 1).split(separator: "/").count
        guard depth >= 2, isStartupPlace(path, home: base) == false,
              RVWiringPaths.matches(path, home: base) == false
        else { return nil }
        return path
    }

    /// A shell startup file, `~/.local/bin`, `~/.claude`, Claude's app
    /// folder or rv's config folder, or a path inside one. Compared without
    /// case (macOS folders ignore it).
    private static func isStartupPlace(_ path: String, home: String) -> Bool {
        let lowered = path.lowercased()
        let guarded = (startupFiles + startupFolders).map { (home + "/" + $0).lowercased() }
        return guarded.contains { lowered == $0 || lowered.hasPrefix($0 + "/") }
    }

    private static let startupFiles = [
        ".zshrc", ".bashrc", ".bash_profile", ".profile", ".zprofile", ".zshenv", ".zlogin",
        ".zlogout", ".bash_login", ".bash_logout", ".config/fish/config.fish",
    ]
    private static let startupFolders = [
        ".local/bin", ".claude", "Library/Application Support/Claude", ".config/rv", ".ssh",
    ]

    /// Whatever home is: a path that ends in a shell startup file or sits
    /// in `.local/bin`, `.ssh` or `.config/rv` under any parent. A lean write cut never
    /// lands there (`writesWithoutDeleting`).
    static func namesStartupPlace(_ path: String) -> Bool {
        let lowered = "/" + path.lowercased()
        // `~/.claude` is left to rv's wiring rules here: an agent's notes
        // there are ordinary writes; its hook settings are protected paths.
        return startupFiles.contains { lowered.hasSuffix("/" + $0.lowercased()) }
            || startupFolders.filter { $0.hasSuffix("Claude") == false && $0 != ".claude" }.contains {
                let folder = "/" + $0.lowercased()
                return lowered.hasSuffix(folder) || lowered.contains(folder + "/")
            }
    }
}
