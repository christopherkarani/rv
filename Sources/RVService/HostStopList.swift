import Foundation
import RVDomain
import RVEngine
import RVPolicy
import RVUndo

/// The host's stop list (`guard.stops: lean`, the default): which verdicts
/// stop a command. Chris, 21 Dec 2026 ("Packs are the stop list"): on the
/// host a command stops only when a stop-list rule matches it; everything
/// else runs and is logged as a would-stop. The engine still reports what
/// it could not read honestly (`unwrap-limited`, `unresolvedInvocation`,
/// ...); this is where the service decides.
///
/// On the list:
/// - every enabled pack rule and the always-on catalogs (secrets, the MCP
///   host-config guard, the commit check, agents launched with their safety
///   off), minus the lean cuts (`LeanStops`);
/// - the reader rules that name a real harm (`working-tree-discard`,
///   `protected-path-mutation`, `remote-branch-mutation`), and
///   `out-of-repo-write` / `unresolved-path` only onto a kept place
///   (`isKeptPlace`: `/`, home or a folder above it or the repository,
///   home's dotfiles and dot-folders, LaunchAgents, system folders, disks),
///   or a delete or move of a system temp root or every entry in one
///   (`/tmp/*`, macOS's `/var/folders/<a>/<b>/T`), or a recursive delete of
///   anything in home outside the repository (`rm -r ~/Documents`; Chris,
///   24 Dec 2026): the packs stop only its `-f` spelling;
/// - a disk wipe or root delete (`ObserveCatastrophe`);
/// - a plain, readable `rv` command that weakens rv (`weakensPlainly`), and
///   stopping rvd by hand (`RVDStopGuard`) in a command that runs;
/// - a download piped into a shell (`DownloadPipeStop`, launch item 5);
/// - a program that names a key or login, read or not
///   (`ProgramSecretRead`, `core.secrets:program-reads-secret`; Chris,
///   21 Dec 2026).
///
/// - a spent budget or an oversize command (`budgetExhausted`,
///   `commandTooLarge`): padding a command until rv gives up must not run
///   it (review of build 29).
///
/// Off it: what rv cannot read (`cantRead`, package scripts it cannot see
/// included: Chris, 22 Dec 2026), a search through folders too big to
/// look through for secret files in time (`secretSearchUnfinished`; Chris,
/// 24 Dec 2026: a secret file rv does find still stops it), an `rv` command it cannot read
/// plainly (rvd asks the owner for those itself), and writes anywhere else.
/// A command made of parts stops when any part rv can read is on the list.
enum HostStopList {
    /// How a lean command goes.
    enum Ruling {
        /// It stops on this verdict: the whole command's, or that of the
        /// part on the list.
        case stops(EvaluationResult)
        /// It runs, logged as a would-stop, once these copies are tried.
        case runs(copies: [CopyFirst])
    }

    /// Where the command runs, and how to read one part of it on its own
    /// (`GatedEvaluate.segmentVerdict`).
    struct Reader {
        let cwd: WorkingDirectory?
        let home: HomeDirectory?
        let segmentVerdict: ((ShellCommand) -> EvaluationResult)?
        /// The whole command as the agent wrote it: an `rv` head counts as
        /// plain only when it stands unquoted there (`weakensPlainly`).
        var command: String?
        /// The agent can type into a program it started
        /// (`HookHost.typesIntoPrograms`): a shell left waiting stops.
        var typesIntoPrograms = false
        var rvdPIDs: () -> Set<Int32>? = runningRVDaemonPIDs
    }

    /// The ruling for `result`, the verdict for `command`.
    static func ruling(_ result: EvaluationResult, command: ShellCommand, reader: Reader) -> Ruling {
        let ruling = listRuling(result, command: command, reader: reader)
        guard case .runs = ruling, let hidden = hiddenStop(result, command: command, reader: reader) else { return ruling }
        return .stops(hidden)
    }

    /// The stop another verdict hid. rv looks for a write onto its own
    /// wiring, an agent started without rv and a shell left waiting only in
    /// a command nothing else stopped, so a stop the list lets run
    /// (`mkdir -p /tmp/x && …`) is asked about them here. An allow already
    /// was.
    private static func hiddenStop(
        _ result: EvaluationResult, command: ShellCommand, reader: Reader
    ) -> EvaluationResult? {
        guard result.decision != .allow else { return nil }
        for text in [command] + (result.judgedText.map { [$0] } ?? []) {
            let deny: Deny
            if WiringWrites.mayHappen(
                by: text, in: FilesystemLiveProbe.wiringContext(for: text, cwd: reader.cwd, homeDirectory: reader.home)) {
                deny = Deny(ruleID: RVWiringPaths.ruleID, reason: RVWiringPaths.reason)
            } else if let launch = NestedAgentLaunch.ask(text, cwd: reader.cwd, home: reader.home) {
                deny = launch
            } else if reader.typesIntoPrograms, WaitingShell.isOpened(by: text) {
                deny = WaitingShellStop.deny
            } else {
                continue
            }
            return EvaluationResult(
                outcome: .deny(deny, matched: nil), matchingView: result.matchingView, analysis: result.analysis)
        }
        return nil
    }

    private static func listRuling(_ result: EvaluationResult, command: ShellCommand, reader: Reader) -> Ruling {
        if let stop = stopsRV(result, command: command.rawValue, reader: reader) { return .stops(stop) }
        // A download run as code stops whatever the engine read it as: an
        // allow (`curl … | sudo sh`) too (launch item 5, `DownloadPipeStop`),
        // and in a `$( )` body bash runs first (`judgedText`).
        let body = result.judgedText?.rawValue
        if DownloadPipeStop.matches(command.rawValue) || body.map(DownloadPipeStop.matches) == true {
            return .stops(downloadStop(result))
        }
        // A program that names a key or login stops as `cat` of it does,
        // whatever the engine read it as (`ProgramSecretRead`).
        if let stop = programSecretStop(result, command: command) { return .stops(stop) }
        // A program that names only rv's logs runs: its shell parts decide.
        if let shell = programLogsShellVerdict(result, command: command, reader: reader) {
            return ruling(shell.verdict, command: shell.command, reader: reader)
        }
        switch result.decision {
        // The unfinished search was an allow until rv looked at the disk.
        case .allow, .indeterminate(.secretSearchUnfinished): return .runs(copies: [])
        case .deny, .indeterminate: break
        }
        if case .deny = result.decision, let copies = LeanStops.demotion(
            result, command: command, cwd: reader.cwd, home: reader.home, segmentVerdict: reader.segmentVerdict)
        {
            return .runs(copies: copies)
        }
        // A compound command whose first stop is one lean can cut (`rm -rf
        // build && node -e …`): its parts decide.
        let wholeStops = stops(result, part: command.rawValue, reader: reader)
        if wholeStops, compoundCut(result) == false { return .stops(result) }
        return partsRuling(result, command: command, reader: reader, wholeStops: wholeStops)
    }

    /// Whether `verdict`, the verdict for `part` (a whole command or one
    /// part of it) read alone, is on the list.
    static func stops(_ verdict: EvaluationResult, part: String, reader: Reader) -> Bool {
        // A download piped into a shell is read as a program rv cannot
        // read; it stays a stop (launch item 5, `DownloadPipeStop`).
        if cantRead(verdict), DownloadPipeStop.matches(part) { return true }
        switch verdict.decision {
        case .allow:
            return false
        case .indeterminate(let reason):
            switch reason {
            case .selfProtection:
                // A plain rv command, or rv's words fed to a shell reading
                // stdin (`echo rv auth github logout | sh`) or handed to a
                // shell runner (`ssh localhost rv auth github logout`), stop.
                return weakensPlainly(part, writtenIn: reader.command ?? part)
                    || SelfProtectionGuard.feedsShell(ShellCommand(rawValue: part))
            // Package scripts rv cannot see (`npm init -y && npm install x`:
            // the install reads a manifest the init writes) run and are
            // logged; Chris, 22 Dec 2026 ("Run it and log it"). A readable
            // script on the list, or any other part on it, still stops.
            case .unresolvedInvocation, .inlineProgramNeedsJudge, .observeUnanalyzable, .packageScriptUnresolved,
                 .secretSearchUnfinished:
                return false
            // A spent budget or an oversize command stops: otherwise padding
            // a command until rv gives up reading it runs whatever it hides
            // (review of build 29).
            case .corePacksUnavailable, .budgetExhausted, .commandTooLarge:
                return true
            }
        case .deny(let deny):
            if ObserveCatastrophe.isCatastrophic(verdict, command: part, home: reader.home) { return true }
            switch BuiltinRule(deny.ruleID) {
            case .unwrapLimited?:
                return false
            default:
                return LeanStops.isCut(verdict, command: part, cwd: reader.cwd, home: reader.home) == false
            }
        }
    }

    /// The verdicts rv gives a command it cannot read through. Each runs
    /// unless a part rv can read is on the list.
    static func cantRead(_ verdict: EvaluationResult) -> Bool {
        switch verdict.decision {
        case .allow:
            return false
        case .indeterminate(let reason):
            return [.unresolvedInvocation, .inlineProgramNeedsJudge, .packageScriptUnresolved].contains(reason)
        case .deny(let deny):
            return [BuiltinRule.unwrapLimited, .unresolvedPath].contains { $0.ruleID == deny.ruleID }
        }
    }

    /// The stop for a download run as code: the engine's own verdict when
    /// it stops, else the stop for a program rv cannot read through.
    private static func downloadStop(_ result: EvaluationResult) -> EvaluationResult {
        guard case .allow = result.decision else { return result }
        return EvaluationResult(
            outcome: .deny(ActionPolicyEngine.Builtin.unwrapLimited, matched: nil), matchingView: result.matchingView)
    }

    /// The stop for a program that names a key or login
    /// (`core.secrets:program-reads-secret`), or nil. A secret-file stop
    /// the engine already names, or rv's own protection, stays its own; a
    /// spent budget or an oversize command stops as itself, unscanned.
    private static func programSecretStop(_ result: EvaluationResult, command: ShellCommand) -> EvaluationResult? {
        let unread = cantRead(result)
        let named = ProgramSecretRead.verdict(matchingView: result.matchingView)
        let stop: EvaluationResult
        switch result.decision {
        case .indeterminate(.budgetExhausted), .indeterminate(.commandTooLarge):
            return nil
        case .deny(let deny) where unread == false && deny.ruleID.pack == .coreSecrets:
            stop = result
        case .indeterminate(.selfProtection):
            stop = result
        case .allow, .deny,
             .indeterminate(.corePacksUnavailable), .indeterminate(.inlineProgramNeedsJudge),
             .indeterminate(.packageScriptUnresolved), .indeterminate(.unresolvedInvocation),
             .indeterminate(.observeUnanalyzable), .indeterminate(.secretSearchUnfinished):
            stop = named
        }
        return ProgramSecretRead.reads(command, unread: unread) ? stop : nil
    }

    // MARK: Programs that read rv's logs

    private static let rvConfigRule = RuleID(pack: .coreSecrets, pattern: "home-rv-config")

    /// The verdict for `command`'s shell parts alone, when its stop is rv's
    /// config folder named only inside the programs interpreters read from
    /// quoted heredocs (`python3 - <<'E'` … `open('~/.config/rv/decisions/
    /// 2026-12-21.jsonl')`), and those programs name nothing but rv's logs
    /// (`ProgramSecretRead.names`). Chris, 22 Dec 2026 ("Run them"): such a
    /// program runs on the lean route, though rv cannot prove it only
    /// reads; `config.json`, `mcp.json`, a file holding a key, the folder
    /// itself, a name built at run time or `..` still stop. Nil when the
    /// shell parts alone still hit a secret (`echo x >
    /// ~/.config/rv/decisions/x.jsonl` in the same command), or rv cannot
    /// follow the heredocs.
    private static func programLogsShellVerdict(
        _ result: EvaluationResult, command: ShellCommand, reader: Reader
    ) -> (verdict: EvaluationResult, command: ShellCommand)? {
        guard case .deny(let deny) = result.decision, deny.ruleID == rvConfigRule,
              let read = reader.segmentVerdict,
              let split = DataHeredocs.interpreterPrograms(command.rawValue), split.programs.isEmpty == false,
              split.programs.allSatisfy({ ProgramSecretRead.names($0) == false }),
              // The shell around the programs holds no carrier (`| xargs
              // cat`, `$_`, `RVFolderReadGate.carrier(in:)`); its reads are
              // then judged with the relaxation the engine gives them.
              RVFolderReadGate.carrier(in: split.shell) == false
        else { return nil }
        let shell = ShellCommand(rawValue: split.shell)
        let verdict = read(shell)
        if case .deny(let again) = verdict.decision, again.ruleID.pack == .coreSecrets { return nil }
        return (verdict, shell)
    }

    // MARK: Parts

    /// Every part of `command` rv can read, each on its own: the first on
    /// the list stops it; otherwise it runs, after a copy of each named file
    /// a checkout in it overwrites. After a `cd` a part read alone is read
    /// in the wrong folder, so no in-repository cleanup is cut there, and
    /// every write the command makes is placed where the `cd` leaves it
    /// (`writesKeptPlace(command:)`).
    ///
    /// `wholeStops`: the whole verdict is a stop lean cuts on its targets
    /// (`compoundCut`); a part must carry its rule and be cut, or the whole
    /// command stops on that verdict.
    private static func partsRuling(
        _ result: EvaluationResult, command: ShellCommand, reader: Reader, wholeStops: Bool = false
    ) -> Ruling {
        guard let read = reader.segmentVerdict else { return .stops(result) }
        let masked = ShellCommand(rawValue: LeanStops.segmentsView(command.rawValue))
        // Bounded by the hook's deadline: past it nobody reads the reply,
        // and a spent budget is a stop.
        guard let segments = ObserveFloor.catastropheSegments(masked, inTime: { HookCutoff.passed == false }) else {
            return .stops(HookCutoff.result)
        }
        let moves = segments.contains(where: LeanStops.changesDirectory)
        // A part's stop is told as the whole's when the whole already stops.
        func stop(_ verdict: EvaluationResult) -> Ruling { .stops(wholeStops ? result : verdict) }
        var wholeRuleRead = wholeStops == false
        var copies: [CopyFirst] = []
        for segment in segments where segment != command.rawValue {
            if HookCutoff.passed { return .stops(HookCutoff.result) }
            let verdict = read(ShellCommand(rawValue: segment))
            guard case .deny(let deny) = verdict.decision else {
                if stops(verdict, part: segment, reader: reader) { return stop(verdict) }
                continue
            }
            if case .deny(let whole) = result.decision, whole.ruleID == deny.ruleID { wholeRuleRead = true }
            if moves == false, let cwd = reader.cwd, let target = LeanStops.copyFirstTarget(verdict, segment: segment) {
                copies.append(CopyFirst(cwd: cwd.rawValue, target: target))
                continue
            }
            if moves, LeanStops.inRepoCleanupRules.contains(deny.ruleID) { return stop(verdict) }
            if stops(verdict, part: segment, reader: reader) { return stop(verdict) }
            if deny.ruleID == LeanStops.homeRedirectRule, moves == false,
               let kept = LeanStops.homeRedirectCut(segment, cwd: reader.cwd, home: reader.home, verdict: nil)
            {
                copies += kept
            }
        }
        guard wholeRuleRead, writesKeptPlace(command: masked, reader: reader) == false else { return .stops(result) }
        var unique: [CopyFirst] = []
        for copy in copies where unique.contains(copy) == false { unique.append(copy) }
        return .runs(copies: unique)
    }

    /// A compound command (no whole analysis) whose deny is a rule lean
    /// cuts on its targets: the verdict names only its first stop.
    private static func compoundCut(_ result: EvaluationResult) -> Bool {
        guard case .deny(let deny) = result.decision, result.analysis == .unknown else { return false }
        return LeanStops.isCuttableRule(deny.ruleID)
    }

    // MARK: rv's own

    /// The stop for a command that stops rvd by hand, or for a non-allow
    /// one that writes rv's install; nil otherwise.
    private static func stopsRV(_ result: EvaluationResult, command: String, reader: Reader) -> EvaluationResult? {
        let cause = ObserveFloor.stopsRVOnHost(
            ShellCommand(rawValue: command), home: reader.home, cwd: reader.cwd,
            installs: result.decision != .allow, rvdPIDs: reader.rvdPIDs)
        return cause.map { floored(result, $0) }
    }

    private static func floored(_ result: EvaluationResult, _ cause: StopCause) -> EvaluationResult {
        guard result.decision == .allow else { return result }
        return EvaluationResult(outcome: .indeterminate(.selfProtection), matchingView: result.matchingView)
            .causedBy(cause)
    }

    /// A plain `rv` command in `text` (`command` or a part of it) that
    /// weakens rv: its head spelled out and unquoted in `command` (`rv`,
    /// `~/.local/bin/rv`, no variable, quote or glob), read by the launcher
    /// parser, and weakening by `SelfProtectionGuard`'s list.
    /// `$'rv' uninstall`, `bash -c 'rv uninstall'` and `$B/rv doctor` are
    /// not plain: rvd asks the owner for those itself.
    static func weakensPlainly(_ text: String, writtenIn command: String) -> Bool {
        // A head the shell must unquote or expand first (`$'rv'`, `"rv"`,
        // a payload in `bash -c '…'`) is no plain word of the command.
        let plainWords = unquotedWords(selfProtectionLaunchView(command))
        for argv in launchedCommandsAsWritten(selfProtectionLaunchView(text)) {
            guard let head = argv.first, isPlainRV(head), plainWords.contains(head) else { continue }
            let words = ["rv"] + argv.dropFirst().map(shellWord)
            if SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: words.joined(separator: " "))) { return true }
        }
        return false
    }

    /// The words of `text` that stand outside every quote (`'…'`, `"…"`,
    /// `$'…'`), split at blanks and shell punctuation: `$(rv x)` and a
    /// heredoc body a shell reads hold `rv`; `'rv x'` and `$'rv'` do not.
    static func unquotedWords(_ text: String) -> Set<String> {
        var words: Set<String> = []
        var word = ""
        var quote: Character?
        var escaped = false
        var quotedWord = false
        func end() {
            if word.isEmpty == false, quotedWord == false { words.insert(word) }
            word = ""
            quotedWord = false
        }
        for char in text {
            if escaped {
                escaped = false
                // A line continuation joins its lines; it quotes nothing.
                if quote == nil, char.isNewline == false { quotedWord = true }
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
                quotedWord = true
                continue
            }
            if char.isWhitespace || ";&|()<>`".contains(char) {
                end()
                continue
            }
            if char == "$", word.isEmpty { continue }
            word.append(char)
        }
        end()
        return words
    }

    private static func isPlainRV(_ head: String) -> Bool {
        guard head.contains(where: { "$`'\"\\*?[]{}".contains($0) }) == false else { return false }
        let name = head.split(separator: "/").last.map(String.init) ?? head
        return name == "rv" || name == "rv-cli"
    }

    private static func shellWord(_ word: String) -> String {
        guard word.isEmpty || word.contains(where: { " \t\n'\";|&()<>`\\$*?[]{}~#".contains($0) }) else { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: Kept places

    /// Whether the write or delete `verdict` reads for `part` lands on a
    /// kept place. A target rv cannot place (`$X`, a glob) is text it
    /// cannot read: it runs.
    static func writesKeptPlace(_ verdict: EvaluationResult, part: String, reader: Reader) -> Bool {
        if let action = verdict.analysis.filesystemAction { return landsKeptPlace(action, reader: reader) }
        return writesKeptPlace(command: ShellCommand(rawValue: part), reader: reader)
    }

    /// Every write, delete or move in `command`, placed where each `cd`
    /// before it leaves it, onto a kept place.
    static func writesKeptPlace(command: ShellCommand, reader: Reader) -> Bool {
        guard let cwd = reader.cwd else { return false }
        let context = FilesystemAnalysisContext(
            workingDirectory: cwd,
            repositoryRoot: FilesystemLiveProbe.discoverRepositoryRoot(from: cwd.rawValue),
            homeDirectory: reader.home)
        return directoryTrackedFilesystemActions(command, context: context)
            .contains { landsKeptPlace($0, reader: reader) }
    }

    /// Whether `action` writes, deletes or moves a kept place, or removes a
    /// system temp root or every entry in one (`/tmp`, `/tmp/*`, macOS's
    /// `/var/folders/<a>/<b>/T/`): every scratch file on the machine. A copy
    /// or write into a temp root (`cp f /tmp/`) lands below it and runs.
    private static func landsKeptPlace(_ action: FilesystemAction, reader: Reader) -> Bool {
        if changed(action).contains(where: { isKeptPlace($0, reader: reader) }) { return true }
        if deletesHomeFolder(action, reader: reader) { return true }
        return removed(action).contains { removesTemporaryRoot($0) }
    }

    /// `rm -r` of something in home and outside the working directory's
    /// repository. `rv undo` keeps no copy out there, and the packs read
    /// the same delete with `-f` themselves. A forced one that no pack rule
    /// names (`rsync --delete`) is not this.
    private static func deletesHomeFolder(_ action: FilesystemAction, reader: Reader) -> Bool {
        guard case .delete(let targets, recursive: true, force: false) = action, let home = reader.home else { return false }
        let homes = withRealPath(home.rawValue)
        let repository = reader.cwd
            .flatMap { FilesystemLiveProbe.discoverRepositoryRoot(from: $0.rawValue) }
            .map { withRealPath($0.rawValue) } ?? []
        return targets.contains { target in
            landings(target, home: home).contains { path in
                homes.contains { path.hasPrefix($0 + "/") } && repository.contains { path.hasPrefix($0 + "/") } == false
            }
        }
    }

    /// `path`, and where it really is when a folder above it is a symlink.
    private static func withRealPath(_ path: String) -> [String] {
        let lexical = LexicalPath.normalized(path)
        return [lexical] + (UndoKeeper.realPath(lexical).map { [LexicalPath.normalized($0)] } ?? [])
    }

    private static func removed(_ action: FilesystemAction) -> [FilesystemTarget] {
        switch action {
        case .delete: action.targets
        case .move(let sources, _): sources
        case .read, .overwrite, .create, .chmod: []
        }
    }

    /// `target` is a system temp root (`LeanStops.isTemporaryRoot`), as
    /// written or where it lands, or a glob of its entries
    /// (`globsTemporaryRoot`).
    private static func removesTemporaryRoot(_ target: FilesystemTarget) -> Bool {
        let spellings = [target.canonical, target.apparent].filter { $0.hasPrefix("/") }
        if spellings.contains(where: globsTemporaryRoot) { return true }
        let placed = spellings.map(LexicalPath.normalized)
        return (placed + placed.compactMap(followed)).contains(where: LeanStops.isTemporaryRoot)
    }

    private static func changed(_ action: FilesystemAction) -> [FilesystemTarget] {
        switch action {
        case .read: []
        case .move(let sources, let destination): sources + [destination]
        case .delete, .overwrite, .create, .chmod: action.targets
        }
    }

    private static func isKeptPlace(_ target: FilesystemTarget, reader: Reader) -> Bool {
        // A path the reader itself names protected (rv's files, secrets, `.git`).
        if target.protectedMatch != nil { return true }
        // `$H/.zshrc`, `$(cmd)/.ssh/rc`: rv cannot place the prefix, but the
        // tail names a home settings or startup place (review of build 29).
        if dynamicTailNamesHomePlace(target.apparent) { return true }
        // A file with another name (a hard link) may be a repository's file
        // or a kept one: rv cannot tell where else the write lands.
        return landings(target, home: reader.home).contains {
            isKeptPlace($0, home: reader.home, cwd: reader.cwd) || hasOtherNames($0)
        }
    }

    /// Where `target` lands, as written and through a symlink on the way
    /// (`dir/home` → `~`); empty when rv cannot place it.
    private static func landings(_ target: FilesystemTarget, home: HomeDirectory?) -> [String] {
        var spellings = [target.canonical]
        if let home, target.apparent == "~" || target.apparent.hasPrefix("~/") {
            spellings.append(home.rawValue + target.apparent.dropFirst())
        } else if target.apparent.hasPrefix("/") {
            spellings.append(target.apparent)
        }
        let placed = spellings.filter { $0.hasPrefix("/") && $0.contains(where: { "$`*?[".contains($0) }) == false }
        return placed.map(LexicalPath.normalized) + placed.compactMap(followed)
    }

    /// Whether `path` is a glob in its last name only, directly in a system
    /// temp root (`/tmp/*`, `/private/tmp/.*`, `/var/folders/ab/cd/T/*`).
    private static func globsTemporaryRoot(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let last = PathText.lastComponent(path)
        let parent = PathText.deletingLastComponent(path)
        guard last.contains(where: { "*?[".contains($0) }),
              parent.contains(where: { "$`*?[{".contains($0) }) == false
        else { return false }
        return LeanStops.isTemporaryRoot(LexicalPath.normalized(parent))
    }

    /// Home settings, keys and startup places, as a path below home spells
    /// them (compared without case): a write whose prefix rv cannot place
    /// (`$H`, `$(…)`, a glob) and whose tail names one of these stops
    /// (`dynamicTailNamesHomePlace`).
    static let homePlaceTails = [
        ".zshrc", ".zshenv", ".zprofile", ".zlogin", ".zlogout", ".bashrc", ".bash_profile", ".bash_login",
        ".bash_logout", ".profile", ".inputrc", ".gitconfig", ".netrc", ".npmrc", ".pypirc", ".curlrc",
        ".ssh", ".gnupg", ".aws", ".kube", ".docker", ".local/bin", ".config/rv", ".config/fish", ".config/git",
        ".config/gh", ".config/autostart", ".config/systemd", ".config/environment.d", ".claude.json",
        ".claude/settings.json", ".claude/settings.local.json", "Library/LaunchAgents", "Library/LaunchDaemons",
        "Library/Keychains", "Library/Application Support/Claude",
    ].map { $0.lowercased() }

    /// Whether `apparent`, a target as written, starts with text rv cannot
    /// place (a variable, substitution or glob before its last `/`) and the
    /// rest names a home place in `homePlaceTails`, whole or a folder above
    /// what it writes: `$H/.zshrc`, `$X/.ssh/authorized_keys`,
    /// `$(echo ~)/Library/LaunchAgents/x.plist`.
    static func dynamicTailNamesHomePlace(_ apparent: String) -> Bool {
        guard apparent.contains(where: { "$`*?[{".contains($0) }) else { return false }
        // From the last dynamic piece on: only the spelled-out tail is read.
        var tail = Substring(apparent)
        while let dynamic = tail.firstIndex(where: { "$`*?[]{}".contains($0) }) {
            guard let next = tail[dynamic...].firstIndex(of: "/") else { return false }
            tail = tail[next...]
        }
        let lowered = tail.lowercased() + "/"
        return homePlaceTails.contains { lowered.contains("/" + $0 + "/") }
    }

    /// Whether `path` is a regular file with more than one hard link.
    private static func hasOtherNames(_ path: String) -> Bool {
        var info = stat()
        // unsafe: lstat gets the path as a C string that lives for the call; `&` passes a pointer to a local.
        guard unsafe lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        return info.st_nlink > 1
    }

    /// `path` with its deepest existing folder followed through symlinks,
    /// or nil when that changes nothing or cannot be read.
    private static func followed(_ path: String) -> String? {
        let normalized = LexicalPath.normalized(path)
        var parent = PathText.deletingLastComponent(normalized)
        var rest = [PathText.lastComponent(normalized)]
        while parent != "/", FileManager.default.fileExists(atPath: parent) == false {
            rest.insert(PathText.lastComponent(parent), at: 0)
            parent = PathText.deletingLastComponent(parent)
        }
        guard let real = UndoKeeper.realPath(parent) else { return nil }
        let reached = LexicalPath.normalized(real + "/" + rest.joined(separator: "/"))
        return reached == normalized ? nil : reached
    }

    /// System folders a write to stops on the host (as spelled on Linux and
    /// macOS; compared without case).
    static let systemFolders = [
        "/etc", "/usr", "/bin", "/sbin", "/System", "/Library", "/private/etc", "/var/db", "/private/var/db", "/boot",
    ]

    /// Folders below home a write to stops besides the dot-folders:
    /// login items, keychains and Claude's app folder.
    static let homeFolders = ["Library/LaunchAgents", "Library/Keychains", "Library/Application Support/Claude"]

    /// `/`, home or a folder above it, a folder above the working directory
    /// or its repository, a dotfile or dot-folder directly in home (and all
    /// inside: `~/.bashrc`, `~/.ssh/**`, `~/.config/rv/**`, `~/.local/bin`),
    /// `homeFolders`, `systemFolders`, or a disk device.
    static func isKeptPlace(_ path: String, home: HomeDirectory?, cwd: WorkingDirectory?) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let normalized = LexicalPath.normalized(path)
        let lowered = normalized.lowercased()
        if normalized == "/" || ObserveCatastrophe.isDiskDevice(normalized) { return true }
        if systemFolders.map({ $0.lowercased() }).contains(where: { lowered == $0 || lowered.hasPrefix($0 + "/") }) {
            return true
        }
        var anchors: [String] = []
        if let cwd {
            anchors.append(LexicalPath.normalized(cwd.rawValue))
            if let root = FilesystemLiveProbe.discoverRepositoryRoot(from: cwd.rawValue) {
                anchors.append(LexicalPath.normalized(root.rawValue))
            }
        }
        var homes: [String] = []
        if let home {
            homes = withRealPath(home.rawValue)
        }
        let above = (homes + anchors).flatMap { [$0, UndoKeeper.realPath($0) ?? $0] }
        if homes.contains(normalized) || above.contains(where: { $0.hasPrefix(normalized + "/") }) {
            return true
        }
        for base in homes where lowered.hasPrefix(base.lowercased() + "/") {
            let rest = lowered.dropFirst(base.count + 1)
            if rest.hasPrefix(".") { return true }
            if homeFolders.map({ $0.lowercased() }).contains(where: { rest == $0 || rest.hasPrefix($0 + "/") }) {
                return true
            }
        }
        return false
    }
}
