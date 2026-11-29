import Foundation
import RVDomain

public let commandByteCap = 65_536

/// Returns the pack-only evaluation of `request`; semantic policy is `evaluateWithSemantics`.
/// An allow is tightened by the alias bodies the command uses or defines.
/// `patternBudget` bounds all pattern matching for the request: every pass
/// (segments, full view, alias expansions) charges the same allowance.
public func evaluate<E: PatternEngine>(
    _ request: EvaluationRequest,
    packs: [PackSnapshot],
    secretPaths: SecretPathDecider = .dayOne,
    engine: E,
    compiled: CompiledPacks<E.Compiled>,
    patternBudget: PatternBudget = PatternBudget()
) -> EvaluationResult {
    var budget = patternBudget
    return evaluateGated(
        request.strippingInertComments(), packs: packs, secretPaths: secretPaths, engine: engine,
        compiled: compiled, patternBudget: &budget, floorUnresolved: true
    )
}

extension EvaluationRequest {
    /// The request with comments on inert commands removed
    /// (`ShellComments`); unchanged when any comment is not provably inert.
    func strippingInertComments() -> EvaluationRequest {
        guard let stripped = ShellComments.strippingInertComments(command.rawValue) else { return self }
        var request = self
        request.command = ShellCommand(rawValue: stripped)
        return request
    }
}

/// `evaluate`, with the unresolved-invocation ask optional (see `gateAliases`).
func evaluateGated<E: PatternEngine>(
    _ request: EvaluationRequest,
    packs: [PackSnapshot],
    secretPaths: SecretPathDecider,
    engine: E,
    compiled: CompiledPacks<E.Compiled>,
    patternBudget: inout PatternBudget,
    floorUnresolved: Bool
) -> EvaluationResult {
    func judge(_ request: EvaluationRequest) -> EvaluationResult {
        evaluatePacks(
            request, packs: packs, secretPaths: secretPaths, engine: engine,
            compiled: compiled, timeBudget: &patternBudget
        )
    }
    return gateAliases(
        judge(request), command: request.command, packs: packs,
        enabledPacks: request.enabledPacks, floorUnresolved: floorUnresolved
    ) { expansion in
        var inner = request
        inner.command = expansion
        return judge(inner)
    }
}

private func evaluatePacks<E: PatternEngine>(
    _ request: EvaluationRequest,
    packs: [PackSnapshot],
    secretPaths: SecretPathDecider,
    engine: E,
    compiled: CompiledPacks<E.Compiled>,
    timeBudget: inout PatternBudget
) -> EvaluationResult {
    let raw = request.command.rawValue
    if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return EvaluationResult(outcome: .plain, matchingView: MatchingView(""))
    }
    if raw.utf8.count > commandByteCap {
        return EvaluationResult(
            outcome: .indeterminate(.commandTooLarge),
            matchingView: MatchingView(raw)
        )
    }
    if !corePacksAreReady(snapshots: packs, compiled: compiled) {
        return EvaluationResult(
            outcome: .indeterminate(.corePacksUnavailable),
            matchingView: MatchingView(raw)
        )
    }

    let matchingView = Normalize.matchingView(of: request.command)
    let enabledSnapshots = enabledPacks(from: packs, enabledIDs: request.enabledPacks)
    if QuickReject.shouldSkip(matchingView: matchingView, enabled: enabledSnapshots) {
        return floorSelfProtection(request.command, secretPaths.fold(
            EvaluationResult(outcome: .quickRejected, matchingView: matchingView),
            command: request.command
        ))
    }

    var attempts = 0
    let budget = request.budget?.maxPatternAttempts
    // A search the time budget cut short never decides alone: every other
    // rule still runs, any deny wins, and only an otherwise-allow verdict
    // becomes indeterminate.
    var exhausted = false

    let segments = splitSegments(matchingView.rawValue)
    var judged: [JudgedSegment] = []
    if segments.count > 1 {
        for segment in segments {
            var ranPacks = Set<PackID>()
            let result = evaluateSingle(
                segment,
                compiled: compiled,
                enabledIDs: request.enabledPacks,
                engine: engine,
                attempts: &attempts,
                budget: budget,
                timeBudget: &timeBudget,
                exhausted: &exhausted,
                ranPacks: &ranPacks
            )
            if let result, isTerminal(result.outcome) {
                return pinBehindPackDeny(
                    withMatchingView(result, matchingView), command: request.command,
                    singleSegment: false, secretPaths: secretPaths)
            }
            judged.append(JudgedSegment(text: segment, ranPacks: ranPacks))
        }
    }

    var fullViewRanPacks = Set<PackID>()
    if let result = evaluateSingle(
        matchingView.rawValue,
        compiled: compiled,
        enabledIDs: request.enabledPacks,
        engine: engine,
        attempts: &attempts,
        budget: budget,
        timeBudget: &timeBudget,
        exhausted: &exhausted,
        ranPacks: &fullViewRanPacks,
        segments: judged
    ) {
        let viewed = withMatchingView(result, matchingView)
        if isTerminal(result.outcome) {
            return pinBehindPackDeny(
                viewed, command: request.command,
                singleSegment: segments.count <= 1, secretPaths: secretPaths)
        }
        return floorExhaustion(exhausted, floorSelfProtection(
            request.command, secretPaths.fold(viewed, command: request.command)))
    }
    return floorExhaustion(exhausted, floorSelfProtection(request.command, secretPaths.fold(
        EvaluationResult(outcome: .plain, matchingView: matchingView),
        command: request.command
    )))
}

/// A pack deny ends the scan, but the same command may also read a secret
/// or weaken rv (`git reset --hard && cat ~/.ssh/id_rsa`). An allow-once or
/// allowlist entry for the pack rule must not let that through, so the
/// secret-path fold and the self-protection floor still run behind a pack
/// deny, and a hit replaces the deny with their pinned verdict: the
/// `core.secrets` deny (pinned, never unlockable) or `selfProtection`
/// (run it in Terminal). A deny with neither is returned unchanged, as is
/// any indeterminate.
///
/// One exemption keeps the pinned 0.11.0 rule ids of `rm -rf ~/.ssh` and
/// `unlink ~/.ssh/id_ed25519`: a single-segment command whose only secret
/// hit is the denied operation's own visible operand. Any second segment,
/// a hit only the secret-scan view or a pager assignment reveals, or rv's
/// own config folder pins.
private func pinBehindPackDeny(
    _ result: EvaluationResult,
    command: ShellCommand,
    singleSegment: Bool,
    secretPaths: SecretPathDecider
) -> EvaluationResult {
    guard case .deny(let deny, _) = result.outcome, deny.ruleID.pack != .coreSecrets else { return result }
    let secret = secretPaths.fold(EvaluationResult(outcome: .plain, matchingView: result.matchingView), command: command)
    if case .deny(let secretDeny, _) = secret.outcome, secretPaths.hitSurvivesQuotedGlobs(command),
       (singleSegment && secretPaths.isGlobOnlyQueryOperand(command, deniedBy: deny.ruleID)) == false
    {
        let ownOperand = singleSegment
            && destroysWithoutCopying(deny.ruleID, command: command)
            && secretDeny.ruleID != rvConfigSecretRule
            && secretPaths.hitIsOnlyVisibleOperand(secretDeny.ruleID, command: command, matchingView: result.matchingView)
            && secretPaths.secretsAreOnlyDestroyedOperands(command)
        if ownOperand == false { return secret }
    }
    if SelfProtectionGuard.weakensPolicy(command) {
        return EvaluationResult(outcome: .indeterminate(.selfProtection), matchingView: result.matchingView)
    }
    return result
}

/// The pack rules whose secret operand can only be destroyed, never read
/// or copied elsewhere (`rm -rf ~/.ssh`, `unlink ~/.ssh/id_ed25519`). Their
/// pinned 0.11.0 rule id stands; any other rule (`tar --remove-files`
/// archives first, `dd if=` reads, `mv` moves the secret somewhere
/// readable) gives way to the `core.secrets` pin.
private func destroysWithoutCopying(_ ruleID: RuleID, command: ShellCommand) -> Bool {
    guard ruleID.pack == PackID(rawValue: "core.filesystem") else { return false }
    let name = ruleID.pattern
    if name.hasPrefix("find-delete-") {
        // `-exec`/`-ok` run another command on what find selects.
        return ["-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fls"].allSatisfy { command.rawValue.contains($0) == false }
    }
    return name.hasPrefix("rm-") || name.hasPrefix("unlink-") || name.hasPrefix("shred-")
        || name.hasPrefix("truncate-zero-")
}

/// rv's own config folder: deleting or writing it behind a pack deny is
/// never the pack's business alone.
private let rvConfigSecretRule = RuleID(pack: .coreSecrets, pattern: "home-rv-config")

extension SecretPathDecider {
    /// Whether `ruleID` is the matching view's own first hit and nothing
    /// the matching view hides adds another: no pager assignment, no
    /// secret-service or scan-switch hit, and the secret-scan view (which
    /// unmasks quoted `grep`/`jq` operands) finds the same first hit.
    fileprivate func hitIsOnlyVisibleOperand(
        _ ruleID: RuleID, command: ShellCommand, matchingView: MatchingView
    ) -> Bool {
        guard firstHit(in: matchingView)?.ruleID == ruleID else { return false }
        guard pagerAssignmentHit(in: command) == nil,
              SecretServiceGuard.touchesSecretService(command) == false,
              SecretsScanGuard.weakensScan(command, leavingGitInternals: true) == false
        else { return false }
        let revealed = Normalize.secretScanView(of: command)
        return revealed == matchingView || firstHit(in: revealed)?.ruleID == ruleID
    }

    /// Whether the command still hits a secret path once every glob
    /// character the raw command quotes is made literal. A quoted glob
    /// never expands (`mysql -e "GRANT ALL ON *.* TO …"` reads no
    /// `org-key.private`), but the matching view unquotes such arguments
    /// for the packs. A quoted literal path (`grep k ".env"`) is unchanged
    /// and still hits.
    fileprivate func hitSurvivesQuotedGlobs(_ command: ShellCommand) -> Bool {
        let literal = ShellCommand(rawValue: neutralizingQuotedGlobs(command.rawValue))
        guard literal != command else { return true }
        let folded = fold(
            EvaluationResult(outcome: .plain, matchingView: Normalize.matchingView(of: literal)), command: literal)
        if case .deny = folded.outcome { return true }
        return false
    }

    /// A database tool's own query text (`mysql GRANT ALL PRIVILEGES ON
    /// *.*`): the only secret hit comes from a glob, and every word that
    /// holds one is a plain positional operand of the tool (never an
    /// option, an option's argument or a redirect, which could feed it a
    /// file). The database pack's rule stands for that one command.
    fileprivate func isGlobOnlyQueryOperand(_ command: ShellCommand, deniedBy ruleID: RuleID) -> Bool {
        guard ruleID.pack.rawValue.hasPrefix("database.") else { return false }
        let literal = ShellCommand(rawValue: String(command.rawValue.map { "*?[".contains($0) ? "_" : $0 }))
        if case .deny = fold(
            EvaluationResult(outcome: .plain, matchingView: Normalize.matchingView(of: literal)), command: literal
        ).outcome { return false }
        var afterRedirect = false
        var afterOption = false
        for word in tokenizeFilesystemWords(command.rawValue).dropFirst() {
            if word.allSatisfy({ "0123456789<>&|".contains($0) }), word.contains(where: { $0 == "<" || $0 == ">" }) {
                afterRedirect = true
                continue
            }
            let isOption = word.hasPrefix("-")
            let plain = afterRedirect == false && isOption == false && afterOption == false
            if plain == false, firstHit(in: MatchingView("cat " + word)) != nil { return false }
            afterRedirect = false
            afterOption = isOption
        }
        return true
    }

    /// Whether the command word (no wrapper) is a destroy verb (`rm`,
    /// `unlink`, `shred`, `truncate`, `find`) and every word that names a
    /// secret is a plain operand it destroys: never an option or its
    /// argument (`--random-source`, `truncate --reference`, `xargs -a`), a
    /// redirect target (`> ~/.aws/credentials`), or part of a `find`
    /// expression. Anything else is a read or a copy, which pins.
    fileprivate func secretsAreOnlyDestroyedOperands(_ command: ShellCommand) -> Bool {
        var words = tokenizeFilesystemWords(command.rawValue)[...]
        while let first = words.first, isShellAssignment(first) { words = words.dropFirst() }
        guard let head = words.first else { return false }
        let verb = head.split(separator: "/").last.map(String.init) ?? head
        guard let arguments = destroyVerbArguments[verb] else { return false }
        var afterRedirect = false
        var optionTakesNext = false
        var inFindExpression = false
        for word in words.dropFirst() {
            if word.allSatisfy({ "0123456789<>&|".contains($0) }), word.contains(where: { $0 == "<" || $0 == ">" }) {
                afterRedirect = true
                continue
            }
            let isOption = word.hasPrefix("-") && word != "-"
            if verb == "find", isOption || word == "(" || word == "!" { inFindExpression = true }
            let plain = afterRedirect == false && isOption == false && optionTakesNext == false && inFindExpression == false
            if plain == false, firstHit(in: MatchingView("cat " + word)) != nil { return false }
            afterRedirect = false
            optionTakesNext = isOption && takesArgument(word, arguments)
        }
        return true
    }
}

/// Each destroy verb's options that take the next word as an argument:
/// long names, and short letters that do when last in a cluster.
private let destroyVerbArguments: [String: (long: Set<String>, short: Set<Character>)] = [
    "rm": ([], []),
    "unlink": ([], []),
    "shred": (["--iterations", "--size", "--random-source"], ["n", "s"]),
    "truncate": (["--size", "--reference"], ["s", "r"]),
    "find": ([], []),
]

private func takesArgument(_ option: String, _ arguments: (long: Set<String>, short: Set<Character>)) -> Bool {
    if option.hasPrefix("--") { return option.contains("=") == false && arguments.long.contains(option) }
    let letters = option.dropFirst()
    guard letters.allSatisfy(\.isLetter), let last = letters.last else { return false }
    return arguments.short.contains(last)
}

/// `*`, `?` and `[` inside single or double quotes become `_`, which
/// globs nothing; everything else is kept as written.
private func neutralizingQuotedGlobs(_ raw: String) -> String {
    var out = ""
    var quote: Character?
    var escaped = false
    for char in raw {
        if escaped {
            escaped = false
            out.append(char)
            continue
        }
        if char == "\\", quote != "'" {
            escaped = true
            out.append(char)
            continue
        }
        if let open = quote {
            if char == open { quote = nil }
            out.append(quote != nil && "*?[".contains(char) ? "_" : char)
            continue
        }
        if char == "'" || char == "\"" { quote = char }
        out.append(char)
    }
    return out
}

private func isShellAssignment(_ word: String) -> Bool {
    guard let equals = word.firstIndex(of: "="), equals > word.startIndex,
          let first = word.first, first.isLetter || first == "_" else { return false }
    return word[..<equals].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
}

/// A time-exhausted search leaves an allow unproven; a deny or another
/// indeterminate already stands on its own.
private func floorExhaustion(_ exhausted: Bool, _ result: EvaluationResult) -> EvaluationResult {
    guard exhausted, result.decision == .allow else { return result }
    return EvaluationResult(outcome: .indeterminate(.budgetExhausted), matchingView: result.matchingView)
}

/// An allowed `rv` invocation that weakens rv is indeterminate: the owner
/// runs rv administration in Terminal, never the agent it guards.
private func floorSelfProtection(_ command: ShellCommand, _ result: EvaluationResult) -> EvaluationResult {
    guard result.decision == .allow, SelfProtectionGuard.weakensPolicy(command) else { return result }
    return EvaluationResult(
        outcome: .indeterminate(.selfProtection),
        matchingView: result.matchingView
    )
}

private func withMatchingView(_ result: EvaluationResult, _ matchingView: MatchingView) -> EvaluationResult {
    var copy = result
    copy.matchingView = matchingView
    return copy
}

/// Returns whether `core.git` and `core.filesystem` snapshots are present and whether each required compiled rule is present in `compiled` when that rule exists on a snapshot.
public func corePacksAreReady<Compiled: Sendable>(
    snapshots: [PackSnapshot],
    compiled: CompiledPacks<Compiled>
) -> Bool {
    guard corePacksArePresent(snapshots) else { return false }
    return requiredRulesAreCompiled(snapshots: snapshots, compiled: compiled)
}

private func corePacksArePresent(_ packs: [PackSnapshot]) -> Bool {
    func usable(_ id: PackID) -> Bool {
        guard let pack = packs.first(where: { $0.id == id }) else { return false }
        return !pack.safe.isEmpty || !pack.destructive.isEmpty
    }
    return usable(.coreGit) && usable(.coreFilesystem)
}

let requiredCompiledRules: Set<RuleID> = [
    RuleID(pack: .coreGit, pattern: "reset-hard"),
    RuleID(pack: .coreFilesystem, pattern: "fork-bomb"),
]

private func requiredRulesAreCompiled<Compiled: Sendable>(
    snapshots: [PackSnapshot],
    compiled: CompiledPacks<Compiled>
) -> Bool {
    for ruleID in requiredCompiledRules {
        let snapshotHasRule = snapshots.contains { pack in
            pack.id == ruleID.pack && pack.destructive.contains { $0.name == ruleID.pattern }
        }
        guard snapshotHasRule else { continue }
        let compiledHasRule = compiled.packs.contains { pack in
            pack.snapshot.id == ruleID.pack && pack.destructive.contains { $0.rule.name == ruleID.pattern }
        }
        if !compiledHasRule {
            return false
        }
    }
    return true
}

private func enabledPacks(from packs: [PackSnapshot], enabledIDs: [PackID]) -> [PackSnapshot] {
    var byID: [PackID: PackSnapshot] = [:]
    byID.reserveCapacity(packs.count)
    for pack in packs where byID[pack.id] == nil {
        byID[pack.id] = pack
    }
    return enabledIDs.compactMap { byID[$0] }
}

private func isTerminal(_ outcome: EvaluationOutcome) -> Bool {
    switch outcome {
    case .deny, .indeterminate:
        return true
    case .quickRejected, .plain, .safeOnly, .hit:
        return false
    }
}

/// A segment the segment pass evaluated, with the packs whose destructive
/// rules ran on it (keyword hit, not skipped by a safe match).
private struct JudgedSegment {
    var text: String
    var ranPacks: Set<PackID>
}

private func evaluateSingle<E: PatternEngine>(
    _ view: String,
    compiled: CompiledPacks<E.Compiled>,
    enabledIDs: [PackID],
    engine: E,
    attempts: inout Int,
    budget: Int?,
    timeBudget: inout PatternBudget,
    exhausted: inout Bool,
    ranPacks: inout Set<PackID>,
    segments: [JudgedSegment] = []
) -> EvaluationResult? {
    if isDocumentationQuery(view) {
        return nil
    }

    var remembered: RuleMatch?
    var lastSafe: SafeMatch?

    for enabledID in enabledIDs {
        guard let index = compiled.packIndex(for: enabledID) else { continue }
        let pack = compiled.packs[index]
        let keywordHit = pack.snapshot.keywords.contains { QuickReject.keywordHits($0, in: view) }
        let forceFilesystem =
            pack.snapshot.id == .coreFilesystem && QuickReject.containsEmptyParenPair(view)
        if !keywordHit && !forceFilesystem {
            continue
        }

        var skippedBySafe = false
        for named in pack.safe {
            attempts += 1
            if let budget, attempts > budget {
                return EvaluationResult(outcome: .indeterminate(.budgetExhausted))
            }
            switch engine.search(named.compiled, in: view, budget: &timeBudget) {
            case .exhausted:
                // Never vouches: the pack's destructive rules still run.
                exhausted = true
                continue
            case .noMatch:
                continue
            case .match:
                lastSafe = SafeMatch(packID: pack.snapshot.id, patternName: named.name)
                skippedBySafe = true
            }
            break
        }
        // In the full view of a multi-segment command a safe match vouches only
        // for segments the segment pass already judged. A rule written to match
        // across segments (fork bomb, copy-then-delete) was never seen there, so
        // it still runs and its spanning matches count. Other rules stay
        // suppressed: their `.*`/`\s` crossing a separator is incidental.
        let spanningOnly = skippedBySafe && !segments.isEmpty
        if skippedBySafe && !spanningOnly {
            continue
        }
        if !skippedBySafe {
            ranPacks.insert(pack.snapshot.id)
        }

        for rule in pack.destructive {
            if spanningOnly && !rule.spansSegments {
                continue
            }
            attempts += 1
            if let budget, attempts > budget {
                return EvaluationResult(outcome: .indeterminate(.budgetExhausted))
            }
            // firstMatch is the sole destructive hit test so span/matchedText cannot disagree with the hit.
            let range: Range<String.Index>
            switch engine.search(rule.compiled, in: view, budget: &timeBudget) {
            case .exhausted:
                exhausted = true
                continue
            case .noMatch:
                continue
            case .match(let found):
                range = found
            }
            // Exempt only a match some segment already judged with this pack's
            // rules; a segment whose own safe match skipped the pack (`echo
            // $(cp -a /etc /tmp/s && rm -rf /tmp/s)`) judged nothing.
            if spanningOnly, segments.contains(where: {
                $0.ranPacks.contains(pack.snapshot.id) && $0.text.contains(view[range])
            }) {
                continue
            }
            let span = MatchSpan(
                start: view.distance(from: view.startIndex, to: range.lowerBound),
                end: view.distance(from: view.startIndex, to: range.upperBound)
            )
            let match = RuleMatch(
                ruleID: RuleID(pack: pack.snapshot.id, pattern: rule.rule.name),
                severity: rule.rule.severity,
                reason: rule.rule.reason,
                explanation: rule.rule.explanation,
                regex: rule.rule.pattern,
                span: span,
                matchedText: String(view[range]),
                searchText: view
            )
            if rule.rule.severity.blocksByDefault {
                return EvaluationResult(
                    outcome: .deny(
                        Deny(ruleID: match.ruleID, reason: match.reason),
                        matched: match
                    )
                )
            }
            if remembered == nil {
                remembered = match
            }
        }
    }

    if let remembered {
        return EvaluationResult(outcome: .hit(remembered, safe: lastSafe))
    }
    if let lastSafe {
        return EvaluationResult(outcome: .safeOnly(lastSafe))
    }
    return nil
}
