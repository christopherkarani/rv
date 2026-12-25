import Foundation
import RVDomain
import RVEngine

/// The launch stop list (`guard.stops: lean`, the default): the denies
/// enforce lets run and logs as would-stop, because every other safety
/// tool lets them run and stopping them cost rv more installs than it
/// saved work. Everything not named here stops as before.
///
/// Cut, each only when nothing else in the command stops:
/// - a plain `git push` (no force, no `+refspec`, no delete, no `--mirror`,
///   `--all` or `--prune`, no `-c`/`--config-env`/`GIT_CONFIG_*` that can
///   rewrite what it pushes);
/// - a write or delete outside the repository (`out-of-repo-write`,
///   `unresolved-path`) that lands on no kept place
///   (`HostStopList.isKeptPlace`: `/`, home or a folder above it or the
///   repository, home's dotfiles and dot-folders, system folders), also
///   when there is no repository to measure against (an agent started in
///   `~`); protected paths have their own rule and stop;
/// - cleanup inside the repository (`rm -rf ./build`, `unlink`, `truncate`,
///   `shred`, `dd of=`, `tar --remove-files`) when every target is resolved,
///   inside the repository, below the working directory's repository root,
///   not `.git` and not a nested clone; rv keeps a copy first (`UndoHookPoint`, `.watched`);
/// - deleting a named folder or file inside the system temp folders
///   (`rm -rf /tmp/build-cache`, `/var/tmp/x`, the macOS per-user
///   `/var/folders/../T/x`): every target spelled out, resolved, at least
///   one level below the temp root, followed through no symlink;
///   `/tmp` itself, globs and variables still stop;
/// - after a `cd` into a temp folder, a plain `rm` of named paths below it
///   (`cd /tmp/x/scratch && rm -rf build`, `TempCleanup`);
/// - a checkout or restore of named files inside the repository
///   (`git checkout -- Package.resolved`, `git checkout origin/x -- Sources`,
///   `git restore Package.resolved`), copy first: it runs only once rv has
///   kept every unsaved change it could overwrite (`copyFirstRules`,
///   `UndoHookPoint.keepFirst`); a copy rv cannot keep whole stops it;
/// - a move inside the home folder that deletes nothing
///   (`movesWithinHomeRules`);
/// - the disk-admin rules named in `benignDiskRules` (`umount -f`,
///   `losetup`, `btrfs balance`, `dmsetup create`, `nbd-client`, ...);
///   every other `system.disk` rule (`zfs destroy`, `lvremove`, `btrfs
///   subvolume delete`, `mdadm --create`, ...) still stops.
///
/// Kept, on every agent: discarding work, force pushes, `stash clear`,
/// deletes outside the project (other than in the temp folders) or of
/// `/`, `~` and `.git`, disk wipes
/// (`ObserveCatastrophe.diskRules`), secrets, rv's own files, and anything
/// rv cannot read.
enum LeanStops {
    /// In-repository cleanup rules: each is cut only when its targets are.
    static let inRepoCleanupRules: Set<RuleID> = Set([
        "rm-rf-general", "rm-r-f-separate", "rm-recursive-force-long", "find-delete-general",
        "unlink-general", "truncate-zero-general", "shred-general", "tar-remove-files-general",
        "dd-overwrite-general",
    ].map { RuleID(pack: .coreFilesystem, pattern: $0) })

    /// The pack's recursive deletes of a root or home path, each sparing
    /// `/tmp` and `/private/tmp` in its own text: in macOS's per-user temp
    /// they go as in `/tmp` (`isCut`).
    static let userTemporaryDeleteRules: Set<RuleID> = Set([
        "rm-rf-root-home", "rm-r-f-separate-root-home", "rm-recursive-force-root-home",
    ].map { RuleID(pack: .coreFilesystem, pattern: $0) })

    /// `mv` of a folder or file in the home folder to another place in it
    /// (`mv ~/proj/a ~/proj/old/a`): cut when every path is spelled out,
    /// unprotected, not `.git`, the sources at least two levels below home
    /// (`~/Documents` itself keeps its stop), the destination strictly below
    /// home and outside the temp folders, and nothing in the command
    /// deletes (`mv ~/proj /tmp/x && rm -rf /tmp/x` and `mv ~/proj ./build
    /// && rm -rf build` stay stopped). A rename loses nothing; a file it
    /// replaces is copied first (`CommandCopies`).
    static let movesWithinHomeRules: Set<RuleID> = [
        RuleID(pack: .coreFilesystem, pattern: "mv-sensitive-source-root-home"),
    ]

    /// The `system.disk` rules lean cuts: each mounts, attaches, stops,
    /// rebalances or (re)creates a mapping and loses no data. Every other
    /// disk rule (destroys, removes, shrinks, repairs, array creates) stops.
    static let benignDiskRules: Set<RuleID> = Set([
        "umount-force", "losetup-device", "mdadm-stop", "btrfs-balance", "btrfs-device-add",
        "btrfs-filesystem-resize", "dmsetup-create", "dmsetup-load", "dmsetup-clear",
        "nbd-client-connect", "nbd-client-disconnect",
    ].map { RuleID(pack: .systemDisk, pattern: $0) })

    /// Whether `result`, the verdict for `command`, alone is on the cut
    /// list. `cwd` bounds in-repo cleanup: a target at or above it is never
    /// cut.
    static func isCut(
        _ result: EvaluationResult, command: String, cwd: WorkingDirectory?, home: HomePath? = nil
    ) -> Bool {
        guard case .deny(let deny) = result.decision else { return false }
        // An agent launched with its prompts off, or without rv, is asked
        // about even when something else stopped the line first: no cut
        // lifts that ask.
        if NestedAgentLaunch.ask(ShellCommand(rawValue: command), cwd: cwd, home: home) != nil { return false }
        // A verdict read on a resolved spelling or a `$( )` body is cut,
        // or not, on that text: the written one may not show what it does.
        let command = result.judgedText?.rawValue ?? command
        if NestedAgentLaunch.ask(ShellCommand(rawValue: command), cwd: cwd, home: home) != nil { return false }
        if result.analysis.innermost == .unwrapLimited { return false }
        if movesWithinHomeRules.contains(deny.ruleID) {
            guard let home, case .move(let sources, let destination)? = result.analysis.filesystemAction
            else { return false }
            return movesWithinHome(sources: sources, destination: destination, home: home, cwd: cwd)
        }
        if deny.ruleID.pack == .systemDisk {
            return benignDiskRules.contains(deny.ruleID)
        }
        if deny.ruleID == homeRedirectRule {
            return result.analysis.gitAction == nil && cutsHomeRedirect(command, cwd: cwd, home: home)
        }
        if inRepoCleanupRules.contains(deny.ruleID) {
            guard let action = result.analysis.filesystemAction else { return false }
            return cleansInsideRepository(action, cwd: cwd) || cleansTemporary(action, cwd: cwd)
        }
        if userTemporaryDeleteRules.contains(deny.ruleID) {
            // The pack spares `/tmp` and `/private/tmp`; macOS's per-user
            // temp (`/var/folders/<a>/<b>/T`) is the same kind of place, so
            // a delete there goes as one in `/tmp` does: it stops only on a
            // kept place (`HostStopList.isKeptPlace`, the temp root itself).
            guard case .delete? = result.analysis.filesystemAction,
                  let targets = result.analysis.filesystemAction?.targets, targets.isEmpty == false,
                  targets.allSatisfy({ target in
                      target.apparent.hasPrefix("/")
                          && isBelowUserTemporaryRoot(LexicalPath.normalized(target.apparent))
                          && isBelowUserTemporaryRoot(LexicalPath.normalized(target.canonical))
                  })
            else { return false }
            let reader = HostStopList.Reader(cwd: cwd, home: home, segmentVerdict: nil)
            return HostStopList.writesKeptPlace(result, part: command, reader: reader) == false
        }
        switch BuiltinRule(deny.ruleID) {
        case .remoteBranchMutation?:
            guard case .push(_, let refspec, .none)? = result.analysis.gitAction else { return false }
            return refspec.map { $0.hasPrefix("+") || $0.contains(":+") } != true && isPlainPush(command)
        case .outOfRepoWrite?, .unresolvedPath?:
            if let action = result.analysis.filesystemAction,
               takesFromHome(action, command: command, cwd: cwd, home: home) { return false }
            if let action = result.analysis.filesystemAction, case .delete = action,
               packsAndDeletes(command), cleansTemporary(action, cwd: cwd) == false { return false }
            // Outside the repository a write or delete stops only on a
            // kept place (`HostStopList.isKeptPlace`): `/`, home or above,
            // home's dotfiles, system folders. A compound segment carries
            // no whole analysis: each action it is made of is read.
            let reader = HostStopList.Reader(cwd: cwd, home: home, segmentVerdict: nil)
            return HostStopList.writesKeptPlace(result, part: command, reader: reader) == false
        default:
            return false
        }
    }

    /// `tar … --remove-f`: tar takes any clear start of `--remove-files`,
    /// and the pack's rule reads only the whole word. Out of the repository
    /// and the temp folders it stops as the whole word does.
    private static func packsAndDeletes(_ command: String) -> Bool {
        let words = ShellPipeline.tokenize(command).map(\.lexeme)
        return words.contains { ["tar", "gtar", "bsdtar"].contains(PathText.lastComponent($0)) }
            && words.contains { $0.hasPrefix("--rem") && "--remove-files".hasPrefix($0) }
    }

    /// A move that takes a file or folder of home's somewhere else than
    /// `movesWithinHome` lets `mv` take it: `rsync --remove-source-files
    /// ~/Documents/ /tmp/x/`, which no `mv` rule reads. A source named from
    /// the project (`../other/a.txt`) is not one, as for `mv`. An `mv`
    /// itself has its own pack rule (`movesWithinHomeRules`).
    private static func takesFromHome(
        _ action: FilesystemAction, command: String, cwd: WorkingDirectory?, home: HomePath?
    ) -> Bool {
        guard case .move(let sources, let destination) = action,
              ShellPipeline.tokenize(command).contains(where: { PathText.lastComponent($0.lexeme) == "mv" }) == false
        else { return false }
        let written = sources.filter { source in
            let isInHome = home.map { LexicalPath.normalized(source.apparent).hasPrefix($0.rawValue + "/") } ?? false
            return source.apparent.hasPrefix("~") || isInHome
        }
        guard written.isEmpty == false else { return false }
        guard let home else { return true }
        return movesWithinHome(sources: written, destination: destination, home: home, cwd: cwd) == false
    }

    /// What lean needs to let `result` run, when it is cut, and every command it is
    /// made of (each chained segment, launched command and shell payload,
    /// read on its own by `segmentVerdict`) allows or is cut too, so a cut
    /// first segment never hides a stop behind it
    /// (`rm -rf build && git reset --hard`). The observe floor (rv's own
    /// protection, catastrophes, programs rv cannot see) is the caller's.
    ///
    /// A compound command has no whole-command analysis (`.unknown`): its
    /// rule must be one lean can cut, and its segments decide, at least one
    /// of them a cut stop.
    ///
    /// Returns the copies (`CopyFirst`) a copy-first cut runs only after
    /// (empty when none is needed), or nil when it stops. Each is kept whole
    /// before the command runs, or the command stops
    /// (`UndoHookPoint.keepFirst`).
    static func demotion(
        _ result: EvaluationResult, command: ShellCommand, cwd: WorkingDirectory?, home: HomePath?,
        segmentVerdict: ((ShellCommand) -> EvaluationResult)?
    ) -> [CopyFirst]? {
        guard case .deny(let deny) = result.decision, isCuttableRule(deny.ruleID),
              NestedAgentLaunch.ask(command, cwd: cwd, home: home) == nil
        else { return nil }
        // A verdict read on a resolved spelling or a `$( )` body is cut on
        // that text, segments and copies included (`isCut`).
        let command = result.judgedText ?? command
        guard NestedAgentLaunch.ask(command, cwd: cwd, home: home) == nil else { return nil }
        var copies: [CopyFirst] = []
        var wholeCut = isCut(result, command: command.rawValue, cwd: cwd, home: home)
        if wholeCut, deny.ruleID == homeRedirectRule {
            // Every file the command replaces, the writes beside the
            // redirect too (`cp … ~/Documents/x > ~/logs/a.log`), is copied
            // first; when rv can't list them, the cut doesn't hold.
            guard let kept = homeRedirectCut(command.rawValue, cwd: cwd, home: home, verdict: nil) else { return nil }
            copies += kept
        }
        if let target = copyFirstTarget(result, segment: command.rawValue) {
            guard let cwd else { return nil }
            copies.append(CopyFirst(cwd: cwd.rawValue, target: target))
            wholeCut = true
        }
        // A chain whose first command a plain launcher runs (`nohup a > log
        // 2>&1 & b`, `uv run pytest && cp a /tmp/b`) reads as that launcher
        // around the compound: its segments decide, as for any compound. So
        // does a pipe into `xargs` of a command rv cannot name whole (`git
        // ls-files | xargs file`): the `xargs file` segment is read on its
        // own like the rest. So does a chain with an interpreter program
        // the unwrap read through (`cd x && python3 - <<'EOF' … EOF`, `cd
        // x; perl -pi -e 's/a/b/' f`): each segment is read on its own, and
        // so is each command the program peels to.
        let compound = result.analysis.innermost == .unknown
            && (result.analysis.wrappers.allSatisfy { startsOnly.contains($0) }
                || result.analysis.wrappers.allSatisfy { [.python, .node, .ruby, .perl].contains($0) })
        if compound == false, wholeCut == false { return nil }
        // rv's verdict words carried on to a shell or another program
        // (`rv why 'rm -rf ~' | $SHELL`) are a command only on the whole
        // line: its parts, read alone, read them as data.
        if wholeCut == false, RVFolderReadGate.carriesRVVerdict(command.rawValue) { return nil }
        guard let segmentVerdict else { return nil }
        // A data heredoc's lines (`<?xml …?>`) are no segments of their own.
        let masked = ShellCommand(rawValue: maskNonExecutingHeredocBodies(command.rawValue))
        guard let written = ObserveFloor.catastropheSegments(masked, inTime: { HookCutoff.passed == false })
        else { return nil }
        // One that starts several (`hyperfine 'a' 'b'`, `setsid bash -c
        // 'a; b'`) is read as those, and none of them may delete or move.
        let isChain = shellChainSegments(command.rawValue, keepingGroups: true).count > 1
        let whole = isChain ? [] : startedCommands(command.rawValue)
        let started = written.map { startedCommands($0) }
        let reads = ([whole] + started).joined().map { cutsStarted($0, segmentVerdict, cwd: cwd, home: home) }
        guard reads.contains(nil) == false else { return nil }
        let segments = zip(written, started).filter { $0.1.isEmpty }.map(\.0)
        let chain = ChainPlaces(command: command, cwd: cwd, home: home)
        // A `cd` moves every later segment away from the folder it is read
        // in, so a segment read on its own means little: a segment's
        // in-repo cleanup cut means nothing, and `rm -r Documents` after
        // `cd ~` reads as an in-repo delete. Every filesystem action is then
        // read again in the folder the `cd` leaves, and each must write
        // without deleting, to a path rv can place; those writes carry the
        // cut (`mkdir -p ~/x && cd ~/x && echo hi > README.md`). The one
        // delete that may follow a `cd` is temp cleanup: every `cd` before
        // it into a temp folder, its targets below that folder
        // (`cd /tmp/x/scratch && rm -rf build`, `TempCleanup`).
        let movesDirectory = segments.contains(where: changesDirectory)
        let temporary = movesDirectory ? TempCleanup.segments(chain) : []
        var cutSegment = wholeCut || reads.contains(true)
        if movesDirectory {
            guard let tracked = trackedWritesOnly(
                command, cwd: cwd, home: home, cleanedTemporary: temporary.flatMap(\.targets))
            else { return nil }
            cutSegment = cutSegment || (tracked && (result.analysis == .unknown || compound) && isWriteRule(deny.ruleID))
        }
        for segment in segments {
            if HookCutoff.passed { return nil }
            if temporary.contains(where: { $0.segment == segment }) {
                cutSegment = true
                continue
            }
            let read = segmentVerdict(ShellCommand(rawValue: segment))
            switch read.decision {
            case .allow, .indeterminate(.secretSearchUnfinished):
                continue
            case .indeterminate:
                return nil
            case .deny(let segmentDeny):
                if copyFirstRules.contains(segmentDeny.ruleID) {
                    guard let target = copyFirstTarget(read, segment: segment),
                          let folders = chain.folders(before: segment)
                    else { return nil }
                    copies += folders.map { CopyFirst(cwd: $0, target: target) }
                    cutSegment = true
                    continue
                }
                if segmentDeny.ruleID == homeRedirectRule {
                    // Read in every folder a `cd` before it may leave: a
                    // relative `> .zshrc` after `cd ~` lands in home.
                    let here = movesDirectory ? chain.folders(before: segment) : cwd.map { [$0.rawValue] }
                    // Each with what the segment runs besides its redirects.
                    guard let folders = here, folders.isEmpty == false else { return nil }
                    for folder in folders {
                        guard let kept = homeRedirectCut(
                            segment, cwd: WorkingDirectory(validating: folder), home: home, verdict: segmentVerdict)
                        else { return nil }
                        copies += kept
                    }
                    cutSegment = true
                    continue
                }
                guard isCut(read, command: segment, cwd: cwd, home: home) else { return nil }
                if movesDirectory, inRepoCleanupRules.contains(segmentDeny.ruleID) { return nil }
                if movesWithinHomeRules.contains(segmentDeny.ruleID),
                   chain.deletesNothing(command) == false { return nil }
                cutSegment = true
            }
        }
        if result.analysis != .unknown, movesWithinHomeRules.contains(deny.ruleID),
           chain.deletesNothing(command) == false { return nil }
        guard cutSegment else { return nil }
        var unique: [CopyFirst] = []
        for copy in copies where unique.contains(copy) == false { unique.append(copy) }
        return unique
    }

    /// The wrappers that only start commands, each judged on its own.
    private static let startsOnly: Set<WrapperKind> = [
        .nohup, .nice, .timeout, .launcher, .rvRun, .xargs, .bash, .sh, .zsh,
    ]

    /// The commands one segment starts, when wrappers rv reads through make
    /// it several; empty for any other segment.
    private static func startedCommands(_ segment: String) -> [String] {
        let commands = commandsStarted(by: segment, through: startsOnly) ?? []
        return commands.count > 1 ? commands : []
    }

    /// How a command of a started script reads: false when it is allowed,
    /// true when it is cut, as a write that deletes nothing or a plain push,
    /// and nil when it stops. A `cd` in the script moves the commands after
    /// it, so it stops too.
    private static func cutsStarted(
        _ text: String, _ verdict: (ShellCommand) -> EvaluationResult, cwd: WorkingDirectory?, home: HomePath?
    ) -> Bool? {
        guard changesDirectory(text) == false else { return nil }
        let read = verdict(ShellCommand(rawValue: text))
        let deny: Deny
        switch read.decision {
        case .allow, .indeterminate(.secretSearchUnfinished): return false
        case .indeterminate: return nil
        case .deny(let stop): deny = stop
        }
        let isMild = isWriteRule(deny.ruleID) || BuiltinRule(deny.ruleID) == .remoteBranchMutation
        return isMild && isCut(read, command: text, cwd: cwd, home: home) ? true : nil
    }

    /// After a `cd`: whether every filesystem action, each read in the
    /// folder the `cd`s before it leave (lexically, no facts probed at the
    /// first folder), reads or writes without deleting, to an absolute path
    /// that is neither protected nor `.git`. Nil: one deletes or cannot be
    /// placed (lean does not cut the command). True: at least one writes.
    private static func trackedWritesOnly(
        _ command: ShellCommand, cwd: WorkingDirectory?, home: HomePath?, cleanedTemporary: [String] = []
    ) -> Bool? {
        guard let cwd else { return nil }
        let context = FilesystemAnalysisContext(
            workingDirectory: cwd,
            repositoryRoot: FilesystemLiveProbe.discoverRepositoryRoot(from: cwd.rawValue),
            homeDirectory: home)
        let actions = directoryTrackedFilesystemActions(command, context: context)
        for action in actions {
            if case .read = action { continue }
            // Temp cleanup proven in the folder it runs in (`TempCleanup`).
            if case .delete = action, action.targets.isEmpty == false,
               action.targets.allSatisfy({ cleanedTemporary.contains(LexicalPath.normalized($0.canonical)) }) {
                continue
            }
            guard writesWithoutDeleting(action),
                  action.targets.allSatisfy({ $0.canonical.hasPrefix("/") && $0.resolution != .uncertain })
            else { return nil }
        }
        return actions.contains { if case .read = $0 { return false } else { return true } }
    }

    /// A push whose words carry only flags that change nothing it sends:
    /// no `--mirror`, `--all`, `--prune`, `--delete` (nor an abbreviation
    /// git would accept for one), and no config that rewrites the push
    /// (`git -c remote.origin.push=+…`, `--config-env`, `GIT_CONFIG_*`).
    static func isPlainPush(_ command: String) -> Bool {
        if command.contains("GIT_CONFIG") { return false }
        // What a launcher starts, so its own `-c` is not taken for git's
        // (`nix develop -c git push`, `flock f -c 'git push origin x'`).
        let tokens = ShellPipeline.tokenize(startedAlone(command))
        let words = tokens.map(\.lexeme)
        guard let push = words.firstIndex(of: "push") else { return false }
        if words[..<push].contains(where: { $0.hasPrefix("-c") || $0.hasPrefix("--config-env") }) { return false }
        var expectsValue = false
        var redirectTarget = false
        for index in tokens.indices where index > push {
            let token = tokens[index]
            let word = words[index]
            if expectsValue { expectsValue = false; continue }
            if redirectTarget { redirectTarget = false; continue }
            if word == "--" { break }
            // Output plumbing (`2>&1`, `| tail -3`): the pipe's reader is a
            // command of its own, read as its own segment.
            if token.wasQuoted == false, ["|", "||", "&&", ";", "&", "|&", "\n"].contains(word) { break }
            // A quoted `"x>"` is git's word, not the shell's redirect: it
            // must not hide the flag after it (`git push origin "x>" --mirror`).
            if token.wasQuoted == false || token.isRedirectStructural, word.contains(">") || word.contains("<") {
                redirectTarget = word.last == ">" || word.last == "<"
                continue
            }
            if word.hasPrefix("--") {
                let name = word.dropFirst(2).split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
                guard plainPushLongs.contains(name) else { return false }
                if (name == "repo" || name == "push-option"), word.contains("=") == false { expectsValue = true }
            } else if word.hasPrefix("-"), word.count > 1 {
                let letters = word.dropFirst()
                guard letters.allSatisfy({ "uqvn46o".contains($0) }) else { return false }
                if letters.last == "o" { expectsValue = true }
            }
        }
        return true
    }

    /// The one command the launchers of `command` start, or `command`.
    private static func startedAlone(_ command: String) -> String {
        let commands = commandsStarted(by: command, through: startsOnly) ?? []
        return commands.count == 1 ? commands[0] : command
    }

    private static let plainPushLongs: Set<String> = [
        "set-upstream", "tags", "follow-tags", "no-follow-tags", "quiet", "verbose", "no-verify", "verify",
        "atomic", "no-atomic", "progress", "no-progress", "ipv4", "ipv6", "repo", "push-option",
        "signed", "no-signed", "dry-run", "porcelain", "thin", "no-thin",
    ]

    private static func isWriteRule(_ ruleID: RuleID) -> Bool {
        BuiltinRule(ruleID) == .outOfRepoWrite || BuiltinRule(ruleID) == .unresolvedPath
    }

    private static let directoryVerbs: Set<String> = ["cd", "pushd", "popd"]

    /// Whether `segment` may move the shell: any word is a directory verb
    /// (`cd ~`, `command cd ~`, `time pushd x`), or its head is one the
    /// shell expands first (`$(echo cd)`, `c\d`, `[c]d`). Erring wide only
    /// reads more commands in the folder the move leaves. Plain `NAME=value`
    /// words alone run no command in this shell, whatever the value: a
    /// `$(…)` in it runs in a subshell (`T=$(mktemp -d)`), and the commands
    /// inside are segments of their own.
    static func changesDirectory(_ segment: String) -> Bool {
        let words = ShellPipeline.tokenize(segment)
        if words.contains(where: { directoryVerbs.contains($0.lexeme) }) { return true }
        if words.isEmpty == false, words.allSatisfy(isPlainAssignment) { return false }
        guard let head = segment.split(whereSeparator: { $0 == " " || $0 == "\t" }).first else { return false }
        return head.contains(where: { "$`\\*?[{'\"".contains($0) })
    }

    /// An unquoted `NAME=value` word.
    private static func isPlainAssignment(_ word: ShellPipeline.Token) -> Bool {
        guard word.wasQuoted == false, let equals = word.lexeme.firstIndex(of: "=") else { return false }
        let name = word.lexeme[..<equals]
        guard let first = name.first, first == "_" || (first.isASCII && first.isLetter) else { return false }
        return name.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
    }

    /// A target rv can name for sure: an absolute path from no variable,
    /// substitution or glob, resolved at least lexically.
    private static func isSpelledOut(_ target: FilesystemTarget) -> Bool {
        target.resolution != .uncertain && target.canonical.hasPrefix("/")
            && target.apparent.contains(where: { "$`*?[".contains($0) }) == false
    }

    /// The rule alone is one lean can cut (its targets still decide).
    static func isCuttableRule(_ ruleID: RuleID) -> Bool {
        if ruleID.pack == .systemDisk { return benignDiskRules.contains(ruleID) }
        if inRepoCleanupRules.contains(ruleID) || copyFirstRules.contains(ruleID)
            || movesWithinHomeRules.contains(ruleID) || userTemporaryDeleteRules.contains(ruleID)
            || ruleID == homeRedirectRule { return true }
        return BuiltinRule(ruleID) == .remoteBranchMutation || isWriteRule(ruleID)
    }

    /// A create, overwrite, mode change or move: nothing is thrown away
    /// outside the repository. A delete there stops.
    static func writesWithoutDeleting(_ action: FilesystemAction) -> Bool {
        switch action {
        case .delete, .read:
            return false
        case .move where action.targets.contains(where: movesThroughShellText):
            // `mv f 'a;b' "$T"`: the pack's `mv-dynamic-path` reads the
            // view, where a quoted `;`, `|` or line break ends the
            // command before `$T`. The quote-aware parse still sees it.
            return false
        case .create, .overwrite, .chmod, .move:
            return action.targets.allSatisfy {
                $0.protectedMatch == nil && isGitPath($0) == false && namesStartupPlace($0.canonical) == false
            }
        }
    }

    /// A move operand the shell expands or unescapes (`$T`, `` `x` ``,
    /// `a\b`): what `mv-dynamic-path` stops when it can see it.
    private static func movesThroughShellText(_ target: FilesystemTarget) -> Bool {
        target.apparent.contains(where: { "$`\\".contains($0) })
    }

    /// Sources at least two levels below `home`, the destination strictly
    /// below it and outside the temp folders; every path spelled out,
    /// unprotected and not `.git`. No source is or holds the folder the
    /// command runs in or its repository (`mv ~/code/proj ~/x` from inside
    /// it), and the destination is no shell startup file, LaunchAgent,
    /// `~/.local/bin`, `~/.claude` or Claude's app folder, nor a folder
    /// above one (`movedIntoStartup`): those keep their stop.
    static func movesWithinHome(
        sources: [FilesystemTarget], destination: FilesystemTarget, home: HomePath, cwd: WorkingDirectory?
    ) -> Bool {
        guard let cwd else { return false }
        let base = LexicalPath.normalized(home.rawValue)
        func depth(_ target: FilesystemTarget) -> Int? {
            guard isSpelledOut(target), target.protectedMatch == nil, isGitPath(target) == false else { return nil }
            let path = LexicalPath.normalized(target.canonical)
            guard path.hasPrefix(base + "/"), path.count > base.count + 1 else { return nil }
            return path.dropFirst(base.count + 1).split(separator: "/").count
        }
        guard sources.isEmpty == false, sources.allSatisfy({ (depth($0) ?? 0) >= 2 }),
              depth(destination) != nil,
              isBelowTemporaryRoot(LexicalPath.normalized(destination.canonical)) == false
                || isBelowTemporaryRoot(base)
        else { return false }
        // The folder it runs in and its repository, as written and on disk.
        let here = LexicalPath.normalized(cwd.rawValue)
        var kept = [here]
        if let real = resolveExistingDirectory(here) { kept.append(LexicalPath.normalized(real)) }
        if let root = FilesystemLiveProbe.discoverRepositoryRoot(from: here) {
            kept.append(LexicalPath.normalized(root.rawValue))
        }
        for source in sources {
            for path in [source.canonical, source.apparent].map(LexicalPath.normalized) where path.hasPrefix("/") {
                if kept.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) { return false }
            }
        }
        return movedIntoStartup(destination, home: base) == false
    }

    /// Whether `destination` is, is inside or is a folder above a shell
    /// startup file, `~/Library/LaunchAgents`, `~/.local/bin`, `~/.claude`
    /// or `~/Library/Application Support/Claude`. Compared without case
    /// (macOS folders ignore it).
    private static func movedIntoStartup(_ destination: FilesystemTarget, home: String) -> Bool {
        let files = [".zshrc", ".bashrc", ".bash_profile", ".profile", ".zprofile", ".zshenv", ".config/fish/config.fish",
                     ".bash_login", ".zlogin", ".zlogout", ".bash_logout"]
        let folders = ["Library/LaunchAgents", ".local/bin", ".claude", "Library/Application Support/Claude"]
        let guarded = (files + folders).map { (home + "/" + $0).lowercased() }
        let insideGuarded = folders.map { (home + "/" + $0).lowercased() }
        guard destination.canonical.hasPrefix("/") else { return true }
        var spellings = [destination.canonical]
        if destination.apparent.hasPrefix("/") { spellings.append(destination.apparent) }
        if destination.apparent.hasPrefix("~/") { spellings.append(home + destination.apparent.dropFirst()) }
        return spellings.contains { spelled in
            let path = LexicalPath.normalized(spelled).lowercased()
            return guarded.contains { $0 == path || $0.hasPrefix(path + "/") }
                || insideGuarded.contains { path.hasPrefix($0 + "/") }
        }
    }

    /// A read of unprotected targets that are not `.git`.
    static func readsOnly(_ action: FilesystemAction) -> Bool {
        guard case .read(let targets) = action, targets.isEmpty == false else { return false }
        return targets.allSatisfy { $0.protectedMatch == nil && isGitPath($0) == false }
    }

    /// Every target is resolved, inside the repository, strictly below the
    /// working directory, not `.git` or inside it, and not a git repository
    /// of its own (a nested clone: a `<target>/.git` directory).
    private static func cleansInsideRepository(_ action: FilesystemAction, cwd: WorkingDirectory?) -> Bool {
        guard let cwd else { return false }
        let targets = action.targets
        guard targets.isEmpty == false else { return false }
        let base = cwd.rawValue.hasSuffix("/") ? String(cwd.rawValue.dropLast()) : cwd.rawValue
        return targets.allSatisfy { target in
            guard target.scope == .insideRepository, target.protectedMatch == nil,
                  target.resolution != .uncertain, isGitPath(target) == false
            else { return false }
            let path = LexicalPath.normalized(target.canonical)
            return path.hasPrefix(base + "/") && path.count > base.count + 1
                && holdsGitDirectory(path) == false
        }
    }

    /// A delete whose every target is spelled out, resolved, reached
    /// through no symlink but the system's own `/tmp` → `/private/tmp`,
    /// unprotected, strictly below a system temp folder
    /// (`/tmp/x`, never `/tmp`), not the working directory or a folder
    /// holding it, and not a git repository (`<target>/.git`): a project
    /// that happens to live in `/tmp` keeps its stop.
    /// `base`: the folder a relative target is written against (after a
    /// `cd`, `TempCleanup`); without it a relative spelling never counts.
    static func cleansTemporary(_ action: FilesystemAction, cwd: WorkingDirectory?, base: String? = nil) -> Bool {
        guard case .delete = action, action.targets.isEmpty == false else { return false }
        let here = cwd.map { LexicalPath.normalized($0.rawValue) }
        return action.targets.allSatisfy { target in
            guard isSpelledOut(target), target.protectedMatch == nil, isGitPath(target) == false
            else { return false }
            let path = LexicalPath.normalized(target.canonical)
            let written = target.apparent.hasPrefix("/") ? target.apparent : (base ?? "") + "/" + target.apparent
            let apparent = LexicalPath.normalized(written)
            guard isBelowTemporaryRoot(path), isBelowTemporaryRoot(apparent) else { return false }
            // The only symlink allowed is macOS's own `/tmp` → `/private/tmp`
            // (and `/var` → `/private/var`): nothing inside the temp folder.
            if target.followedSymlink, path != apparent, path != "/private" + apparent { return false }
            if let here, here == path || here.hasPrefix(path + "/") { return false }
            return FileManager.default.fileExists(atPath: path + "/.git") == false
        }
    }

    /// `<path>/.git` is a directory: a repository with its own history.
    /// A `.git` file (a worktree, an absorbed submodule) keeps its history
    /// in the parent repository, so deleting it is still cleanup.
    private static func holdsGitDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        // unsafe: `&` passes pointers to locals (`isDirectory`) that outlive the call.
        return unsafe FileManager.default.fileExists(atPath: path + "/.git", isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private static let temporaryRoots = ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp"]

    /// `/tmp/x`, `/var/tmp/x/y`, `/private/var/folders/ab/cdef/T/x`; not the
    /// roots themselves.
    static func isBelowTemporaryRoot(_ path: String) -> Bool {
        if temporaryRoots.contains(where: { path.hasPrefix($0 + "/") && path.count > $0.count + 1 }) {
            return true
        }
        return isBelowUserTemporaryRoot(path)
    }

    /// Below macOS's per-user temp, either spelling:
    /// `/var/folders/<a>/<b>/T/<name>`, `/private/var/folders/…/T/<name>`.
    static func isBelowUserTemporaryRoot(_ path: String) -> Bool {
        guard let parts = userTemporaryParts(path) else { return false }
        return parts.count >= 6
    }

    /// A system temp root itself, as a normalized path spells it (compared
    /// without case): `/tmp`, `/private/tmp`, `/var/tmp`,
    /// `/private/var/tmp`, macOS's per-user `/var/folders/<a>/<b>/T` (either
    /// spelling), and this process's own temp folder (`$TMPDIR`).
    static func isTemporaryRoot(_ path: String) -> Bool {
        let lowered = path.lowercased()
        if temporaryRoots.contains(lowered) { return true }
        if let parts = userTemporaryParts(path), parts.count == 5 { return true }
        let own = LexicalPath.normalized(FileManager.default.temporaryDirectory.path)
        return own != "/" && own.lowercased() == lowered
    }

    /// `path`'s parts, without a leading `private`, when it is at or below
    /// a per-user temp root (`var/folders/<a>/<b>/T`) whose two middle
    /// names are spelled out.
    private static func userTemporaryParts(_ path: String) -> [String]? {
        var parts = path.split(separator: "/").map(String.init)
        if parts.first?.lowercased() == "private" { parts.removeFirst() }
        guard parts.count >= 5, parts[0].lowercased() == "var", parts[1].lowercased() == "folders",
              parts[4].lowercased() == "t",
              parts[2...3].allSatisfy({ $0.contains(where: { "$`*?[]{}".contains($0) }) == false })
        else { return nil }
        return parts
    }

    private static func isGitPath(_ target: FilesystemTarget) -> Bool {
        [target.canonical, target.apparent].contains { path in
            path.split(separator: "/").contains { $0.lowercased() == ".git" }
        }
    }
}

/// `/a/./b/../c/` → `/a/c`, lexically.
enum LexicalPath {
    static func normalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            switch part {
            case ".": continue
            case "..": if parts.isEmpty == false { parts.removeLast() }
            default: parts.append(part)
            }
        }
        return "/" + parts.joined(separator: "/")
    }
}
