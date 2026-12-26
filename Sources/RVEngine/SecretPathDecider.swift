import Foundation
import RVDomain

/// The secret-path decision: everything a caller must supply to ask
/// "does this touch a secret path?" in one value.
///
/// Bundles the catalog, the metadata gate, the allow-path exemptions, the
/// home spelling context, and the optional alias-resolution adapter, so
/// callers stop threading five facts — and the invariants that join them —
/// through every evaluation door. `SecretPathGuard` stays the internal
/// candidate scanner behind this interface.
public struct SecretPathDecider: Sendable {
    public var catalog: SecretPathCatalog
    public var includeMetadata: Bool
    public var allowPaths: SecretAllowPathSet
    public var home: HomePath?
    public var resolution: SecretPathResolution?

    public init(
        catalog: SecretPathCatalog = .dayOne,
        safety: SafetyLevel = .normal,
        allowPaths: SecretAllowPathSet = .empty,
        home: HomePath? = nil,
        resolution: SecretPathResolution? = nil
    ) {
        self.catalog = catalog
        self.includeMetadata = safety == .strict
        self.allowPaths = allowPaths
        self.home = home
        self.resolution = resolution
    }

    public static let dayOne = SecretPathDecider()

    /// Same decision context with a different alias-resolution adapter.
    /// The two-pass callers build the typed pass with `resolution: nil`
    /// and derive the alias pass from it, so both passes share one
    /// catalog, exemption set, and home.
    public func withResolution(_ resolution: SecretPathResolution?) -> SecretPathDecider {
        var copy = self
        copy.resolution = resolution
        return copy
    }

    /// First secret-path hit in a command view, or nil. A resolved
    /// spelling is authoritative per candidate; an exemption on one
    /// spelling never vouches for the other.
    public func firstHit(in view: MatchingView) -> RuleMatch? {
        var memo = EvaluationMemo()
        return firstHit(in: view, memo: &memo)
    }

    /// `firstHit(in:)`, sharing the view's candidate scan through `memo`;
    /// resolution and exemptions are this decider's, every time.
    ///
    /// `relaxation`: `none` when the command as given may run another
    /// program under a reader's name, move `~` or carry a blanked name
    /// back (`readsRVFolderPlainly`); then no read of rv's folder is let
    /// through as a read. `older`: only build 35's relaxations apply.
    ///
    /// `readsListings`: a later word may read a listing's names back
    /// (`ls x; cat $_`, `| while read`, `RVFolderReadGate.mayReadListingBack`);
    /// then a listed name counts as read.
    func firstHit(
        in view: MatchingView, topLevel: [String]? = nil, relaxation: RVFolderReadRelaxation = .all,
        readsListings: Bool = false, memo: inout EvaluationMemo
    ) -> RuleMatch? {
        SecretPathGuard.firstHit(
            in: view,
            catalog: catalog,
            includeMetadata: includeMetadata || readsListings,
            resolution: resolution,
            exempts: { path, rule in allowPaths.exempts(path, rule: rule, home: home) },
            topLevel: topLevel,
            relaxation: relaxation,
            memo: &memo
        )
    }

    /// Whether `command`, as given, runs its readers by their own names
    /// with `~` where it was: every reader named by a path lies in a system
    /// program folder (`namedProgramsAreSystemOnes`), and nothing moves
    /// `HOME`, `PATH` or a name's meaning (`readersAreTrusted`).
    /// Then its relaxation is the one `RVFolderReadGate.relaxation` gives:
    /// none with a carrier, build 35's with no carrier, every one when the
    /// gate passes too. Read on the shell's own text: a data heredoc's body
    /// (`cat > x.sh <<'E'` holding `f() { …; }`, `xargs`, `source`) is the
    /// file's content, which defines and runs nothing here
    /// (`shellTextOutsideDataHeredocs`); a body the command runs, sources
    /// or pipes to a shell stays and is read like the rest.
    static func readsRVFolderPlainly(_ command: ShellCommand) -> RVFolderReadRelaxation {
        let shell = shellTextOutsideDataHeredocs(command.rawValue)
        guard SecretPathGuard.readersAreTrusted(shell), namedProgramsAreSystemOnes(shell) else {
            return .none
        }
        return RVFolderReadGate.relaxation(shell)
    }

    /// `raw` with a heredoc body only written or printed blanked
    /// (`maskNonExecutingHeredocBodies`), as the matching view reads it.
    static func shellTextOutsideDataHeredocs(_ raw: String) -> String {
        raw.contains("<<") ? maskNonExecutingHeredocBodies(raw) : raw
    }

    /// Tightens an allow outcome to a secret-path deny when the guard
    /// hits. Deny and indeterminate outcomes are a floor and pass
    /// through untouched.
    public func fold(_ result: EvaluationResult) -> EvaluationResult {
        var memo = EvaluationMemo()
        return fold(result, memo: &memo)
    }

    /// `topLevel`: the matching views of the command's top-level pieces
    /// (`topLevelViews`), when the caller has the command.
    func fold(
        _ result: EvaluationResult, topLevel: [String]? = nil, relaxation: RVFolderReadRelaxation = .all,
        readsListings: Bool = false, memo: inout EvaluationMemo
    ) -> EvaluationResult {
        VerdictFloor.hold(
            result,
            proposedFold(result, topLevel: topLevel, relaxation: relaxation, readsListings: readsListings, memo: &memo))
    }

    private func proposedFold(
        _ result: EvaluationResult, topLevel: [String]?, relaxation: RVFolderReadRelaxation,
        readsListings: Bool, memo: inout EvaluationMemo
    ) -> EvaluationResult {
        switch result.outcome {
        case .quickRejected, .plain, .safeOnly, .hit:
            break
        case .deny, .indeterminate:
            return result
        }
        guard let matched = firstHit(
            in: result.matchingView, topLevel: topLevel, relaxation: relaxation, readsListings: readsListings,
            memo: &memo)
        else {
            return result
        }
        return EvaluationResult(
            outcome: .deny(
                Deny(ruleID: matched.ruleID, reason: matched.reason),
                matched: matched
            ),
            matchingView: result.matchingView
        )
    }

    /// `fold`, plus a second scan of the command's secret-scan view when the
    /// matching view masked operands a search or data-reading command reads
    /// (`grep "k" ".env"`, `jq . .env`). The deny keeps the matching view and
    /// never quotes the unmasked text.
    public func fold(_ result: EvaluationResult, command: ShellCommand) -> EvaluationResult {
        var memo = EvaluationMemo()
        return fold(result, command: command, memo: &memo)
    }

    /// `fold(_:command:)` with one call's `memo`.
    func fold(_ result: EvaluationResult, command: ShellCommand, memo: inout EvaluationMemo) -> EvaluationResult {
        VerdictFloor.hold(result, proposedFold(result, command: command, memo: &memo))
    }

    private func proposedFold(
        _ result: EvaluationResult, command: ShellCommand, memo: inout EvaluationMemo
    ) -> EvaluationResult {
        // The commit check's switch is pinned even behind a pack deny: `git
        // reset --hard && git config rv.secretsScan false` must not ride on
        // an allow-once for the reset.
        if case .deny(let deny, _) = result.outcome, deny.ruleID.pack != .coreSecrets,
           catalog.rules.isEmpty == false, memo.weakensScan(command)
        {
            return SecretsScanGuard.deny(searchText: result.matchingView.rawValue)
        }
        let topLevel = topLevelViews(command, memo: &memo)
        let plain = Self.readsRVFolderPlainly(command)
        let listings = RVFolderReadGate.mayReadListingBack(Self.shellTextOutsideDataHeredocs(command.rawValue))
        let folded = fold(result, topLevel: topLevel, relaxation: plain, readsListings: listings, memo: &memo)
        guard folded == result, escalatesToAliasPass(result) else { return folded }
        // The Linux secret store is a keyring reached over D-Bus, not a path.
        if catalog.rules.isEmpty == false, memo.touchesSecretService(command) {
            let matched = SecretServiceGuard.match(searchText: result.matchingView.rawValue)
            return EvaluationResult(
                outcome: .deny(Deny(ruleID: matched.ruleID, reason: matched.reason), matched: matched),
                matchingView: result.matchingView
            )
        }
        // The Mac's Keychain, 1Password and Varlock, asked for the value.
        if catalog.rules.isEmpty == false, memo.readsSecretStore(command) {
            let matched = SecretStoreReadGuard.match(searchText: result.matchingView.rawValue)
            return EvaluationResult(
                outcome: .deny(Deny(ruleID: matched.ruleID, reason: matched.reason), matched: matched),
                matchingView: result.matchingView
            )
        }
        // The commit check's off switch and allow paths are the owner's.
        if catalog.rules.isEmpty == false, memo.weakensScan(command) {
            let matched = SecretsScanGuard.match(searchText: result.matchingView.rawValue)
            return EvaluationResult(
                outcome: .deny(Deny(ruleID: matched.ruleID, reason: matched.reason), matched: matched),
                matchingView: result.matchingView
            )
        }
        // A pager set in the environment runs a command the view dropped.
        if var matched = pagerAssignmentHit(in: command, memo: &memo) {
            matched.searchText = result.matchingView.rawValue
            return EvaluationResult(
                outcome: .deny(Deny(ruleID: matched.ruleID, reason: matched.reason), matched: matched),
                matchingView: result.matchingView
            )
        }
        // Command heads are never masked, so the view says whether a second
        // derivation could reveal anything.
        let words = result.matchingView.rawValue.split { " \t\n;|&()".contains($0) }
        guard words.contains(where: { revealsFileOperands(String($0.split(separator: "/").last ?? $0)) }) else {
            return folded
        }
        let revealed = memo.secretScanView(command)
        let revealedTop = topLevel + topLevelViews(command, revealing: true, memo: &memo)
        guard revealed != result.matchingView,
              var matched = firstHit(
                  in: revealed, topLevel: revealedTop, relaxation: plain, readsListings: listings, memo: &memo)
        else { return folded }
        matched.searchText = result.matchingView.rawValue
        return EvaluationResult(
            outcome: .deny(Deny(ruleID: matched.ruleID, reason: matched.reason), matched: matched),
            matchingView: result.matchingView
        )
    }

    /// `MANPAGER='cat ~/.ssh/id_rsa' man ls`, `env PAGER=… man`, `git -c
    /// core.pager=…`, `LESSOPEN='|cat …'`: the matching view drops the
    /// assignment, but the pager runs as a command. A bare command name reads
    /// nothing; any other value is scanned as a command line.
    func pagerAssignmentHit(in command: ShellCommand) -> RuleMatch? {
        var memo = EvaluationMemo()
        return pagerAssignmentHit(in: command, memo: &memo)
    }

    func pagerAssignmentHit(in command: ShellCommand, memo: inout EvaluationMemo) -> RuleMatch? {
        let values = memo.remember(\.pagerValues, command.rawValue) { Self.pagerValues(in: command) }
        for value in values {
            if let hit = firstHit(in: MatchingView(value), memo: &memo) { return hit }
        }
        return nil
    }

    /// The pager commands `command` sets, in order: the text after each
    /// `…PAGER=`/`LESSOPEN=`/`LESSCLOSE=` that is more than a bare name.
    private static func pagerValues(in command: ShellCommand) -> [String] {
        var values: [String] = []
        for token in ShellPipeline.tokenize(command.rawValue) {
            guard let equals = token.lexeme.firstIndex(of: "="), equals > token.lexeme.startIndex else { continue }
            let name = token.lexeme[..<equals]
            guard name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }) else { continue }
            let lowered = name.lowercased()
            guard lowered.hasSuffix("pager") || lowered == "lessopen" || lowered == "lessclose" else { continue }
            var value = String(token.lexeme[token.lexeme.index(after: equals)...])
            while let first = value.first, first == "|" || first == "-" || first.isWhitespace { value.removeFirst() }
            guard value.isEmpty == false, SecretPathGuard.isPlainCommandName(value) == false else { continue }
            values.append(value)
        }
        return values
    }

    /// The catalog rule one file-tool path hits, with the spelling that
    /// hit it. The resolved spelling (when the adapter supplies a distinct
    /// target) is checked first, then the typed one: `.env` symlinked to
    /// `config/dev.env` still holds the secret the name promises, and the
    /// shell door already denies `cat .env` on its typed pass. An exemption
    /// on one spelling never vouches for the other. Nil means both clear.
    public func filePathHit(_ path: String) -> (rule: SecretPathRule, spelling: String)? {
        var spellings = [path]
        if let resolution,
           let resolved = resolution.resolve(path),
           resolved != path, !resolved.isEmpty
        {
            spellings.insert(resolved, at: 0)
        }
        for spelling in spellings {
            guard let rule = catalog.firstMatch(of: spelling),
                  allowPaths.exempts(spelling, rule: rule, home: home) == false
            else { continue }
            return (rule, spelling)
        }
        return nil
    }

    /// Whether an outcome is an allow the alias pass may still tighten.
    /// Deny and indeterminate settle the command, so resolving aliases
    /// for them would only buy I/O, never a different decision.
    public func escalatesToAliasPass(_ result: EvaluationResult) -> Bool {
        switch result.outcome {
        case .deny, .indeterminate:
            return false
        case .quickRejected, .plain, .safeOnly, .hit:
            return true
        }
    }
}

extension SecretPathDecider {
    /// The matching view of each top-level piece of `command` (split
    /// outside quotes, substitutions and groups), trimmed: a segment one of
    /// them begins with stands outside every substitution, whatever quoted
    /// parentheses the whole view shows before it.
    ///
    /// A heredoc body is data the split does not know (`x=$(cat <<'E'⏎)⏎E⏎
    /// tail log)` holds a `)` that closes nothing): with one heredoc, its
    /// body placed exactly (`locateHeredoc`), the split runs with the body
    /// taken out; any other `<<` gives no pieces.
    ///
    /// `revealing`: each piece's secret-scan view (`secretScanView`) instead.
    func topLevelViews(_ command: ShellCommand, revealing: Bool = false, memo: inout EvaluationMemo) -> [String] {
        var raw = command.rawValue
        if raw.contains("<<") {
            guard let heredoc = locateHeredoc(raw), let body = heredoc.bodyRange else { return [] }
            raw.replaceSubrange(body, with: "")
            guard raw.components(separatedBy: "<<").count == 2 else { return [] }
        }
        return splitTopLevel(raw).map { piece in
            let view = revealing ? memo.secretScanView(ShellCommand(rawValue: piece)) : memo.matchingView(piece)
            return view.rawValue.trimmed(.whitespacesAndNewlines)
        }
    }
}
