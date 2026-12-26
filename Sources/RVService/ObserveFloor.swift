import Foundation
import RVDomain
import RVEngine
import RVPolicy

/// What observe mode never relaxes: rv's own protection.
///
/// An observe host allows and records what enforcement would deny, but it
/// must not be able to loosen another host or the global guard. So an rv
/// admin command that weakens rv (`SelfProtectionGuard`), a touch of rv's
/// config dir (`core.secrets:home-rv-config`), of rv's Linux secret store
/// (`core.secrets:secret-service`) or of rv's wiring files (`RVWiringPaths`)
/// stays enforced. So does every secret-path rule (`SecretPathCatalog`:
/// `.env`, keys, cloud and host logins): a watched read still hands the
/// agent the value. And so does switching off or silencing the commit
/// check (`SecretsScanGuard`).
///
/// Observe alone also floors stopping or retuning rvd (`RVDStopGuard`) and writing
/// rv's install (`RVInstallPathGuard`): with rvd absent an observe hook
/// allows every later call unchecked. In enforce a stopped rvd fails
/// closed, so those floors would only add false positives there.
///
/// `rule` is the whole interface: given the door, the verdict and the
/// context, it answers "observed" or "enforce with this result".
/// `GatedEvaluate.posture` is the only caller; on `.enforce` it runs the
/// enforce branch with that result. On a shell door the command's texts
/// are built once under one budget (`ObserveTexts`: the command, program
/// text it feeds a shell or interpreter, and their guard readings), and
/// every detector reads every text.
enum ObserveFloor {
    /// Which door is asking.
    enum Door {
        case file(FileToolAction)
        case shell(ShellCommand, store: PolicyStoreInputs)
    }

    /// Where the command runs, and how to read rvd's running pids
    /// (`runningRVDaemonPIDs` in rvd; tests substitute a table). nil from
    /// `rvdPIDs`: the process table could not be read, so a literal-pid
    /// `kill` fails closed. `provesRead` is `ObserveReadProof.proves`;
    /// tests substitute one that counts its calls. `budget` is the CPU
    /// time the shell rule's thread may spend reading the command's texts
    /// (`CheckBudget`), so a starved rvd does not floor an ordinary command;
    /// `wallBackstop` still ends the read (nil: the serving hook call's
    /// deadline, else `wallBackstopFallback` from the rule's start). Past
    /// either the command fails closed as unanalyzable. `cpuNow` and
    /// `wallNow` are the clocks; tests substitute their own.
    struct Context {
        let home: HomeDirectory?
        let cwd: WorkingDirectory?
        let rvdPIDs: () -> Set<Int32>?
        let provesRead: (ShellCommand, SemanticAnalysis) -> Bool
        let budget: Duration
        let wallBackstop: ContinuousClock.Instant?
        let cpuNow: () -> Duration
        let wallNow: () -> ContinuousClock.Instant
        /// The verdict for one segment of a compound command, read on its
        /// own (the gate's pack and semantic evaluation). A pack deny ends
        /// evaluation at its segment, so `git push --force; dd
        /// of=/dev/sda` reports only the push; each segment is read for a
        /// catastrophe too. nil: segments are not read (the file door, and
        /// tests of the rule alone).
        var segmentVerdict: ((ShellCommand) -> EvaluationResult)?
        /// The packs' verdict on a text when the given rules are all they hold,
        /// so no other stop answers first (`ObserveVolumes`). nil: the verdict
        /// the rule was given is the only one there is.
        let rulesVerdict: ((Set<RuleID>, ShellCommand) -> EvaluationResult)?
        /// The owner's `rv pause` is the only reason this call is observed
        /// (`pauseOnly`). A pause never steps the daemon-down fallback
        /// aside, so the unanalyzable floor (which exists because observe
        /// does) has nothing to guard: an allow stays an allow, and a
        /// pause is never stricter than guarding.
        let pauseOnly: Bool
        /// The lean stop list's run of a command rv cannot read through
        /// (`LeanStops.cantCheckCopies`): that rv could not read it is why
        /// it runs after a copy and a clean text scan, so the floors over
        /// what rv cannot read step aside. rvd, rv's install, own
        /// protection, catastrophes and a spent reading budget still hold.
        var runsUnread = false

        init(
            home: HomeDirectory?,
            cwd: WorkingDirectory?,
            now: Date? = nil,
            rvdPIDs: @escaping () -> Set<Int32>? = runningRVDaemonPIDs,
            provesRead: @escaping (ShellCommand, SemanticAnalysis) -> Bool = { ObserveReadProof.proves($0, analysis: $1) },
            budget: Duration = ObserveFloor.lifecycleBudget,
            wallBackstop: ContinuousClock.Instant? = nil,
            cpuNow: @escaping () -> Duration = ThreadCPUClock.now,
            wallNow: @escaping () -> ContinuousClock.Instant = { .now },
            segmentVerdict: ((ShellCommand) -> EvaluationResult)? = nil,
            rulesVerdict: ((Set<RuleID>, ShellCommand) -> EvaluationResult)? = nil
        ) {
            self.home = home
            self.cwd = cwd
            self.rvdPIDs = rvdPIDs
            self.provesRead = provesRead
            self.budget = budget
            self.wallBackstop = wallBackstop
            self.cpuNow = cpuNow
            self.wallNow = wallNow
            self.segmentVerdict = segmentVerdict
            self.rulesVerdict = rulesVerdict
            pauseOnly = now.map { ObserveFloor.pauseOnly(home: home, now: $0) } ?? false
        }
    }

    /// An open `rv pause` over a config that otherwise guards every host.
    static func pauseOnly(home: HomeDirectory?, now: Date) -> Bool {
        guard let home else { return false }
        var config = GuardConfig.read(home: home)
        guard config.activePause(at: now) != nil else { return false }
        config.pause = nil
        return GuardModeResolution.resolveStored(config, host: nil) == .enforce
            && config.hosts.values.allSatisfy { $0 == .block }
    }

    /// CPU time the shell rule may spend reading one command's texts, a
    /// quarter of the hook's 8 s timeout. CPU, not wall: under heavy load
    /// a wall budget ran out while rvd waited for a core, and stopped
    /// ordinary commands as `observe.floor:unanalyzable`.
    static let lifecycleBudget = Duration.seconds(2)

    /// The wall backstop when no hook call is served (`rv test`, rvd's
    /// non-hook doors), or the CPU budget if that is longer: every read
    /// still ends.
    static let wallBackstopFallback = Duration.seconds(6)

    /// The rule's budget, started now.
    static func checkBudget(_ context: Context) -> CheckBudget {
        let now = context.wallNow()
        return CheckBudget(
            cpu: context.budget,
            wallDeadline: context.wallBackstop ?? CheckBudget.wallBackstop(fallback: max(wallBackstopFallback, context.budget), now: now),
            cpuNow: context.cpuNow, wallNow: context.wallNow)
    }

    enum Ruling: Equatable {
        /// Nothing holds: the door observes the verdict.
        case observed
        /// The door enforces this result: the verdict, or a floor over it.
        /// A floor never weakens: an allow (or an unanalyzable
        /// indeterminate) is raised to "run it in Terminal"; a deny or any
        /// other indeterminate is kept, with its row, rule id, allow-once
        /// path and judge log.
        case enforce(EvaluationResult)
    }

    /// In order, first match wins:
    /// 1. the texts run out of budget: `observe.floor:unanalyzable`, read
    ///    nothing (so does reading them past `Context.budget` or its wall
    ///    backstop, at 2 or 4);
    /// 2. any text stops rvd or writes rv's install: "run it in Terminal";
    /// 3. the verdict is catastrophic (`ObserveCatastrophe`), or it or
    ///    the command as written touches rv's own protection: the
    ///    verdict, enforced; or, for a deny, one segment of the command
    ///    read on its own is catastrophic: that segment's verdict;
    /// 4. any other text (program text the command feeds a shell or
    ///    interpreter, a guard reading) does: "run it in Terminal", since
    ///    the engine never read that text;
    /// 5. the command runs a program rv cannot see:
    ///    `observe.floor:unanalyzable`, over an allow or a watched-class
    ///    deny (`watchedClasses`); any other deny is kept.
    /// The file door reads one path: 2 and 3 only.
    static func rule(_ result: EvaluationResult, door: Door, context: Context) -> Ruling {
        switch door {
        case .file(let action):
            if writesInstall(action, context: context) {
                return .enforce(floored(result, .path("rv's install: \(action.path.rawValue)")))
            }
            return holds(result) ? .enforce(result) : .observed
        case .shell(let command, let store):
            return rule(result, command: command, store: store, context: context)
        }
    }

    /// `shownRule`, then, for what it observes, `hiddenStop`; then both on the
    /// text without its comments, when one of them may hide a line (`echo hi #
    /// don't`, then `rv observe on`). Each only ever adds a stop.
    private static func rule(
        _ result: EvaluationResult, command: ShellCommand, store: PolicyStoreInputs, context: Context
    ) -> Ruling {
        var context = context
        // Both read the same segments, and a verdict is most of the cost.
        var verdicts: [ShellCommand: EvaluationResult] = [command: result]
        context.segmentVerdict = context.segmentVerdict.map { read in
            { segment in
                if let known = verdicts[segment] { return known }
                let verdict = read(segment)
                verdicts[segment] = verdict
                return verdict
            }
        }
        func read(_ result: EvaluationResult, _ command: ShellCommand) -> Ruling {
            var segments: [String]?
            let ruling = shownRule(result, command: command, store: store, context: context, segments: &segments)
            guard ruling == .observed else { return ruling }
            return hiddenStop(result, command: command, context: context, segments: segments) ?? .observed
        }
        let ruling = read(result, command)
        guard ruling == .observed else { return ruling }
        switch ShellPipeline.withoutMisleadingComments(command.rawValue) {
        case .none: return .observed
        case .unreadable: return .enforce(unanalyzable(result, .unreadableCode))
        case .text(let text):
            let bare = ShellCommand(rawValue: text)
            return read(context.segmentVerdict?(bare) ?? result, bare)
        }
    }

    /// The text of `command` that is commands. On an unread run, a heredoc body
    /// only a non-shell reads is its program's text, not commands
    /// (`LeanStops.cantCheckCopies` reads the same split): what that program
    /// does is why it runs unread. rv's own protection still reads the command
    /// as written.
    private static func commandText(of command: ShellCommand, context: Context) -> ShellCommand {
        context.runsUnread ? ShellCommand(rawValue: LeanStops.segmentsView(command.rawValue)) : command
    }

    /// What is observed and still stops: a lost volume (`ObserveVolumes`), or a
    /// catastrophe behind another stop in the words of one command
    /// (`shellWords`). Read on a budget of its own, so a long command
    /// `shownRule` got through is not stopped for its length here. `segments`
    /// are the ones it read.
    private static func hiddenStop(
        _ result: EvaluationResult, command: ShellCommand, context: Context, segments: [String]?
    ) -> Ruling? {
        let budget = checkBudget(context)
        let programs = commandText(of: command, context: context).rawValue
        let allowed = result.decision == .allow
        // Only what a shell reads from its input is new to an allowed line.
        if allowed, programs.contains("<<") == false { return nil }
        let tooLong = Ruling.enforce(unanalyzable(result, .tooLong))
        switch ObserveVolumes(line: programs, verdict: context.rulesVerdict ?? { _, _ in result }, inTime: { budget.inTime }).search() {
        case .none: break
        case .found(let read): return .enforce(read)
        case .tooLong: return tooLong
        }
        guard allowed == false, let verdict = context.segmentVerdict else { return nil }
        var unread = [programs]
        var seen: Set<String> = []
        while let text = unread.popLast() {
            let bare = withoutComments(text)
            let known = bare == programs ? segments : nil
            guard let segments = known ?? catastropheSegments(ShellCommand(rawValue: bare), inTime: { budget.inTime })
            else { return tooLong }
            for segment in [text] + segments where seen.insert(segment).inserted {
                guard budget.inTime else { return tooLong }
                var read = verdict(ShellCommand(rawValue: segment))
                // A log in the home folder is a stop that hides the command.
                if case .deny(let log) = read.decision, log.ruleID == LeanStops.homeRedirectRule, segment.contains("<<") == false,
                   let bare = LeanStops.withoutOutputRedirects(segment)?.trimmingCharacters(in: .whitespaces) {
                    let hidden = verdict(ShellCommand(rawValue: bare))
                    if case .deny(let deny) = hidden.decision, LeanStops.onlyNamesDiskProgram(deny.ruleID, in: bare) == false {
                        read = hidden
                    }
                }
                if ObserveCatastrophe.isCatastrophic(read, command: segment, home: context.home) { return .enforce(read) }
                unread += shellWords(segment, read)
            }
        }
        return nil
    }

    private static func shownRule(
        _ result: EvaluationResult, command: ShellCommand, store: PolicyStoreInputs, context: Context, segments: inout [String]?
    ) -> Ruling {
        let budget = checkBudget(context)
        let programs = commandText(of: command, context: context)
        let set = programTexts(programs)
        guard set.exhausted == false else { return .enforce(unanalyzable(result, .tooLong)) }
        // The process table is read at most once per command, however many
        // texts hold a literal-pid `kill`.
        let rvdPIDs = readingOnce(context.rvdPIDs)
        for text in set.texts {
            guard budget.inTime else { return .enforce(unanalyzable(result, .tooLong)) }
            if let cause = stopsOrInstalls(text, rvdPIDs: rvdPIDs, context: context) {
                return .enforce(floored(result, cause))
            }
        }
        var protection = OwnProtection(result: result, command: command, store: store, context: context)
        if holds(result) || ObserveCatastrophe.isCatastrophic(result, command: command.rawValue, home: context.home)
            || protection.touched(by: command.rawValue, matchingView: result.matchingView.rawValue) {
            return .enforce(result)
        }
        // A deny that ended evaluation early may hide a catastrophic later
        // segment, of the command or of program text it feeds a shell
        // (`sh -c 'git reset --hard; rm -rf /usr/*'`): each is read on its
        // own, and the first catastrophic one is enforced under its own rule.
        if case .deny = result.decision, let verdict = context.segmentVerdict {
            segments = catastropheSegments(programs, inTime: { budget.inTime })
            guard let segments else { return .enforce(unanalyzable(result, .tooLong)) }
            for segment in segments {
                guard budget.inTime else { return .enforce(unanalyzable(result, .tooLong)) }
                let read = verdict(ShellCommand(rawValue: segment))
                if ObserveCatastrophe.isCatastrophic(read, command: segment, home: context.home) {
                    return .enforce(read)
                }
            }
        }
        for text in set.texts where text.origin != .command {
            guard budget.inTime else { return .enforce(unanalyzable(result, .tooLong)) }
            if protection.touched(by: text.raw) { return .enforce(floored(result, .feedsRV)) }
        }
        if context.pauseOnly, result.decision == .allow { return .observed }
        // What rv cannot read through runs here once `HardStopScan` found
        // nothing in its text (`LeanStops.cantCheck`): the reason it runs
        // is that rv cannot read it, so being unreadable stops nothing.
        if context.runsUnread { return .observed }
        if invocationIsOpaque(command) { return .enforce(unanalyzable(result, .unresolvedProgram)) }
        if set.opaque { return .enforce(unanalyzable(result, .unreadableCode)) }
        if isUnanalyzable(result) {
            let unresolved = result.decision == .indeterminate(.unresolvedInvocation)
            return .enforce(unanalyzable(result, unresolved ? .unresolvedProgram : .tooLong))
        }
        return .observed
    }

    /// The words of `text`, one command a pack stopped, that hold several
    /// commands: a program that hands its words to a shell (`ssh nas 'git reset
    /// --hard; rm -rf /usr'`, `ssh nas git reset --hard \; rm …`, `su -c`,
    /// `bash <<< '…'`) is read as text by the packs, and the first match ends
    /// that reading. Each word is read as a line of its own instead.
    static func shellWords(_ text: String, _ read: EvaluationResult) -> [String] {
        guard case .deny(let deny) = read.decision, BuiltinRule(deny.ruleID) == nil else { return [] }
        let parsed = ShellSyntax.parse(text)
        if parsed.ambiguous == false {
            guard parsed.script.topLevelCommands.count == 1, case .simple? = parsed.script.topLevelCommands.first else { return [] }
        }
        // The splitter ends a command at the `&` of `2>&1`: all its words count.
        let words = ObserveShellPayloads.simpleCommands(text).flatMap(\.self)
        guard readsItsWords(words) == false else { return [] }
        var texts = words.filter { $0.contains { ";&|>\n".contains($0) } }
        if texts.contains(where: { $0.allSatisfy { ";&|\n".contains($0) } }) { texts.append(words.dropFirst().joined(separator: " ")) }
        return texts
    }

    /// The texts the floor reads in `command`. An interpreter's heredoc
    /// program the unwrap judged whole (`interpreterHeredocProgram`) is
    /// read as the commands its effects peel to, not as shell: its string
    /// literals (`s.replace("a()", "b({ x: 1 })")`) are no commands, and
    /// any way it has to run one peels to that command or leaves the
    /// program unjudged. The command as written is still what rv's own
    /// protection reads.
    static func programTexts(_ command: ShellCommand) -> (texts: [ObserveTexts.Text], opaque: Bool, exhausted: Bool) {
        guard interpreterHeredocChain(command.rawValue) != nil else {
            let set = observeTexts(command)
            return (set.texts, set.opaque, set.exhausted)
        }
        let blanked = observeTexts(ShellCommand(rawValue: blankingInterpreterHeredocProgram(command.rawValue)))
        var texts = blanked.texts
        var opaque = blanked.opaque
        // A program too long to read as written still fails closed: the
        // reading cap is on the command, not on what is left once blanked.
        var exhausted = blanked.exhausted || observeTexts(command).exhausted
        if case .complete(let unwrapped) = unwrapCommand(command), unwrapped.layers.isEmpty == false {
            let peeled = observeTexts(unwrapped.command)
            texts += peeled.texts
            opaque = opaque || peeled.opaque
            exhausted = exhausted || peeled.exhausted
        }
        return (texts, opaque, exhausted)
    }

    /// The commands read on their own for a catastrophe, once each and
    /// never the whole command again: for the command and for each shell
    /// or `eval` payload in it (`ObserveShellPayloads`, which reads the
    /// `'\''` quoting the launcher parser does not), the payload itself,
    /// every simple command it launches (`launchedCommands`: chains,
    /// pipes, launchers, nested payloads), rejoined as shell words, and its
    /// outer segments as written. nil: the budget ran out while reading.
    static func catastropheSegments(_ command: ShellCommand, inTime: () -> Bool) -> [String]? {
        func nonEmpty(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        // An interpreter's heredoc program (`cd x && python3 - <<'EOF' …
        // EOF`) is one segment with its body, plus every command its
        // effects peel to: its lines are no shell commands, and the
        // header cut from its body reads as a program rv cannot see.
        // Commands after its terminator line read as a command of their own.
        if let program = interpreterHeredocChain(command.rawValue) {
            var segments: [String] = []
            if program.head.isEmpty == false {
                guard let before = catastropheSegments(ShellCommand(rawValue: program.head), inTime: inTime)
                else { return nil }
                segments = [program.head] + before
            }
            if program.rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
                guard let after = catastropheSegments(ShellCommand(rawValue: program.rest), inTime: inTime)
                else { return nil }
                segments += [program.rest] + after
            }
            if program.program != command.rawValue { segments.append(program.program) }
            if case .complete(let unwrapped) = unwrapCommand(ShellCommand(rawValue: program.program)),
               unwrapped.layers.isEmpty == false {
                segments += shellChainSegments(unwrapped.command.rawValue, keepingGroups: true).filter(nonEmpty)
            }
            var seen: Set<String> = [command.rawValue]
            return segments.filter { seen.insert($0).inserted }
        }
        var seen: Set<String> = [command.rawValue]
        var segments: [String] = []
        for text in [command.rawValue] + ObserveShellPayloads.payloads(command.rawValue) {
            guard inTime() else { return nil }
            let launched = launchedCommands(text).map(shellText).filter(nonEmpty)
            // Groups stay whole (`(a; b)`): `launched` reads their commands,
            // and a cut-open `(a` reads as a wrapper rv cannot unwrap.
            let outer = shellChainSegments(text, keepingGroups: true).filter(nonEmpty)
            let candidates = [text].filter(nonEmpty) + launched + (outer.count > 1 ? outer : [])
            segments += candidates.filter { seen.insert($0).inserted }
        }
        return segments
    }

    /// argv as one shell command: a word with blanks, quotes or shell
    /// punctuation is single-quoted; redirect operators, `~`, globs and
    /// expansions stay as they are, so the gate reads them as the shell does.
    private static func shellText(_ argv: [String]) -> String {
        argv.map { word in
            let operatorLike = word.isEmpty == false && word.allSatisfy { "0123456789<>&|".contains($0) }
                && word.contains(where: { "<>".contains($0) })
            // A redirect glued to a plain target (`2>/dev/null`, `>out.log`)
            // is the shell's too, never a quoted word.
            let gluedRedirect = word.range(
                of: #"^[0-9]*(>>|>|<|&>>|&>)[^\s'";|&()<>`\\$]+$"#, options: .regularExpression) != nil
            guard operatorLike == false, gluedRedirect == false, word.isEmpty || word.contains(where: { " \t\n'\";|&()<>`\\".contains($0) }) else {
                return word
            }
            return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    // MARK: The verdict

    private static let rvConfigRuleID = RuleID(pack: .coreSecrets, pattern: "home-rv-config")

    /// Every secret file rv knows (`SecretPathCatalog.dayOne`: `.env`, ssh
    /// keys, cloud and host logins, rv's config), rv's Linux secret store,
    /// rv's wiring, and the commit check's off switch. A secret read is
    /// stopped in every mode: watching it would hand the agent the value
    /// it exists to keep away.
    static let ruleIDs: Set<RuleID> = Set(SecretPathCatalog.dayOne.rules.map { SecretPathMatch($0).ruleID })
        .union([RVWiringPaths.ruleID, SecretServiceGuard.ruleID, SecretsScanGuard.ruleID])

    /// rv's config dir alone: any word naming it holds, read or not.
    private static let rvConfigCatalog = SecretPathCatalog(
        rules: SecretPathCatalog.dayOne.rules.filter { SecretPathMatch($0).ruleID == rvConfigRuleID }
    )

    /// The verdict alone says it (all the file door has).
    private static func holds(_ result: EvaluationResult) -> Bool {
        switch result.decision {
        case .indeterminate(.selfProtection), .indeterminate(.observeUnanalyzable):
            true
        case .deny(let deny):
            ruleIDs.contains(deny.ruleID) || hitsFloorTarget(result.analysis)
        case .allow, .indeterminate:
            false
        }
    }

    /// The shell door reports a wiring or rv-config write as the generic
    /// protected-path rule; the analysis still names the target's match.
    private static func hitsFloorTarget(_ analysis: SemanticAnalysis) -> Bool {
        guard let action = analysis.filesystemAction, action.operationKind != .read else { return false }
        return action.targets.contains { target in
            target.protectedMatch.map { ruleIDs.contains($0.ruleID) } ?? false
        }
    }

    // MARK: rvd and rv's install

    /// Why `text` stops or rewrites rvd, or nil.
    private static func stopsOrInstalls(
        _ text: ObserveTexts.Text, rvdPIDs: @escaping () -> Set<Int32>?, context: Context
    ) -> StopCause? {
        let fed = text.origin == .fed ? " in text it feeds a program" : ""
        // A heredoc body no shell reads is data, not commands.
        let raw = selfProtectionLaunchView(text.raw)
        if RVDStopGuard.stopsRVD(raw, reading: text.origin == .reading, rvdPIDs: rvdPIDs) {
            return .content("stops or retunes rvd" + fed)
        }
        if RVInstallPathGuard.touchesInstall(ShellCommand(rawValue: raw), home: context.home, cwd: context.cwd) {
            return .path("writes rv's install (~/.local/bin, dev.rv agents)" + fed)
        }
        return nil
    }

    /// File door: a write or edit of rv's install, typed or resolved.
    private static func writesInstall(_ action: FileToolAction, context: Context) -> Bool {
        guard action.kind != .read else { return false }
        let resolution = SecretPathCandidateResolver.resolution(home: context.home, cwd: context.cwd)
        return RVInstallPathGuard.writesInstall(action.path.rawValue, resolution: resolution, home: context.home)
    }

    // MARK: rv's own protection

    /// Whether a text weakens rv, touches its secret store, or names its
    /// config or wiring. A pack deny is terminal, so `git reset --hard; rv
    /// host mode cursor off` reports only the git rule, and `echo x >
    /// ~/.config/rv/config.json` only a redirect rule; observing that deny
    /// would run the rest too. So every word of a text (raw and with
    /// quotes removed, and for the command its normalized view, split at
    /// shell punctuation) is also checked as an rv-config path, with the
    /// door's exemptions and alias resolution.
    private struct OwnProtection {
        let rvConfig: SecretPathDecider
        /// The whole secret-path catalog, with the door's exemptions: what
        /// enforce denies in a command's view.
        let secretPaths: SecretPathDecider
        let home: HomeDirectory?
        let cwd: WorkingDirectory?
        let command: ShellCommand
        let analysis: SemanticAnalysis
        let provesRead: (ShellCommand, SemanticAnalysis) -> Bool
        /// `ObserveReadProof` of the command, run at most once: it is
        /// O(command), and every text that names a wiring file asks.
        private var provenRead: Bool?

        init(result: EvaluationResult, command: ShellCommand, store: PolicyStoreInputs, context: Context) {
            secretPaths = SecretPathDecider(
                catalog: .dayOne,
                safety: store.safety,
                allowPaths: store.allowPaths.effective,
                home: context.home,
                resolution: SecretPathCandidateResolver.resolution(home: context.home, cwd: context.cwd)
            )
            var rvConfig = secretPaths
            rvConfig.catalog = ObserveFloor.rvConfigCatalog
            self.rvConfig = rvConfig
            home = context.home
            cwd = context.cwd
            self.command = command
            analysis = result.analysis
            provesRead = context.provesRead
        }

        mutating func touched(by text: String, matchingView: String? = nil) -> Bool {
            let shell = ShellCommand(rawValue: text)
            if SelfProtectionGuard.weakensPolicy(shell) || SecretServiceGuard.touchesSecretService(shell)
                || SecretsScanHookProbe.weakensScan(shell, cwd: cwd, home: home)
            {
                return true
            }
            // What lands on rv's wiring without being named there (`cd ~/.claude
            // && tar xf x`), which an earlier pack deny would hide too.
            if WiringWrites.mayHappen(by: shell, in: FilesystemLiveProbe.wiringContext(for: shell, cwd: cwd, homeDirectory: home)) {
                return true
            }
            // A secret file read an earlier pack deny hid (`git reset --hard;
            // cat .env`), or one in program text the command feeds a shell.
            if secretPaths.firstHit(in: MatchingView(matchingView ?? text)) != nil { return true }
            // Also the text with quotes removed, so `"$HOME"/.claude/x`
            // reads as one word.
            let unquoted = text.filter { $0 != "'" && $0 != "\"" }
            let views = [text, unquoted] + (matchingView.map { [$0] } ?? [])
            let words = Set(views.flatMap { view in
                view.split(whereSeparator: { wordBreaks.contains($0) }).map(String.init)
            })
            // rv's config is secret: any word naming it holds, read or not.
            if words.contains(where: { rvConfig.filePathHit($0) != nil }) { return true }
            // Wiring files hold no secret, and an observe host already
            // allows these verbs unchecked everywhere else: only a write
            // there holds. A command proven to only read (`ObserveReadProof`)
            // feeds no shell or interpreter, so the proof covers its texts.
            // A delete, move or mode change of a directory above a wiring
            // file (`rm -rf ~/.claude`) unhooks rv for that host as surely
            // as editing the file inside (`RVWiringPaths.matchesAncestor`).
            // rv's own program run by its path (`~/.local/bin/rv log > /tmp/x`)
            // is `rv` run by name: what it does is `weakensPolicy`'s to read.
            // Only a word that names the file anywhere else counts.
            // A link's source the command only reads (`readOnlyLinkSources`:
            // nothing else in it reaches through the link) is no write either.
            // Nor is a value only ever assigned to a name the text never reads
            // again (`valuesOnlyAssigned`): its uses stand written out.
            let ranOnly = Self.wordsOnlyRun(views, besides: ObserveFloor.valuesOnlyAssigned(views)).union(readOnlyLinkSources(text))
            // A word only a read-only sed script holds is text it matches
            // or prints (`sed "s#'…/.local/bin/rv'#'x'#" a.py > b.py`), no
            // file it writes: those words are read with the scripts taken out.
            // So is a grep's quoted pattern (`readOnlyGrepPatterns`).
            let scripts = readOnlySedScripts(in: text) + readOnlyGrepPatterns(in: text)
            let wiringViews = Self.withoutScripts(scripts, views: [text, unquoted] + (matchingView.map { [$0] } ?? []))
            let wiringWords = scripts.isEmpty ? words : Set(wiringViews.flatMap { view in
                view.split(whereSeparator: { wordBreaks.contains($0) }).map(String.init)
            })
            let namesWiringFile = wiringWords.contains(where: { namesWiring($0) && ranOnly.contains($0) == false })
            let unhooksAncestor = namesWiringFile == false
                && words.contains(where: { Self.unhookingVerbs.contains($0) })
                && wiringWords.contains(where: { namesWiringAncestor($0) })
            guard namesWiringFile || unhooksAncestor else { return false }
            return provesCommandOnlyReads() == false
        }

        /// Words that, in every view, only ever stand where a command is run
        /// (at the start, or after `;`, `&`, `|`, `(`, a newline or a
        /// backquote, past `NAME=value` words), name one of rv's own
        /// programs (`rv`, `rvd`, `rv-*`) and are given a verb that only
        /// reports (`readingVerbs`: `rv log`, `rv-microvm status`; never
        /// `setup`, `host`, `doctor` or `observe`). A quoted, escaped or
        /// launcher-run head is not read as one, so it still counts as named.
        /// A word that also stands as a value only ever assigned
        /// (`besides`, from `valuesOnlyAssigned`) counts those places as
        /// run ones; a word standing only there is set aside too.
        static func wordsOnlyRun(_ views: [String], besides assigned: [String: Int] = [:]) -> Set<String> {
            guard let commandHead else { return [] }
            var heads: [String: Int] = [:]
            var all: [String: Int] = [:]
            for view in views {
                for word in view.split(whereSeparator: { wordBreaks.contains($0) }) {
                    all[String(word), default: 0] += 1
                }
                let range = NSRange(view.startIndex..., in: view)
                for match in commandHead.matches(in: view, range: range) {
                    guard let found = Range(match.range(at: 1), in: view),
                          let verb = Range(match.range(at: 2), in: view),
                          readingVerbs.contains(String(view[verb]))
                    else { continue }
                    heads[String(view[found]), default: 0] += 1
                }
            }
            let named = Set(heads.keys).union(assigned.keys)
            return named.filter { word in
                let ran = heads[word, default: 0]
                guard all[word] == ran + assigned[word, default: 0] else { return false }
                guard ran > 0 else { return true }
                let name = word.split(separator: "/").last.map(String.init) ?? word
                let isRV = name == "rv" || name == "rvd" || name.hasPrefix("rv-")
                return isRV && word.contains("/")
            }
        }

        /// `views` (the text as written, then with its quotes removed) with
        /// each read-only sed script taken out where it stands quoted, and
        /// bare in the unquoted view.
        static func withoutScripts(_ scripts: [String], views: [String]) -> [String] {
            views.enumerated().map { index, view in
                scripts.reduce(view) { text, script in
                    if index == 0 {
                        return text.replacingOccurrences(of: "'" + script + "'", with: " ")
                            .replacingOccurrences(of: "\"" + script + "\"", with: " ")
                    }
                    return text.replacingOccurrences(of: script, with: " ")
                }
            }
        }

        private static let readingVerbs: Set<String> = [
            "log", "status", "why", "test", "explain", "help", "--help", "-h", "--version", "version",
        ]

        // swallow: a constant pattern; when it does not compile, every word counts as named.
        private static let commandHead: NSRegularExpression? = (try? NSRegularExpression(
            pattern: #"(?:^|[;&|(\n`])[ \t]*(?:[A-Za-z_][A-Za-z0-9_]*=[^\s;&|()<>'"`]*[ \t]+)*([^\s;&|()<>'"`=\\$]+)[ \t]+([A-Za-z-]+)(?=[\s;&|)<>]|$)"#,
            options: [.anchorsMatchLines]))

        /// Verbs that delete, move or re-mode what they name.
        private static let unhookingVerbs: Set<String> = [
            "rm", "rmdir", "mv", "unlink", "shred", "srm", "trash", "chmod", "chown", "chflags", "-delete",
        ]

        private func namesWiringAncestor(_ word: String) -> Bool {
            guard let home else { return false }
            let path = lexicalFilesystemPath(word, workingDirectory: cwd, homeDirectory: home)
            return RVWiringPaths.matchesAncestor(path, home: home.rawValue)
        }

        private mutating func provesCommandOnlyReads() -> Bool {
            if let provenRead { return provenRead }
            let proven = provesRead(command, analysis)
            provenRead = proven
            return proven
        }

        /// A word naming one of rv's wiring files (`RVWiringPaths`): the
        /// shell door enforces writes there, so an observe host must too.
        /// The enforce branch also runs the judge, so a command proven to
        /// only read is not escalated for naming one. The word is
        /// normalised first (`~`/`$HOME`/`~user` expanded, joined to the
        /// cwd, `.`/`..` collapsed). Host settings files at any scope
        /// count: a project one can disable hooks for every host.
        private func namesWiring(_ word: String) -> Bool {
            if RVWiringPaths.isHostSettingsFile(word) { return true }
            guard let home else { return false }
            let path = lexicalFilesystemPath(word, workingDirectory: cwd, homeDirectory: home)
            return RVWiringPaths.matches(path, home: home.rawValue)
        }
    }

    // MARK: Programs rv cannot see

    /// The stop and install floors read the command's texts, so an encoded
    /// program (`eval "$(echo <b64> | base64 -d)"`, `… | base64 -d | sh`)
    /// passes them, stops rvd, and leaves every later call unchecked. So a
    /// command holds when what rv cannot read can take a command position
    /// (`ObserveTexts.opaque`: a dynamic command word, a shell or
    /// interpreter reading stdin that is not from literal producers, a
    /// runner whose verb is a shell or a lifecycle verb), when its program
    /// or git subcommand is unresolved (`invocationIsOpaque`: a dynamic
    /// `eval`, a variable head, a git alias or extension), or when it is
    /// too large or too costly to analyze. A literal verb with dynamic
    /// arguments (`xargs rm`) is not floored here; the lexical floors read
    /// its words, though not its operands' values. The program checks read
    /// the command, not the verdict, because an earlier pack deny hides
    /// them: `$(echo <b64> | base64 -d)` reports only an out-of-repo write.
    private static func isUnanalyzable(_ result: EvaluationResult) -> Bool {
        if case .indeterminate(let reason) = result.decision { return unanalyzableReasons.contains(reason) }
        return false
    }

    private static let unanalyzableReasons: Set<IndeterminateReason> = [
        .unresolvedInvocation, .budgetExhausted, .commandTooLarge,
    ]

    /// An allow, an "unanalyzable" indeterminate, or a watched-class deny
    /// (`watchedClasses`) becomes "run it in Terminal" under its own rule
    /// id; it never becomes a hard deny. Any other deny is kept.
    ///
    /// A watched-class deny is no reason to stop in observe (Q5: only
    /// catastrophic commands and rv's own protection stop there); the
    /// command stops only because rv cannot see what it runs, so the stop
    /// carries that reason. Never weaker: like the pinned deny it replaces,
    /// the indeterminate takes no allow-once, ask or allowlist entry.
    private static func unanalyzable(_ result: EvaluationResult, _ cause: StopCause) -> EvaluationResult {
        switch result.decision {
        case .allow:
            break
        case .indeterminate(let reason) where unanalyzableReasons.contains(reason):
            break
        case .deny(let deny) where isWatchedClass(deny.ruleID):
            break
        case .deny, .indeterminate:
            return result
        }
        return VerdictFloor.hold(
            result,
            EvaluationResult(outcome: .indeterminate(.observeUnanalyzable), matchingView: result.matchingView)
                .causedBy(cause))
    }

    /// Built-in denies that observe watches (logs as a would-be stop and
    /// lets run) instead of stopping: an unresolved path, a write outside
    /// the repository, and wrapper or interpreter nesting past the unwrap
    /// limit. Enforce still stops each. Observe stops one of them only when
    /// it is also catastrophic or touches rv's own protection (rules 2 to
    /// 4 keep the deny then) or rv cannot see what it runs (rule 5, as
    /// `observe.floor:unanalyzable`).
    static let watchedClasses: Set<BuiltinRule> = [.unresolvedPath, .outOfRepoWrite, .unwrapLimited]

    static func isWatchedClass(_ ruleID: RuleID) -> Bool {
        BuiltinRule(ruleID).map { watchedClasses.contains($0) } ?? false
    }

    /// An allow becomes "run it in Terminal"; anything else is kept.
    private static func floored(_ result: EvaluationResult, _ cause: StopCause) -> EvaluationResult {
        guard result.decision == .allow else { return result }
        return VerdictFloor.hold(
            result,
            EvaluationResult(outcome: .indeterminate(.selfProtection), matchingView: result.matchingView)
                .causedBy(cause))
    }

    static let wordBreaks: Set<Character> = [
        " ", "\t", "\n", "\r", ";", "|", "&", "(", ")", "<", ">", "'", "\"", "`", "=", ",",
    ]
}
