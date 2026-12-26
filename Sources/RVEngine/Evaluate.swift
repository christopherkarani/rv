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
    var memo = EvaluationMemo()
    let request = request.strippingInertComments(memo: &memo)
    func gated(_ request: EvaluationRequest) -> EvaluationResult {
        evaluateGated(
            request, packs: packs, secretPaths: secretPaths, engine: engine,
            compiled: compiled, patternBudget: &budget, floorUnresolved: true, memo: &memo
        )
    }
    // `pu\sh` is judged as `push` too, and what runs inside `$( )` and
    // backticks is judged as a command of its own; each only tightens.
    return judgingHiddenCommands(request, door: gated)
}

extension EvaluationRequest {
    /// The request with comments on inert commands removed
    /// (`ShellComments`); unchanged when any comment is not provably inert.
    func strippingInertComments() -> EvaluationRequest {
        var memo = EvaluationMemo()
        return strippingInertComments(memo: &memo)
    }

    func strippingInertComments(memo: inout EvaluationMemo) -> EvaluationRequest {
        let raw = command.rawValue
        guard let stripped = memo.remember(\.strippedComments, raw, { ShellComments.strippingInertComments(raw) })
        else { return self }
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
    var memo = EvaluationMemo()
    return evaluateGated(
        request, packs: packs, secretPaths: secretPaths, engine: engine, compiled: compiled,
        patternBudget: &patternBudget, floorUnresolved: floorUnresolved, memo: &memo)
}

/// `evaluateGated` with one call's `memo`.
func evaluateGated<E: PatternEngine>(
    _ request: EvaluationRequest,
    packs: [PackSnapshot],
    secretPaths: SecretPathDecider,
    engine: E,
    compiled: CompiledPacks<E.Compiled>,
    patternBudget: inout PatternBudget,
    floorUnresolved: Bool,
    memo: inout EvaluationMemo
) -> EvaluationResult {
    func judge(_ request: EvaluationRequest) -> EvaluationResult {
        evaluatePacks(
            request, packs: packs, secretPaths: secretPaths, engine: engine,
            compiled: compiled, patternBudget: &patternBudget, memo: &memo
        )
    }
    return gateAliases(
        judge(request), command: request.command, packs: packs,
        enabledPacks: request.enabledPacks, floorUnresolved: floorUnresolved,
        expand: { memo.aliasExpansion($0) }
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
    patternBudget: inout PatternBudget,
    memo: inout EvaluationMemo
) -> EvaluationResult {
    let key = PackScanKey(
        command: request.command.rawValue, enabledPacks: request.enabledPacks,
        maxPatternAttempts: request.budget?.maxPatternAttempts)
    let scan: PackScan
    if memo.isEnabled, let known = memo.packScans[key] {
        scan = known
    } else {
        scan = scanPacks(request, packs: packs, engine: engine, compiled: compiled, patternBudget: &patternBudget, memo: &memo)
        if memo.isEnabled, scan.isPure { memo.packScans[key] = scan }
    }
    // The secret-path fold reads the decider (exemptions, resolution), so
    // it runs on every pass; only the pack scan is shared.
    switch scan {
    case .settled(let result):
        return result
    case .quickRejected(let matchingView):
        let folded = secretPaths.fold(
            EvaluationResult(outcome: .quickRejected, matchingView: matchingView),
            command: request.command, memo: &memo
        )
        return floorSelfProtection(request.command, folded, memo: &memo)
    case .terminal(let viewed, let singleSegment, _):
        return pinBehindPackDeny(
            viewed, command: request.command,
            singleSegment: singleSegment, secretPaths: secretPaths, memo: &memo)
    case .open(let viewed, let exhausted):
        let folded = secretPaths.fold(viewed, command: request.command, memo: &memo)
        return floorExhaustion(exhausted, floorSelfProtection(request.command, folded, memo: &memo))
    }
}

/// The pack pass alone: the request's matching view searched segment by
/// segment, then whole, against the enabled packs. A pure function of the
/// request's command, enabled packs and attempt budget (and the packs).
private func scanPacks<E: PatternEngine>(
    _ request: EvaluationRequest,
    packs: [PackSnapshot],
    engine: E,
    compiled: CompiledPacks<E.Compiled>,
    patternBudget: inout PatternBudget,
    memo: inout EvaluationMemo
) -> PackScan {
    let raw = request.command.rawValue
    if raw.trimmed(.whitespacesAndNewlines).isEmpty {
        return .settled(EvaluationResult(outcome: .plain, matchingView: MatchingView("")))
    }
    if raw.utf8.count > commandByteCap {
        return .settled(EvaluationResult(
            outcome: .indeterminate(.commandTooLarge),
            matchingView: MatchingView(raw)
        ))
    }
    if !corePacksAreReady(snapshots: packs, compiled: compiled) {
        return .settled(EvaluationResult(
            outcome: .indeterminate(.corePacksUnavailable),
            matchingView: MatchingView(raw)
        ))
    }

    let matchingView = memo.matchingView(request.command)
    let enabledSnapshots = enabledPacks(from: packs, enabledIDs: request.enabledPacks)
    if QuickReject.shouldSkip(matchingView: matchingView, enabled: enabledSnapshots) {
        return .quickRejected(matchingView)
    }

    // A search the pattern budget cut short never decides alone: every other
    // rule still runs, any deny wins, and only an otherwise-allow verdict
    // becomes indeterminate.
    var state = PackScanState(attemptCap: request.budget?.maxPatternAttempts, patternBudget: patternBudget)
    defer { patternBudget = state.patternBudget }

    let segments = memo.segments(of: matchingView.rawValue)
    var judged: [JudgedSegment] = []
    if segments.count > 1 {
        for segment in segments {
            let scan = evaluateSingle(
                segment, compiled: compiled, enabledIDs: request.enabledPacks, engine: engine, state: &state)
            if let result = scan.result, isTerminal(result.outcome) {
                return .terminal(withMatchingView(result, matchingView), singleSegment: false, exhausted: state.exhausted)
            }
            judged.append(JudgedSegment(text: segment, ranPacks: scan.ranPacks))
        }
    }

    let whole = evaluateSingle(
        matchingView.rawValue, compiled: compiled, enabledIDs: request.enabledPacks, engine: engine,
        state: &state, segments: judged)
    guard let result = whole.result else {
        return .open(EvaluationResult(outcome: .plain, matchingView: matchingView), exhausted: state.exhausted)
    }
    let viewed = withMatchingView(result, matchingView)
    if isTerminal(result.outcome) {
        return .terminal(viewed, singleSegment: segments.count <= 1, exhausted: state.exhausted)
    }
    return .open(viewed, exhausted: state.exhausted)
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
    secretPaths: SecretPathDecider,
    memo: inout EvaluationMemo
) -> EvaluationResult {
    VerdictFloor.hold(
        result,
        proposedPinBehindPackDeny(
            result, command: command, singleSegment: singleSegment, secretPaths: secretPaths, memo: &memo))
}

private func proposedPinBehindPackDeny(
    _ result: EvaluationResult,
    command: ShellCommand,
    singleSegment: Bool,
    secretPaths: SecretPathDecider,
    memo: inout EvaluationMemo
) -> EvaluationResult {
    guard case .deny(let deny, _) = result.outcome, deny.ruleID.pack != .coreSecrets else { return result }
    let secret = secretBehind(
        result, command: command, singleSegment: singleSegment, secretPaths: secretPaths, memo: &memo)
    if case .deny(let secretDeny, _) = secret.outcome,
       (singleSegment && secretPaths.isGlobOnlyQueryOperand(command, deniedBy: deny.ruleID)) == false
    {
        let ownOperand = singleSegment
            && destroysWithoutCopying(deny.ruleID, command: command)
            && secretDeny.ruleID != rvConfigSecretRule
            && secretPaths.hitIsOnlyVisibleOperand(
                secretDeny.ruleID, command: command, matchingView: result.matchingView, memo: &memo)
            && secretPaths.secretsAreOnlyDestroyedOperands(command)
        if ownOperand == false { return secret }
    }
    if memo.weakensPolicy(command) {
        return EvaluationResult(outcome: .indeterminate(.selfProtection), matchingView: result.matchingView)
            .causedBy(SelfProtectionGuard.cause(command))
    }
    // `git reset --hard; pkill rvd`: an allow-once for the reset must not
    // stop rvd too. One segment keeps its pack rule (`systemctl reboot`).
    if singleSegment == false, let stop = RVDStopGuard.deny(command, matchingView: result.matchingView) {
        return stop
    }
    return result
}

/// The secret fold over the whole command, then, for a multi-segment
/// command, over each top-level piece of the raw text on its own: the
/// secret-scan view unmasks a search command's quoted operands only when
/// it leads the command (`find ~ -name "id_*" -exec cat {} +` hits alone,
/// not after `git reset --hard;`). A data heredoc's body is no piece: the
/// text `cat > x.sh <<'E'` writes is the file's content, as the matching
/// view reads it (`maskNonExecutingHeredocBodies`); a body the command
/// runs (`sh <<E`, `bash x.sh` later) stays and is split like the rest.
private func secretBehind(
    _ result: EvaluationResult, command: ShellCommand, singleSegment: Bool, secretPaths: SecretPathDecider,
    memo: inout EvaluationMemo
) -> EvaluationResult {
    let whole = secretPaths.fold(
        EvaluationResult(outcome: .plain, matchingView: result.matchingView), command: command, memo: &memo)
    if case .deny = whole.outcome { return whole }
    guard singleSegment == false else { return whole }
    let pieces = command.rawValue.contains("<<") ? maskNonExecutingHeredocBodies(command.rawValue) : command.rawValue
    for piece in splitTopLevel(pieces) where piece != command.rawValue && piece != pieces {
        let pieceCommand = ShellCommand(rawValue: piece)
        let folded = secretPaths.fold(
            EvaluationResult(outcome: .plain, matchingView: memo.matchingView(pieceCommand)),
            command: pieceCommand, memo: &memo)
        if case .deny = folded.outcome {
            return EvaluationResult(outcome: folded.outcome, matchingView: result.matchingView)
        }
    }
    return whole
}

/// The pack rules whose secret operand can only be destroyed, never read
/// or copied elsewhere (`rm -rf ~/.ssh`, `unlink ~/.ssh/id_ed25519`). Their
/// pinned 0.11.0 rule id stands; any other rule (`tar --remove-files`
/// archives first, `dd if=` reads, `mv` moves the secret somewhere
/// readable) gives way to the `core.secrets` pin.
private func destroysWithoutCopying(_ ruleID: RuleID, command: ShellCommand) -> Bool {
    let effects = RuleEffect.of(ruleID)
    guard effects.contains(.destroysOperandOnly) else { return false }
    if effects.contains(.findSelectsOperand) {
        // `-exec`/`-ok` run another command on what find selects.
        return ["-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fls"].allSatisfy { command.rawValue.contains($0) == false }
    }
    return true
}

/// rv's own config folder: deleting or writing it behind a pack deny is
/// never the pack's business alone.
private let rvConfigSecretRule = RuleID(pack: .coreSecrets, pattern: "home-rv-config")

extension SecretPathDecider {
    /// Whether `ruleID` is the matching view's own first hit and nothing
    /// the matching view hides adds another: no pager assignment, no
    /// secret-service, secret-store or scan-switch hit, and the secret-scan view (which
    /// unmasks quoted `grep`/`jq` operands) finds the same first hit.
    fileprivate func hitIsOnlyVisibleOperand(
        _ ruleID: RuleID, command: ShellCommand, matchingView: MatchingView, memo: inout EvaluationMemo
    ) -> Bool {
        let plain = Self.readsRVFolderPlainly(command)
        guard firstHit(in: matchingView, relaxation: plain, memo: &memo)?.ruleID == ruleID else { return false }
        guard pagerAssignmentHit(in: command, memo: &memo) == nil,
              memo.touchesSecretService(command) == false,
              memo.readsSecretStore(command) == false,
              memo.weakensScan(command) == false
        else { return false }
        let revealed = memo.secretScanView(command)
        return revealed == matchingView || firstHit(in: revealed, relaxation: plain, memo: &memo)?.ruleID == ruleID
    }

    /// A database tool's own query text (`mysql GRANT ALL PRIVILEGES ON
    /// *.*`, `mysql -e "GRANT ALL ON *.* TO x"`) keeps the database rule
    /// when all of these hold: the deny is `database.*`; the command word
    /// (only `VAR=` assignments before it, no wrapper) is the database
    /// tool itself; the secret hit is glob-only (it goes once every glob
    /// character is made literal); and every word that hits is a plain
    /// positional operand or holds its globs only inside quotes. An
    /// unquoted option value or a redirect that hits never qualifies. The
    /// caller adds the single-segment condition.
    fileprivate func isGlobOnlyQueryOperand(_ command: ShellCommand, deniedBy ruleID: RuleID) -> Bool {
        guard ruleID.pack.isIn(namespace: "database") else { return false }
        guard let shellWords = queryWords(command.rawValue) else { return false }
        let words = shellWords[...]
        guard let head = words.first, head.redirect == false,
              databaseTools.contains(head.text.split(separator: "/").last.map(String.init) ?? head.text)
        else { return false }
        let literal = ShellCommand(rawValue: String(command.rawValue.map { "*?[".contains($0) ? "_" : $0 }))
        if case .deny = fold(
            EvaluationResult(outcome: .plain, matchingView: Normalize.matchingView(of: literal)), command: literal
        ).outcome { return false }
        // A client can run a shell from its own query text (`system`, `\!`).
        // Quote removal can eat the backslash of `\!`, `\i` or `\o`, so any
        // backslash in the raw command ends the exception (it only pins).
        if command.rawValue.contains("\\") { return false }
        if words.dropFirst().contains(where: { carriesClientShellEscape($0.text) }) { return false }
        var afterRedirect = false
        var afterOption = false
        for word in words.dropFirst() {
            let hits = firstHit(in: MatchingView("cat " + word.text)) != nil
            // Only a privilege scope (`*.*`, `db.*`) may be what hits.
            if hits, isPrivilegeScopeText(word.text) == false { return false }
            if word.redirect {
                if hits { return false }
                afterRedirect = word.text.isEmpty
                continue
            }
            let isOption = word.text.hasPrefix("-")
            let positional = afterRedirect == false && isOption == false && afterOption == false
            if hits {
                if afterRedirect { return false }
                if positional == false && word.unquotedGlob { return false }
            }
            afterRedirect = false
            afterOption = isOption
        }
        return true
    }

    /// Whether every token of `text` (split on whitespace and `;`) that
    /// names a secret is a SQL privilege scope: `*.*`, `db.*`, `` `db`.* ``.
    fileprivate func isPrivilegeScopeText(_ text: String) -> Bool {
        let tokens = text.split { $0.isWhitespace || $0 == ";" }
        return tokens.allSatisfy { token in
            firstHit(in: MatchingView("cat " + token)) == nil || isPrivilegeScope(token)
        }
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

/// The command words of tools the `database.*` packs judge. `sqlite3` is
/// not one: its first operand is a file it opens, and `.shell`/`.system`
/// run commands.
private let databaseTools: Set<String> = [
    "mysql", "mariadb", "psql", "mongo", "mongosh", "redis-cli",
    "cqlsh", "clickhouse-client", "sqlcmd",
]

/// A whole-database privilege scope: `*.*`, or `^[A-Za-z0-9_`$]*\.\*$`
/// (`db.*`, `` `db`.* ``).
private func isPrivilegeScope<S: StringProtocol>(_ token: S) -> Bool {
    guard token.hasSuffix(".*") else { return false }
    let database = token.dropLast(2)
    return database == "*" || database.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_`$".contains($0)) }
}

/// A database client's own shell or file escape in query text: mysql
/// `system`, `source`, `pager`, `tee` and `\!`, psql `\!`, sqlite
/// `.shell`/`.system`, or any word opening with `!` (a statement, or `\!`
/// after quote removal). Case-insensitive.
private func carriesClientShellEscape(_ text: String) -> Bool {
    let lowered = text.lowercased()
    if lowered.contains("\\!") || lowered.contains(".shell") || lowered.contains(".system") { return true }
    // `-e"system …"` and `--execute=system …` attach query text to the
    // option: also read each option word without its `-x` or `--name=`.
    let tokens = lowered.split(whereSeparator: { $0.isWhitespace || $0 == ";" }).flatMap { token -> [Substring] in
        if token.hasPrefix("--"), let equals = token.firstIndex(of: "=") { return [token, token[token.index(after: equals)...]] }
        if token.hasPrefix("-"), token.hasPrefix("--") == false, token.count > 2 { return [token, token.dropFirst(2)] }
        return [token]
    }
    if tokens.contains(where: { clientEscapeWords.contains(String($0)) || $0.hasPrefix("!") }) { return true }
    return lowered.drop(while: \.isWhitespace).hasPrefix("!")
}

/// Client commands that run a program or read a file (mysql, mariadb).
private let clientEscapeWords: Set<String> = ["system", "source", "pager", "tee"]

/// One word of a database command as the shell parse read it: its text
/// with quotes removed and globs kept as written, whether a glob in it is
/// unquoted (and unescaped), and whether it is a redirect target.
private struct QueryWord {
    var text: String
    var unquotedGlob = false
    var redirect = false
}

/// The command's words after its `NAME=value` assignments, in source
/// order, with redirect targets in place; nil unless the parse read one
/// complete simple command whose words are all static apart from globs.
/// Nil ends the exception, so anything the parse cannot read keeps the
/// secret-path deny.
private func queryWords(_ raw: String) -> [QueryWord]? {
    let parse = ShellSyntax.parse(raw)
    guard parse.coverage == .complete, parse.ambiguous == false,
          parse.script.simpleCommands.count == 1, let simple = parse.script.simpleCommands.first
    else { return nil }
    var items: [(start: Int, word: QueryWord)] = []
    for word in simple.words {
        guard let text = word.patternText else { return nil }
        items.append((word.span.utf8.lowerBound, QueryWord(text: text, unquotedGlob: word.hasUnquotedGlob)))
    }
    for redirect in simple.redirects {
        guard let target = redirect.target, let text = target.patternText else { return nil }
        items.append((redirect.span.utf8.lowerBound, QueryWord(text: text, unquotedGlob: target.hasUnquotedGlob, redirect: true)))
        // A heredoc body is the query text the client runs from stdin: its
        // words face the same escape and secret checks as argument words.
        if let body = redirect.heredoc?.body {
            for piece in body.split(whereSeparator: \.isWhitespace) {
                items.append((target.span.utf8.upperBound, QueryWord(text: String(piece), unquotedGlob: false)))
            }
        }
    }
    // Body words share their delimiter's offset; the index keeps their order.
    return items.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
        .map(\.element.word)
}

private func isShellAssignment(_ word: String) -> Bool {
    guard let equals = word.firstIndex(of: "="), equals > word.startIndex,
          let first = word.first, first.isLetter || first == "_" else { return false }
    return word[..<equals].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
}

/// A search the pattern budget cut short leaves an allow unproven; a deny or another
/// indeterminate already stands on its own.
private func floorExhaustion(_ exhausted: Bool, _ result: EvaluationResult) -> EvaluationResult {
    guard exhausted, result.decision == .allow else { return result }
    return VerdictFloor.hold(
        result, EvaluationResult(outcome: .indeterminate(.budgetExhausted), matchingView: result.matchingView))
}

/// An allowed `rv` invocation that weakens rv is indeterminate: the owner
/// runs rv administration in Terminal, never the agent it guards.
private func floorSelfProtection(
    _ command: ShellCommand, _ result: EvaluationResult, memo: inout EvaluationMemo
) -> EvaluationResult {
    guard result.decision == .allow else { return result }
    // An `rv` command that weakens rv keeps its floor (`$'env' rv
    // uninstall` also reads as `pkill rv`); stopping rvd by hand is a deny.
    guard memo.weakensPolicy(command) else {
        return RVDStopGuard.deny(command, matchingView: result.matchingView).map { VerdictFloor.hold(result, $0) }
            ?? result
    }
    return VerdictFloor.hold(result, EvaluationResult(
        outcome: .indeterminate(.selfProtection),
        matchingView: result.matchingView
    ).causedBy(SelfProtectionGuard.cause(command)))
}

private func withMatchingView(_ result: EvaluationResult, _ matchingView: MatchingView) -> EvaluationResult {
    var copy = result
    copy.matchingView = matchingView
    return VerdictFloor.hold(result, copy)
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

/// What one pack scan carries from view to view: attempts against the
/// optional attempt cap, the pattern work budget, and whether any search ran
/// out of it. One value instead of four `inout` counters, so the segment
/// pass and the full-view pass visibly share the same spend.
private struct PackScanState {
    let attemptCap: Int?
    var patternBudget: PatternBudget
    var attempts = 0
    var exhausted = false

    init(attemptCap: Int?, patternBudget: PatternBudget) {
        self.attemptCap = attemptCap
        self.patternBudget = patternBudget
    }

    /// Spends one pattern attempt; false once the cap is passed.
    mutating func spendAttempt() -> Bool {
        attempts += 1
        guard let attemptCap else { return true }
        return attempts <= attemptCap
    }

    mutating func search<E: PatternEngine>(_ engine: E, _ compiled: E.Compiled, in view: String) -> PatternSearch {
        let found = engine.search(compiled, in: view, budget: &patternBudget)
        if case .exhausted = found { exhausted = true }
        return found
    }
}

/// One view's verdict (nil: nothing matched) and the packs whose
/// destructive rules ran on it (keyword hit, not skipped by a safe match).
private struct SingleScan {
    var result: EvaluationResult?
    var ranPacks: Set<PackID> = []
}

private func evaluateSingle<E: PatternEngine>(
    _ view: String,
    compiled: CompiledPacks<E.Compiled>,
    enabledIDs: [PackID],
    engine: E,
    state: inout PackScanState,
    segments: [JudgedSegment] = []
) -> SingleScan {
    if isDocumentationQuery(view) {
        return SingleScan(result: nil)
    }
    var ranPacks = Set<PackID>()
    func ended(_ result: EvaluationResult?) -> SingleScan { SingleScan(result: result, ranPacks: ranPacks) }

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
            guard state.spendAttempt() else {
                return ended(EvaluationResult(outcome: .indeterminate(.budgetExhausted)))
            }
            switch state.search(engine, named.compiled, in: view) {
            case .exhausted:
                // Never vouches: the pack's destructive rules still run.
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
            guard state.spendAttempt() else {
                return ended(EvaluationResult(outcome: .indeterminate(.budgetExhausted)))
            }
            // firstMatch is the sole destructive hit test so span/matchedText cannot disagree with the hit.
            let range: Range<String.Index>
            switch state.search(engine, rule.compiled, in: view) {
            case .exhausted:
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
                return ended(EvaluationResult(
                    outcome: .deny(
                        Deny(ruleID: match.ruleID, reason: match.reason),
                        matched: match
                    )
                ))
            }
            if remembered == nil {
                remembered = match
            }
        }
    }

    if let remembered {
        return ended(EvaluationResult(outcome: .hit(remembered, safe: lastSafe)))
    }
    if let lastSafe {
        return ended(EvaluationResult(outcome: .safeOnly(lastSafe)))
    }
    return ended(nil)
}
