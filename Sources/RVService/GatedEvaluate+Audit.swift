import Foundation
import RVDomain
import RVEngine
import RVFileStore
import RVHistory
import RVHooks
import RVPolicy

extension GatedEvaluate {
    /// After apply stayed deny. Not peek. Not Ask. Nil when the deny is not unlockable.
    /// Missing HOME has no durable store `rv allow-once` can redeem, so skip the code.
    public static func mintUnlockCode(
        for result: EvaluationResult,
        cwd: WorkingDirectory?,
        store: AllowOnceStore,
        now: Date,
        home: HomeDirectory?,
        maskedSegments: [String]? = nil,
        invocationPrefix: [String] = [],
        invocationDisplay: String? = nil,
        rawCommand: String? = nil, stop: AllowOnceStopContext? = nil
    ) async -> AllowOnceUnlockMint? {
        guard home != nil else { return nil }
        guard let cwd, HookAuthorization.shouldMintUnlock(result: result, cwd: cwd) else {
            return nil
        }
        guard case .deny(let deny) = result.decision else { return nil }
        return await store.mintFromDeny(
            matchingView: result.matchingView,
            cwd: cwd,
            ruleID: deny.ruleID,
            now: now,
            maskedSegments: maskedSegments,
            invocationPrefix: invocationPrefix,
            invocationDisplay: invocationDisplay,
            rawCommand: rawCommand, stop: stop
        )
    }

    static func workspaceURL(cwd: WorkingDirectory?) -> URL? {
        cwd.map { URL(fileURLWithPath: $0.rawValue, isDirectory: true) }
    }

    /// The `pre-commit` file that holds rv's hook block, wherever
    /// `core.hooksPath` puts it (`.husky/pre-commit`): an edit could cut
    /// the block out. Only a path named `pre-commit` is probed.
    static func writesRVHook(_ typed: String, home: HomeDirectory?, cwd: WorkingDirectory?) -> Bool {
        guard PathText.lastComponent(typed).lowercased() == "pre-commit",
              let hook = SecretsScanHookProbe.installedHook(cwd: cwd, home: home)
        else { return false }
        let homePath = home?.rawValue ?? FileManager.default.homeDirectoryForCurrentUser.path
        guard let lexical = WiringPathGuard.absolute(typed, home: homePath, cwd: cwd) else { return false }
        let target = WiringPathGuard.absolute(hook, home: homePath, cwd: cwd) ?? hook
        let resolvedTarget = SecretPathCandidateResolver.resolvedPath(target)
        let resolvedPath = SecretPathCandidateResolver.resolvedPath(lexical)
        return lexical == target || (resolvedPath != nil && resolvedPath == resolvedTarget)
    }

    /// `SecretsScanGuard.protectsFile` for a file-door path as typed, made
    /// absolute against the cwd and home, and as its symlink target.
    static func touchesScanControls(_ typed: String, home: HomeDirectory?, cwd: WorkingDirectory?) -> Bool {
        let homePath = home?.rawValue ?? FileManager.default.homeDirectoryForCurrentUser.path
        let lexical = WiringPathGuard.absolute(typed, home: homePath, cwd: cwd) ?? typed
        let resolved = lexical.hasPrefix("/") ? SecretPathCandidateResolver.resolvedPath(lexical) : nil
        return [lexical, resolved].compactMap { $0 }.contains { SecretsScanGuard.protectsFile($0, home: homePath) }
    }

    /// The audit row for a deny the Policy gate overrode; nil otherwise.
    /// `withDenial` is false when `HookDoor` will answer with the timeout
    /// deny instead (past the hook deadline, no grant spent): the row then
    /// carries no deny rows, as no deny row is written then.
    static func overrideAudit(
        candidate: EvaluationResult,
        finished: EvaluationResult,
        override: PolicyOverride,
        host: LedgerHost,
        tool: LedgerTool,
        cwd: WorkingDirectory?,
        now: Date,
        withDenial: Bool
    ) -> GatedEffect? {
        guard case .deny(let deny) = candidate.decision, case .allow = finished.decision else { return nil }
        // The deny's rows for when the override row does not land. Built
        // whenever in time, so the override row itself is never skipped.
        let denial: GatedEffect.DenialRow?
        if withDenial == false {
            denial = nil
        } else if case .denialRow(let row)? = denialRow(for: candidate, path: nil, host: host, tool: tool, now: now) {
            denial = row
        } else {
            denial = GatedEffect.DenialRow(
                at: now, host: host, tool: tool, ruleID: deny.ruleID, category: .pack(deny.ruleID.pack), path: "",
                session: attributedSession(), id: DecisionCall.current?.id)
        }
        let name: String
        switch override {
        case .none: return nil
        case .allowlist: name = "allowlist"
        case .allowOnce: name = "allowOnce"
        case .rebaseRecovery: name = "rebaseRecovery"
        case .containedReversible: name = "containedReversible"
        }
        return .overrideAudit(GatedEffect.OverrideRow(
            at: now, host: host, ruleID: deny.ruleID, override: name, workspace: workspaceURL(cwd: cwd),
            denial: denial
        ))
    }

    /// The denial row a final deny or an indeterminate refusal asks for;
    /// nil for an allow.
    static func denialRow(
        for result: EvaluationResult,
        path: String?,
        host: LedgerHost,
        tool: LedgerTool,
        now: Date,
        observed: Bool = false,
        wouldBe: LedgerWouldBe = .deny,
        lean: Bool = false
    ) -> GatedEffect? {
        let call = DecisionCall.current
        let lean = observed && lean
        if case .indeterminate(let reason) = result.outcome {
            let ruleID = indeterminateRuleID(reason)
            if observed { call?.note(DecisionWouldBe(verdict: .refused, rule: ruleID.rawValue, lean: lean)) }
            return .denialRow(GatedEffect.DenialRow(
                at: now, host: host, tool: tool, ruleID: ruleID, category: .pack(ruleID.pack), path: path ?? "",
                observed: observed, wouldBe: wouldBe, indeterminate: reason, session: attributedSession(),
                id: call?.id, lean: lean
            ))
        }
        guard case .deny(let deny, let matched) = result.outcome else { return nil }
        let rawPath: String
        if let path, path.isEmpty == false {
            rawPath = path
        } else if let text = matched?.matchedText,
                  SecretPathCatalog.dayOne.firstMatch(of: text) != nil
        {
            rawPath = text
        } else {
            rawPath = ""
        }
        let category: LedgerCategory
        if let text = matched?.matchedText,
           let rule = SecretPathCatalog.dayOne.firstMatch(of: text)
        {
            category = .secret(rule.category)
        } else {
            category = .pack(deny.ruleID.pack)
        }
        // Watch mode let it run: the decision-log row for this call says
        // what guarding would have done (`DecisionLogRecorder`).
        if observed {
            call?.note(DecisionWouldBe(verdict: .denied, rule: deny.ruleID.rawValue, ask: wouldBe == .ask, lean: lean))
        }
        return .denialRow(GatedEffect.DenialRow(
            at: now, host: host, tool: tool, ruleID: deny.ruleID, category: category, path: rawPath,
            observed: observed, wouldBe: wouldBe, session: attributedSession(), id: call?.id, lean: lean
        ))
    }

    /// The audit subject of an indeterminate refusal, in rule-id form:
    /// `rv.indeterminate:<reason>`, the stable `IndeterminateReason` raw
    /// value. Not a pack rule; no allowlist entry or grant ever applies.
    static func indeterminateRuleID(_ reason: IndeterminateReason) -> RuleID {
        RuleID(pack: PackID(unchecked: "rv.indeterminate"), pattern: reason.rawValue)
    }

    /// The bound hook request's session id, if it is an opaque token.
    /// Read on the task (task-local), never inside `JudgeOffload`.
    private static func attributedSession() -> String? {
        HookSessionAttribution.current.flatMap { DenialLedgerRecord.attributableSession($0.rawValue) }
    }

    /// The ledger's `would_be` for an enforce authorization.
    static func ledgerWouldBe(_ authorization: HookAuthorization) -> LedgerWouldBe {
        authorization == .ask ? .ask : .deny
    }

    /// The exemption-drops row for one evaluation's dropped repo literals;
    /// nil when nothing was dropped.
    static func exemptionAudit(_ dropped: [String], workspace: URL?, now: Date) -> GatedEffect? {
        guard dropped.isEmpty == false else { return nil }
        return .exemptionAudit(GatedEffect.ExemptionAudit(dropped: dropped, workspace: workspace, at: now))
    }

    /// The shell: applies one evaluation's effects in order. Missing home
    /// has no config directory, so nothing is written. Every door that
    /// applies (and so can emit an override row) runs in rvd, which does
    /// not start without a home (`RVDLaunch.requireHome`); the CLI's
    /// in-process route only peeks. The hook deadline
    /// is applied by the decision (no `.denialRow` is emitted past it);
    /// the exemption audit and judge log are not deadline-gated.
    /// Returns false when a `command.override` row did not land; the shell
    /// door then keeps the deny (only that door emits override rows).
    /// An override row and its fallback deny row share one `lockWait`, so
    /// a held lock costs the command one wait, not two. `lockWait` is a
    /// seam for tests.
    @discardableResult
    static func perform(
        _ effects: [GatedEffect], home: HomeDirectory?,
        lockWait: () -> AuditLog.LockWait = { AuditLog.LockWait(timeout: AuditLog.defaultLockTimeout) }
    ) -> Bool {
        guard let home else { return true }
        var overridesRecorded = true
        for effect in effects {
            switch effect {
            case .exemptionAudit(let audit):
                recordExemptionAudit(audit, home: home)
            case .judgeLog(let row):
                JudgeRuntime.appendLog(row, home: home)
            case .denialRow(let row):
                // Chained record first: a forward that runs between the two
                // writes then sees the chained row and drops the blocks copy.
                auditDenial(row, home: home)
                // The ledger is rule-oriented (`rv blocks`; the review queue
                // offers allow-once): an indeterminate refusal is neither,
                // except the observe floor's own stop (`ledgerRow`).
                // A would-stop the host's stop list let run (what rv could
                // not read) is logged whatever it is, as the hook-local
                // evaluator logs it (`performBounded`): rv logs every
                // command it lets run (`keptLedgerRow`).
                if let ledgerRow = row.keptLedgerRow {
                    recordLedgerRow(ledgerRow, home: home)
                }
            case .keepCopy(let request):
                UndoHookPoint.keep(request, home: home)
            case .overrideAudit(let row):
                let wait = lockWait()
                guard auditOverride(row, home: home, wait: wait) == false else { continue }
                overridesRecorded = false
                AuditDropLog.shared.report(
                    .commandOverride, file: auditFile(home),
                    consequence: "the override of \(row.ruleID.rawValue) was not applied and the command stays denied")
                // The deny the shell door now returns gets its own rows,
                // within what is left of the same lock wait; either may
                // fail too, which changes nothing.
                if let denial = row.denial {
                    auditDenial(denial, home: home, wait: wait)
                    recordLedgerRow(denial, home: home)
                }
            }
        }
        return overridesRecorded
    }

    /// What `performBounded` could not write.
    struct BoundedRecord: Sendable, Equatable {
        /// Rows dropped (ledger, judge log, exemption audit; `.audit` only
        /// for an override row, which never reaches the evaluator).
        var drops: [HookLocalDrop] = []
        /// Audit rows that did not land, for rvd to append from the spool.
        var audits: [HookLocalSpool.Audit] = []
        /// An audit row did not land and `escalateUnrecordedDeny` was set:
        /// nothing else was written, and the caller must escalate.
        var unrecordedDeny = false
    }

    /// The hook-local evaluator's form of `perform`
    /// (docs/architecture/hook-local-decide.md, "Effects"): the same rows,
    /// all ending by one `deadline`, so logs another process holds (or a
    /// FIFO planted in their place) cost the verdict at most that long.
    ///
    /// The `audit.jsonl` rows go first, each with up to `auditFloor` of
    /// what is left. When one cannot land: with `escalateUnrecordedDeny`
    /// (enforce) the evaluator must not answer a deny whose chained record
    /// is missing, so this returns `unrecordedDeny` having written nothing
    /// else, and rvd re-evaluates and writes every row itself; without it
    /// (observe, where the C hook's step-aside could turn a floor deny into
    /// an allow, so escalating is never safer) the row's non-secret fields
    /// go to the spool for rvd to append. The other rows share what is
    /// left, in `perform`'s order; one past the deadline is dropped
    /// unwritten and named for the evaluator to count. An override row
    /// never reaches here (the evaluator escalates any pass that emits
    /// one); one that did would be dropped, since only rvd spends what an
    /// override needs.
    static func performBounded(
        _ effects: [GatedEffect],
        home: HomeDirectory,
        deadline: ContinuousClock.Instant,
        auditFloor: Duration,
        escalateUnrecordedDeny: Bool,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) -> BoundedRecord {
        var record = BoundedRecord()
        for case .denialRow(let row) in effects {
            let wait = AuditLog.LockWait(deadline: min(now() + auditFloor, deadline), now: now)
            guard auditDenial(row, home: home, wait: wait) == false else { continue }
            if escalateUnrecordedDeny { return BoundedRecord(unrecordedDeny: true) }
            record.audits.append(HookLocalSpool.Audit(row, home: home))
        }
        let wait = AuditLog.LockWait(deadline: deadline, now: now)
        for effect in effects {
            switch effect {
            case .exemptionAudit(let audit):
                if auditDroppedRepoLiterals(
                    audit.dropped, home: home, workspace: audit.workspace, now: audit.at, wait: wait) == false {
                    record.drops.append(.exemption)
                }
            case .judgeLog(let row):
                let remaining = wait.remaining ?? .zero
                if remaining <= .zero
                    || JudgeRuntime.appendLog(
                        row, home: home, lockTimeout: min(JudgeRuntime.logLockTimeout, remaining)) == false
                {
                    record.drops.append(.judgeLog)
                }
            case .denialRow(let row):
                // The rows rvd's `perform` keeps, no others: an observed
                // refusal rv could not finish deciding stays off the ledger.
                guard let kept = row.keptLedgerRow else { continue }
                if recordDenial(kept, home: home, wait: wait) == false { record.drops.append(.denialLedger) }
            case .overrideAudit:
                record.drops.append(.audit)
            case .keepCopy:
                // rvd is down: the local hook keeps its budget for the
                // reply and keeps no copy.
                break
            }
        }
        return record
    }

    /// Appends a `command.denied` event to the hash-chained `audit.jsonl`
    /// for every enforced deny (`command.observed`, decision `info`, for an
    /// observe-mode would-be deny), whatever `blocks.enabled` says: the
    /// ledger is a pruned convenience view, the chain is the record.
    /// Carries the rule, host, tool, redacted path and the hook session id
    /// (when an opaque token), never the command text. An indeterminate
    /// refusal is the same row marked `verdict: indeterminate`, its reason
    /// class in `reason`.
    @discardableResult
    private static func auditDenial(
        _ row: GatedEffect.DenialRow, home: HomeDirectory,
        wait: AuditLog.LockWait = AuditLog.LockWait(timeout: AuditLog.defaultLockTimeout)
    ) -> Bool {
        var detail = ["host": row.host.rawValue, "tool": row.tool.rawValue, "category": row.category.rawValue]
        let path = DenialPathRedaction.redact(row.path, home: home)
        if path.isEmpty == false { detail["path"] = path }
        if row.observed { detail["would_be"] = row.wouldBe.rawValue }
        if row.observed, row.lean { detail[AuditEventKind.leanDetailKey] = "true" }
        if row.indeterminate != nil { detail["verdict"] = "indeterminate" }
        if let session = row.session { detail["session"] = session }
        let recorded = AuditLog.append(
            AuditEvent(
                time: row.at,
                kind: row.observed ? .commandObserved : .commandDenied,
                decision: row.observed ? .info : .denied,
                subject: row.ruleID.rawValue, reason: row.indeterminate?.rawValue,
                agent: row.host == .tty ? nil : row.host.rawValue,
                source: AuditLedger.Source.audit.rawValue, detail: detail
            ),
            configDirectory: RVPolicyPaths.configDirectory(home: home),
            wait: wait
        )
        // The verdict stands either way; say that its chained record is missing.
        if recorded == false {
            AuditDropLog.shared.report(
                row.observed ? .commandObserved : .commandDenied, file: auditFile(home),
                consequence: row.observed
                    ? "the observed allow under \(row.ruleID.rawValue) stands unrecorded"
                    : row.indeterminate == nil
                    ? "the deny by \(row.ruleID.rawValue) stands unrecorded"
                    : "the indeterminate refusal \(row.ruleID.rawValue) stands unrecorded")
        }
        return recorded
    }

    private static func auditFile(_ home: HomeDirectory) -> URL {
        AuditLog.fileURL(configDirectory: RVPolicyPaths.configDirectory(home: home))
    }

    /// Appends a `command.override` event: a deny a human-granted or policy
    /// override turned into an allow. The rule and override kind only.
    /// Returns whether the row landed.
    private static func auditOverride(
        _ row: GatedEffect.OverrideRow, home: HomeDirectory, wait: AuditLog.LockWait
    ) -> Bool {
        AuditLog.append(
            AuditEvent(
                time: row.at, kind: .commandOverride, decision: .allowed,
                subject: row.ruleID.rawValue, reason: row.override,
                workspace: row.workspace.map { DenialPathRedaction.redact($0.path, home: home) },
                agent: row.host == .tty ? nil : row.host.rawValue,
                source: AuditLedger.Source.audit.rawValue,
                detail: ["host": row.host.rawValue, "override": row.override]
            ),
            configDirectory: RVPolicyPaths.configDirectory(home: home),
            wait: wait
        )
    }

    /// Appends a denial row when the ledger is enabled (`blocks.enabled`,
    /// read here, deny-only). The path is redacted against home. With a
    /// `wait`, a held ledger lock is retried only until it passes; returns
    /// false when the row was dropped for that or the wait had already
    /// passed (true when it landed, the ledger is off, or no `wait` bounds
    /// it).
    @discardableResult
    static func recordDenial(
        _ row: GatedEffect.DenialRow, home: HomeDirectory, wait: AuditLog.LockWait? = nil
    ) -> Bool {
        let configDir = RVPolicyPaths.configDirectory(home: home)
        guard DenialLedgerPreferences.isEnabled(inConfigDirectory: configDir) else { return true }
        let record = DenialLedgerRecord(
            timestamp: row.at,
            host: row.host,
            tool: row.tool,
            ruleID: row.ruleID,
            category: row.category,
            path: DenialPathRedaction.redact(row.path, home: home),
            observed: row.observed,
            wouldBe: row.wouldBe,
            session: row.session,
            id: row.id,
            lean: row.lean
        )
        let ledger = DenialLedger(configDirectory: configDir)
        if let wait, wait.expired { return false }
        guard let wait else {
            ledger.append(record, now: row.at)
            return true
        }
        return ledger.append(record, now: row.at, wait: wait)
    }
}

extension GatedEvaluate {
    /// One JSONL row in `exemption-drops.jsonl`: repo-layer literals dropped
    /// for lack of machine blessing at one evaluation. Dropped literals are
    /// exemption patterns from `policy.toml`, never secret values.
    ///
    /// The boundary-check audit is borrowed from OpenShell: a candidate that
    /// allows beyond the boundary is reported, not applied.
    /// https://docs.nvidia.com/openshell/latest/how-it-works/policies/prover
    struct ExemptionDropRecord: Sendable, Equatable, Codable {
        var dropped: [String]
        var workspace: String?
        var recordedAt: TimeInterval
    }

    static let exemptionDropsFileName = "exemption-drops.jsonl"

    static func exemptionDropsFileURL(home: HomeDirectory) -> URL {
        RVPolicyPaths.exemptionDropsFile(
            inConfigDir: RVPolicyPaths.configDirectory(home: home))
    }

    /// Best-effort post-evaluation audit write: lock, I/O, or encode failures
    /// drop the row silently. Enforcement is unaffected — the effective set
    /// stands whether or not the audit row persists. Nil home or an empty
    /// dropped set writes nothing. Rows prune to `RVHistory.maxRows`, newest
    /// last. The row describes repo policy state observed at evaluation, not
    /// the decision, so peek audits the same as apply.
    ///
    /// Backed by `FileLockedJSONLStore` (cross-process `LOCK_EX` around
    /// load-modify-save): rvd, hook processes, and CLI fallback evaluate
    /// concurrently, and the previous in-process-lock rewrite lost rows to
    /// last-writer-wins between processes. A row identical in dropped set
    /// and workspace to the newest row is suppressed, so repeated hook
    /// checks against one unblessed repo cannot churn the cap and evict
    /// other workspaces' history.
    ///
    /// With a `wait`, a held lock is retried (non-blocking) only until it
    /// passes, and nothing is tried once it has. Returns false when the row
    /// was dropped for a lock or I/O failure or a passed wait, true when it
    /// landed or there was nothing to write.
    @discardableResult
    static func auditDroppedRepoLiterals(
        _ dropped: [String],
        home: HomeDirectory?,
        workspace: URL?,
        now: Date,
        wait: AuditLog.LockWait? = nil
    ) -> Bool {
        guard dropped.isEmpty == false, let home else { return true }
        if let wait, wait.expired { return false }
        let store = FileLockedJSONLStore<ExemptionDropRecord>(
            baseDirectory: RVPolicyPaths.configDirectory(home: home),
            fileName: exemptionDropsFileName
        )
        let write = { (nonBlocking: Bool) throws in
            try store.withLock(nonBlocking: nonBlocking) {
                var rows = store.load()
                if let last = rows.last,
                    last.dropped == dropped,
                    last.workspace == workspace?.path
                {
                    return
                }
                rows.append(
                    ExemptionDropRecord(
                        dropped: dropped,
                        workspace: workspace?.path,
                        recordedAt: now.timeIntervalSince1970
                    )
                )
                try store.save(Array(rows.suffix(RVHistory.maxRows)))
            }
        }
        guard let wait else { return (try? write(false)) != nil }
        let landed = wait.retrying { () -> Bool? in
            do {
                try write(true)
                return true
            } catch FileLockedJSONLStoreError.lockFailed {
                return nil
            } catch {
                return false
            }
        }
        return landed ?? false
    }
}
