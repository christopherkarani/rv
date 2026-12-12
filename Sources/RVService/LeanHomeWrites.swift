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
    /// without deleting or only reads.
    static func cutsHomeRedirect(_ command: String, cwd: WorkingDirectory?, home: HomePath?) -> Bool {
        guard let cwd, let home, let targets = homeRedirectTargets(command, cwd: cwd.rawValue, home: home.rawValue),
              targets.isEmpty == false
        else { return false }
        let context = FilesystemAnalysisContext(
            workingDirectory: cwd,
            repositoryRoot: FilesystemLiveProbe.discoverRepositoryRoot(from: cwd.rawValue),
            homeDirectory: home)
        // A data heredoc's lines (`<?xml …?>`) are no commands.
        let read = ShellCommand(rawValue: maskNonExecutingHeredocBodies(command))
        let actions = directoryTrackedFilesystemActions(read, context: context)
        let heads = dynamicSegmentHeads(read)
        return actions.allSatisfy { action in
            action.targets.contains(where: { heads.contains($0.apparent) }) == false
                && (readsOnly(action) || writesWithoutDeleting(action))
        }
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
    static func homeRedirectTargets(_ command: String, cwd: String, home: String) -> [String]? {
        var targets: [String] = []
        // A heredoc body the shell feeds as data (`<?xml …?>`) holds no
        // redirect.
        let tokens = ShellPipeline.tokenize(maskNonExecutingHeredocBodies(command))
        // A `cd` moves every later relative target: the segments are read
        // one by one in the folders it leaves (`demotion`).
        if tokens.contains(where: { ["cd", "pushd", "popd"].contains($0.lexeme) }) { return nil }
        var readsNext = false
        for token in tokens where token.isRedirectStructural {
            let word = token.lexeme
            // An input redirect (`< f`, `<<EOF`, `<<<w`) and its word are read, not written.
            if readsNext { readsNext = false; continue }
            if word.contains(">") == false, let first = word.first, first == "<" || first.isNumber {
                readsNext = word.drop(while: { $0.isNumber || $0 == "<" || $0 == "-" }).isEmpty
                if word.contains("<") { continue }
            }
            var target = word
            if let last = word.lastIndex(of: ">") {
                // A quoted `>` beside the real one hides which is the shell's.
                guard token.wasQuoted == false else { return nil }
                target = String(word[word.index(after: last)...])
                if target.hasPrefix("|") || target.hasPrefix("&") { target.removeFirst() }
                if target.hasPrefix("(") { return nil }
                // The bare operator: its target is the next structural word.
                if target.isEmpty { continue }
            }
            // `2>&1`, `>&2`, `>&-`: a descriptor, not a file.
            if target == "-" || target.allSatisfy(\.isNumber) { continue }
            guard let path = homeRedirectPath(target, cwd: cwd, home: home) else { return nil }
            targets.append(path)
        }
        return targets
    }

    private static func homeRedirectPath(_ word: String, cwd: String, home: String) -> String? {
        guard word.isEmpty == false, word.contains(where: { "$`*?[]{}\\'\"\n".contains($0) }) == false else {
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
