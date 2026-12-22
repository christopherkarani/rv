import Foundation
import Testing
import RVDomain
@testable import RVPolicy

struct RulePinningTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test(arguments: [
        RuleHardStopKind.secretPath,
        .protectedPath,
        .protectedSharedBranch,
        .workingTreeDiscard,
        .outsideRepository,
        .unresolvedPath,
        .forbiddenHTTPDestination,
    ])
    func alwaysAllowPreview_hardStopForbidsSave(kind: RuleHardStopKind) {
        let preview = RulePinning.preview(record: wait(kind: kind), polarity: .allow)
        #expect(preview.allowedToSave == false)
        #expect(preview.draft.isEmpty == false)
        #expect(preview.sentence.contains("hard stop"))
        #expect(RulePinning.hardStop(in: wait(kind: kind).action) == kind)
    }

    @Test func emptyEffectUnwrapPending_doesNotPreviewUnwrapHardStop() {
        let record = wait(
            id: "unwrap",
            command: "bash -c git reset --hard",
            effects: [],
            branchName: nil
        )
        #expect(RulePinning.hardStop(in: record.action) == nil)
        let preview = RulePinning.preview(record: record, polarity: .allow)
        #expect(preview.allowedToSave)
    }

    @Test func pendingUnwrapLimitedAnalysis_doesNotPreviewUnwrapHardStop() throws {
        let host = HookHost.pi
        let session = try #require(SessionID(validating: "sess"))
        let cwd = wd("/tmp/ws")
        let command = ShellCommand(rawValue: "python -c mystery(payload)")
        let result = EvaluationResult(
            outcome: .deny(ActionPolicyEngine.Builtin.unwrapLimited, matched: nil),
            matchingView: MatchingView(command.rawValue),
            analysis: .unwrapLimited
        )
        let action = result.pendingAction(
            host: host,
            session: session,
            cwd: cwd,
            command: command
        )
        #expect(action.effects.kinds.isEmpty)
        #expect(RulePinning.hardStop(in: action) == nil)
        let preview = RulePinning.preview(
            record: pendingRecord(id: "unwrap-analyzed", action: action),
            polarity: .allow
        )
        #expect(preview.allowedToSave)
        #expect(preview.draft.contains("gitPush") == false)
    }

    @Test func pendingResetHard_previewIsWorkingTreeDiscardHardStopNotGitPush() throws {
        let host = HookHost.pi
        let session = try #require(SessionID(validating: "sess"))
        let cwd = wd("/tmp/ws")
        let command = ShellCommand(rawValue: "git reset --hard")
        let result = EvaluationResult(
            outcome: .deny(
                Deny(
                    ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                    reason: "git reset --hard destroys uncommitted changes"
                ),
                matched: nil
            ),
            matchingView: MatchingView(command.rawValue),
            analysis: .git(.reset(mode: .hard, target: nil))
        )
        let action = result.pendingAction(
            host: host,
            session: session,
            cwd: cwd,
            command: command
        )
        #expect(
            action.fingerprint
                == ActionFingerprint.make(host: host, session: session, cwd: cwd, command: command)
        )
        #expect(action.effects.kinds.contains(.workingTreeDiscard))
        #expect(RulePinning.hardStop(in: action) == .workingTreeDiscard)

        let preview = RulePinning.preview(
            record: pendingRecord(id: "reset-hard-analyzed", action: action),
            polarity: .allow
        )
        #expect(preview.allowedToSave == false)
        #expect(preview.sentence.contains("hard stop"))
        let draft = try decodePinDraft(preview.draft)
        #expect(draft.predicate == nil)
        #expect(preview.draft.contains("gitPush") == false)
    }

    @Test func pendingForcePush_draftIsV2GitPushNotFingerprintV1() throws {
        let host = HookHost.pi
        let session = try #require(SessionID(validating: "sess"))
        let cwd = wd("/tmp/ws")
        let command = ShellCommand(rawValue: "git push --force origin feature")
        let result = EvaluationResult(
            outcome: .deny(
                Deny(
                    ruleID: RuleID(pack: .coreGit, pattern: "push-force-long"),
                    reason: "force-push"
                ),
                matched: nil
            ),
            matchingView: MatchingView(command.rawValue),
            analysis: .git(
                .push(remote: "origin", refspec: "feature", force: .force)
            )
        )
        let action = result.pendingAction(
            host: host,
            session: session,
            cwd: cwd,
            command: command
        )
        #expect(
            action.fingerprint
                == ActionFingerprint.make(host: host, session: session, cwd: cwd, command: command)
        )
        #expect(action.effects.kinds.contains(.remoteSharedBranchMutation))
        #expect(action.fingerprint.rawValue.hasPrefix("shell:git") == false)

        let draft = RulePinning.draft(
            record: pendingRecord(id: "force-push-feature", action: action),
            polarity: .block
        )
        let decoded = try decodePinDraft(draft)
        #expect(decoded.v == 2)
        #expect(decoded.predicate == .gitPush(force: .exactly(.force), branch: "feature"))
        #expect(decoded.fingerprint == nil)
        #expect(draft.contains("gitPush"))
    }

    @Test func pendingForceWithLease_draftPinsExactlyForceWithLease() throws {
        let host = HookHost.pi
        let session = try #require(SessionID(validating: "sess"))
        let cwd = wd("/tmp/ws")
        let command = ShellCommand(rawValue: "git push --force-with-lease origin feature")
        let result = EvaluationResult(
            outcome: .deny(
                Deny(
                    ruleID: RuleID(pack: .coreGit, pattern: "push-force-with-lease"),
                    reason: "force-push with lease"
                ),
                matched: nil
            ),
            matchingView: MatchingView(command.rawValue),
            analysis: .git(
                .push(remote: "origin", refspec: "feature", force: .forceWithLease)
            )
        )
        let action = result.pendingAction(
            host: host,
            session: session,
            cwd: cwd,
            command: command
        )
        let draft = RulePinning.draft(
            record: pendingRecord(id: "force-with-lease-feature", action: action),
            polarity: .block
        )
        let decoded = try decodePinDraft(draft)
        #expect(decoded.v == 2)
        #expect(decoded.predicate == .gitPush(force: .exactly(.forceWithLease), branch: "feature"))
        #expect(decoded.fingerprint == nil)
    }

    @Test func pendingDeleteRemoteRef_isNotGitPushPin() throws {
        let host = HookHost.pi
        let session = try #require(SessionID(validating: "sess"))
        let cwd = wd("/tmp/ws")
        let command = ShellCommand(rawValue: "git push origin :topic")
        let result = EvaluationResult(
            outcome: .deny(
                Deny(
                    ruleID: RuleID(pack: .coreGit, pattern: "push-delete"),
                    reason: "remote ref delete"
                ),
                matched: nil
            ),
            matchingView: MatchingView(command.rawValue),
            analysis: .git(.deleteRemoteRef(remote: "origin", refspec: "topic"))
        )
        let action = result.pendingAction(
            host: host,
            session: session,
            cwd: cwd,
            command: command
        )
        let draft = RulePinning.draft(
            record: pendingRecord(id: "delete-remote-topic", action: action),
            polarity: .block
        )
        let decoded = try decodePinDraft(draft)
        #expect(decoded.predicate == nil)
        #expect(draft.contains("gitPush") == false)
        #expect(action.gitAction == .deleteRemoteRef(remote: "origin", refspec: "topic"))
    }

    @Test func alwaysAllowPreview_pinOkMaySave() {
        let preview = RulePinning.preview(record: pinOkWait(), polarity: .allow)
        #expect(preview.allowedToSave == true)
        #expect(preview.sentence.contains("Always allow"))
        #expect(preview.sentence.contains("git reset") == false)
    }

    @Test func alwaysBlockPreview_hardStopMaySave() throws {
        let preview = RulePinning.preview(
            record: wait(kind: .protectedSharedBranch),
            polarity: .block
        )
        #expect(preview.allowedToSave == true)
        #expect(preview.sentence.contains("Always block force-push to main"))
        let draft = try decodePinDraft(preview.draft)
        #expect(draft.polarity == "block")
        #expect(draft.predicate == .gitPush(force: .exactly(.force), branch: "main"))
    }

    @Test func forcePushMainPreview_allowHardStopIncludesGitPushAndBlocksSave() throws {
        let preview = RulePinning.preview(
            record: wait(kind: .protectedSharedBranch),
            polarity: .allow
        )
        #expect(preview.allowedToSave == false)
        #expect(preview.sentence.contains("hard stop"))
        #expect(preview.sentence.contains("cannot override"))
        let draft = try decodePinDraft(preview.draft)
        #expect(draft.polarity == "allow")
        #expect(draft.predicate == .gitPush(force: .exactly(.force), branch: "main"))
    }

    @Test func nonGitPreview_keepsFingerprintDraftWithoutGitPush() throws {
        let preview = RulePinning.preview(record: pinOkWait(), polarity: .allow)
        let draft = try decodePinDraft(preview.draft)
        #expect(draft.predicate == nil)
        #expect(draft.fingerprint?.isEmpty == false)
        #expect(preview.draft.contains("gitPush") == false)
    }

    @Test func emptyEffectsWithBranchName_keepsFingerprintDraftWithoutGitPush() throws {
        let preview = RulePinning.preview(
            record: wait(
                id: "empty-branch",
                command: "git push --force origin main",
                effects: [],
                branchName: "main"
            ),
            polarity: .block
        )
        let draft = try decodePinDraft(preview.draft)
        #expect(draft.predicate == nil)
        #expect(preview.draft.contains("gitPush") == false)
    }

    @Test func discardWithBranchName_keepsFingerprintDraftWithoutGitPush() throws {
        let preview = RulePinning.preview(
            record: wait(
                id: "switch",
                command: "git checkout main",
                effects: [.workingTreeDiscard],
                branchName: "main"
            ),
            polarity: .block
        )
        let draft = try decodePinDraft(preview.draft)
        #expect(draft.predicate == nil)
        #expect(preview.draft.contains("gitPush") == false)
    }

    @Test func draftBindsIdPolarityAndFingerprint() {
        let record = pinOkWait()
        let allow = RulePinning.draft(record: record, polarity: .allow)
        let block = RulePinning.draft(record: record, polarity: .block)
        #expect(allow != block)
        let other = pendingRecord(id: "other-id", action: record.action)
        #expect(RulePinning.draft(record: other, polarity: .allow) != allow)
    }

    @Test func previewDoesNotWriteAllowlistOrDenylist() throws {
        let root = try isolatedPinDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = RulePinning.preview(record: pinOkWait(), polarity: .allow)
        let snap = AllowlistStore(baseDirectory: root).loadUserSnapshot(workspacePath: nil, now: now)
        #expect(snap.entries.isEmpty)
        #expect(snap.blocked.entries.isEmpty)
        #expect(FileManager.default.fileExists(atPath: RVPolicyPaths.allowlistFile(inConfigDir: root).path) == false)
    }

    @Test func saveAlwaysAllowHardStopWritesNothing() throws {
        let root = try isolatedPinDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = wait(kind: .secretPath)
        let draft = RulePinning.draft(record: record, polarity: .allow)
        let store = RulePinStore(baseDirectory: root)
        #expect(throws: RulePinError.hardStop) {
            try store.save(record: record, polarity: .allow, draft: draft, now: now)
        }
        let snap = AllowlistStore(baseDirectory: root).loadUserSnapshot(workspacePath: nil, now: now)
        #expect(snap.entries.isEmpty)
        #expect(snap.blocked.entries.isEmpty)
    }

    @Test func saveWrongDraftDoesNotWrite() throws {
        let root = try isolatedPinDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = pinOkWait()
        #expect(throws: RulePinError.draftMismatch) {
            try RulePinStore(baseDirectory: root).save(
                record: record,
                polarity: .allow,
                draft: "forged",
                now: now
            )
        }
        let snap = AllowlistStore(baseDirectory: root).loadUserSnapshot(workspacePath: nil, now: now)
        #expect(snap.entries.isEmpty)
    }

    @Test func saveWithoutMatchingViewWritesNothing() throws {
        let root = try isolatedPinDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = wait(
            id: "empty",
            command: "   ",
            effects: [],
            branchName: nil
        )
        let draft = RulePinning.draft(record: record, polarity: .allow)
        #expect(throws: RulePinError.missingMatchingView) {
            try RulePinStore(baseDirectory: root).save(
                record: record,
                polarity: .allow,
                draft: draft,
                now: now
            )
        }
        #expect(throws: RulePinError.missingMatchingView) {
            try RulePinStore(baseDirectory: root).save(
                record: pinOkWait(),
                polarity: .allow,
                draft: RulePinning.draft(record: pinOkWait(), polarity: .allow),
                now: now,
                matchingView: MatchingView("")
            )
        }
        let snap = AllowlistStore(baseDirectory: root).loadUserSnapshot(workspacePath: nil, now: now)
        #expect(snap.entries.isEmpty)
        #expect(snap.blocked.entries.isEmpty)
    }

    @Test func saveFileToolWithoutMatchingViewWritesNothing() throws {
        let root = try isolatedPinDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = pendingRecord(
            id: "file-read",
            action: .file(
                FileAction(
                    fingerprint: ActionFingerprint(rawValue: "file:claude:::read:/tmp/a.md"),
                    file: FileToolAction(kind: .read, path: FileToolPath(rawValue: "/tmp/a.md")),
                    scope: ActionScope(workingDirectory: wd("/tmp/ws"))
                )
            )
        )
        #expect(record.action.supportingCommand == nil)
        #expect(RulePinning.hardStop(in: record.action) == nil)
        let draft = RulePinning.draft(record: record, polarity: .allow)
        #expect(throws: RulePinError.missingMatchingView) {
            try RulePinStore(baseDirectory: root).save(
                record: record,
                polarity: .allow,
                draft: draft,
                now: now
            )
        }
        let snap = AllowlistStore(baseDirectory: root).loadUserSnapshot(workspacePath: nil, now: now)
        #expect(snap.entries.isEmpty)
        #expect(snap.blocked.entries.isEmpty)
        #expect(try TypedRuleStore(baseDirectory: root).loadMachine(now: Date()).isEmpty)
    }

    @Test func savePinsCallerMatchingView() throws {
        let root = try isolatedPinDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = wait(
            id: "wrap",
            command: "sudo git reset --hard",
            effects: [],
            branchName: nil
        )
        let draft = RulePinning.draft(record: record, polarity: .allow)
        _ = try RulePinStore(baseDirectory: root).save(
            record: record,
            polarity: .allow,
            draft: draft,
            now: now,
            matchingView: MatchingView("git reset --hard")
        )
        let snap = AllowlistStore(baseDirectory: root).loadUserSnapshot(workspacePath: nil, now: now)
        #expect(snap.matches(ruleID: nil, matchingView: "git reset --hard", now: now))
        #expect(snap.matches(ruleID: nil, matchingView: "sudo git reset --hard", now: now) == false)
    }

    @Test func saveAlwaysAllowPinsExactCommandIdempotently() throws {
        let root = try isolatedPinDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = pinOkWait()
        let draft = RulePinning.draft(record: record, polarity: .allow)
        let store = RulePinStore(baseDirectory: root)
        let first = try store.save(
            record: record,
            polarity: .allow,
            draft: draft,
            now: now,
            matchingView: MatchingView("git reset --hard")
        )
        let second = try store.save(
            record: record,
            polarity: .allow,
            draft: draft,
            now: now,
            matchingView: MatchingView("git reset --hard")
        )
        #expect(first.ruleID == second.ruleID)
        #expect(first.ruleID.pack.rawValue == "pin.allow")
        let snap = AllowlistStore(baseDirectory: root).loadUserSnapshot(workspacePath: nil, now: now)
        #expect(snap.entries.count == 1)
        #expect(snap.matches(ruleID: nil, matchingView: "git reset --hard", now: now))
        let denied = resetHardDeny()
        let gated = PolicyGate.decision(
            for: denied,
            cwd: wd("/tmp/ws"),
            allowlist: snap,
            grant: .none,
            now: now
        )
        #expect(gated.override == .allowlist)
        #expect(gated.result.decision == .allow)
    }

    @Test func saveAlwaysBlockPinsAndBeatsAllowlist() throws {
        let root = try isolatedPinDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = pinOkWait()
        let draft = RulePinning.draft(record: record, polarity: .block)
        _ = try RulePinStore(baseDirectory: root).save(
            record: record,
            polarity: .block,
            draft: draft,
            now: now,
            matchingView: MatchingView("git reset --hard")
        )
        try AllowlistStore(baseDirectory: root).pin(
            AllowlistEntry(
                selector: .exactCommand("git reset --hard"),
                reason: "later allow",
                addedAt: now
            )
        )
        let snap = AllowlistStore(baseDirectory: root).loadUserSnapshot(workspacePath: nil, now: now)
        #expect(snap.blocked.matches("git reset --hard"))
        #expect(snap.matches(ruleID: nil, matchingView: "git reset --hard", now: now) == false)
        let gated = PolicyGate.decision(
            for: resetHardDeny(),
            cwd: wd("/tmp/ws"),
            allowlist: snap,
            grant: .none,
            now: now
        )
        #expect(gated.override == .none)
        guard case .deny = gated.result.decision else {
            Issue.record("Always-block must keep the deny")
            return
        }
    }

    @Test func policyGateDoesNotHonorAllowlistOnProtectedPathDeny() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let deny = EvaluationResult(
            outcome: .deny(
                ActionPolicyEngine.Builtin.protectedPath,
                matched: nil
            ),
            matchingView: "rm ~/.ssh/config"
        )
        let allowlist = AllowlistSnapshot(entries: [
            AllowlistEntry(
                selector: .exactCommand("rm ~/.ssh/config"),
                reason: "nope",
                addedAt: now
            ),
            AllowlistEntry(
                selector: .rule(ActionPolicyEngine.Builtin.protectedPath.ruleID),
                reason: "nope-rule",
                addedAt: now
            ),
        ])
        let gated = PolicyGate.decision(
            for: deny,
            cwd: wd("/tmp/ws"),
            allowlist: allowlist,
            grant: .none,
            now: now
        )
        #expect(gated.override == .none)
        guard case .deny(let kept) = gated.result.decision else {
            Issue.record("protected-path deny must stay a hard stop")
            return
        }
        #expect(kept.ruleID == ActionPolicyEngine.Builtin.protectedPath.ruleID)
    }

    @Test func policyGateDoesNotHonorAllowlistOnUnwrapLimitedDeny() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let deny = EvaluationResult(
            outcome: .deny(
                ActionPolicyEngine.Builtin.unwrapLimited,
                matched: nil
            ),
            matchingView: "bash -c git reset --hard",
            analysis: .unwrapLimited.wrapping([.bash])
        )
        let allowlist = AllowlistSnapshot(entries: [
            AllowlistEntry(
                selector: .exactCommand("bash -c git reset --hard"),
                reason: "nope",
                addedAt: now
            ),
            AllowlistEntry(
                selector: .rule(ActionPolicyEngine.Builtin.unwrapLimited.ruleID),
                reason: "nope-rule",
                addedAt: now
            ),
        ])
        let gated = PolicyGate.decision(
            for: deny,
            cwd: wd("/tmp/ws"),
            allowlist: allowlist,
            grant: .none,
            now: now
        )
        #expect(gated.override == .none)
        guard case .deny(let kept) = gated.result.decision else {
            Issue.record("unwrap-limited deny must stay a hard stop")
            return
        }
        #expect(kept.ruleID == ActionPolicyEngine.Builtin.unwrapLimited.ruleID)
    }

    @Test func policyGateDoesNotHonorAllowOnceOnUnwrapLimitedDeny() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let deny = EvaluationResult(
            outcome: .deny(
                ActionPolicyEngine.Builtin.unwrapLimited,
                matched: nil
            ),
            matchingView: "bash -c git reset --hard",
            analysis: .unwrapLimited.wrapping([.bash])
        )
        let gated = PolicyGate.decision(
            for: deny,
            cwd: wd("/tmp/ws"),
            allowlist: .empty,
            grant: .pending,
            now: now
        )
        #expect(gated.override == .none)
        guard case .deny = gated.result.decision else {
            Issue.record("unwrap-limited deny must stay a hard stop")
            return
        }
    }

    @Test func policyGateDoesNotHonorAllowlistOnPackFloorProtectedPathDeny() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let packDeny = Deny(
            ruleID: RuleID(pack: .coreFilesystem, pattern: "redirect-truncate-root-home"),
            reason: "Redirect truncate to home path"
        )
        let deny = EvaluationResult(
            outcome: .deny(packDeny, matched: nil),
            matchingView: "echo leaked > ~/.ssh/config",
            analysis: .filesystem(
                .overwrite(
                    targets: [
                        FilesystemTarget(
                            apparent: "~/.ssh/config",
                            canonical: "/home/.ssh/config",
                            scope: .protectedPath(
                                SecretPathMatch(pattern: "home-ssh", category: .ssh)
                            ),
                            kind: .unknown
                        ),
                    ]
                )
            )
        )
        let allowlist = AllowlistSnapshot(entries: [
            AllowlistEntry(
                selector: .exactCommand("echo leaked > ~/.ssh/config"),
                reason: "nope",
                addedAt: now
            ),
            AllowlistEntry(
                selector: .rule(packDeny.ruleID),
                reason: "nope-rule",
                addedAt: now
            ),
        ])
        let gated = PolicyGate.decision(
            for: deny,
            cwd: wd("/tmp/ws"),
            allowlist: allowlist,
            grant: .none,
            now: now
        )
        #expect(gated.override == .none)
        guard case .deny(let kept) = gated.result.decision else {
            Issue.record("pack-floor protected-path deny must stay a hard stop")
            return
        }
        #expect(kept.ruleID == packDeny.ruleID)
    }

    @Test func policyGateDoesNotHonorAllowlistOnSecretDeny() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let deny = EvaluationResult(
            outcome: .deny(
                Deny(
                    ruleID: RuleID(pack: .coreSecrets, pattern: "env"),
                    reason: "Access to a sensitive path is not allowed."
                ),
                matched: nil
            ),
            matchingView: "cat .env"
        )
        let allowlist = AllowlistSnapshot(entries: [
            AllowlistEntry(selector: .exactCommand("cat .env"), reason: "nope", addedAt: now),
        ])
        let gated = PolicyGate.decision(
            for: deny,
            cwd: wd("/tmp/ws"),
            allowlist: allowlist,
            grant: .none,
            now: now
        )
        #expect(gated.override == .none)
        guard case .deny = gated.result.decision else {
            Issue.record("secret-path deny must stay a hard stop")
            return
        }
    }

    private func pinOkWait() -> PendingApproval {
        wait(
            id: "pin-ok",
            command: "git reset --hard",
            effects: [],
            branchName: nil
        )
    }

    private func pendingRecord(id: String, action: ProposedAction) -> PendingApproval {
        PendingApproval(
            id: ApprovalID(rawValue: id),
            identity: ApprovalIdentity(
                session: SessionID(validating: "sess")!,
                agent: .pi
            ),
            action: action,
            reason: .hostAsk,
            continuation: .hostNative,
            timeoutPolicy: .keepWaiting,
            createdAt: now,
            expiresAt: now.addingTimeInterval(3600),
            state: .awaitingHuman
        )
    }

    private func wait(kind: RuleHardStopKind) -> PendingApproval {
        switch kind {
        case .secretPath:
            return wait(
                id: "secret",
                command: "cat .env",
                effects: [.filesystemRead],
                branchName: nil,
                path: ".env",
                scope: .insideRepository
            )
        case .protectedPath:
            return wait(
                id: "protected",
                command: "rm ~/.ssh/config",
                effects: [.filesystemDelete, .protectedPathMutation],
                branchName: nil,
                path: "/home/.ssh/config",
                scope: .protectedPath(SecretPathMatch(pattern: "home-ssh", category: .ssh))
            )
        case .protectedSharedBranch:
            return wait(
                id: "shared",
                command: "git push --force origin main",
                effects: [.remoteSharedBranchMutation],
                branchName: "main",
                gitAction: .push(remote: "origin", refspec: "main", force: .force)
            )
        case .workingTreeDiscard:
            return wait(
                id: "discard",
                command: "git checkout -- .",
                effects: [.workingTreeDiscard],
                branchName: nil
            )
        case .outsideRepository:
            return wait(
                id: "outside",
                command: "rm ../outside-file",
                effects: [.filesystemDelete, .outsideRepositoryMutation],
                branchName: nil,
                path: "/tmp/outside-file",
                scope: .outsideRepository
            )
        case .unresolvedPath:
            return wait(
                id: "unresolved",
                command: "rm gone",
                effects: [.filesystemDelete, .unresolvedFilesystem],
                branchName: nil,
                path: "/gone/file",
                scope: .unknown
            )
        case .unwrapLimited:
            return wait(
                id: "unwrap",
                command: "bash -c git reset --hard",
                effects: [],
                branchName: nil
            )
        case .forbiddenHTTPDestination:
            return PendingApproval(
                id: ApprovalID(rawValue: "http"),
                identity: ApprovalIdentity(session: SessionID(validating: "sess")!, agent: .pi),
                action: .http(forbiddenHTTPAction()),
                reason: .hostAsk,
                continuation: .hostNative,
                timeoutPolicy: .keepWaiting,
                createdAt: now,
                expiresAt: now.addingTimeInterval(3600),
                state: .awaitingHuman
            )
        }
    }

    private func forbiddenHTTPAction() -> HTTPAction {
        let workspace = WorkingDirectory(validating: "/tmp/rv-http")!
        let session = RuntimeSession(
            id: RuntimeSessionID(),
            workspaceSessionID: WorkspaceSessionID(),
            host: .opencode,
            workspace: workspace,
            backend: .seatbelt,
            startedAt: Date(timeIntervalSince1970: 0),
            child: nil
        )
        let subject = RuntimeAdmissionSubject(session: session, policyWorkspace: workspace)
        let canonical = try! canonicalizeHTTP(method: "GET", url: "https://127.0.0.1/").get()
        return makeRuntimeHTTPAction(subject: subject, canonical: canonical, resolved: .empty)!
    }

    @Test func forbiddenHTTPHardStop_isNotProtectedSharedBranch() {
        let stop = RulePinning.hardStop(in: wait(kind: .forbiddenHTTPDestination).action)
        #expect(stop != .protectedSharedBranch)
        #expect(stop == .forbiddenHTTPDestination)
        let preview = RulePinning.preview(
            record: wait(kind: .forbiddenHTTPDestination),
            polarity: .allow
        )
        #expect(preview.sentence.contains("forbidden HTTP destination"))
        #expect(preview.sentence.contains("shared branch") == false)
    }

    private func wait(
        id: String,
        command: String,
        effects: [ActionEffectKind],
        branchName: String?,
        path: String? = nil,
        scope: FilesystemScope? = nil,
        gitAction: GitAction? = nil
    ) -> PendingApproval {
        PendingApproval(
            id: ApprovalID(rawValue: id),
            identity: ApprovalIdentity(
                session: SessionID(validating: "sess")!,
                agent: .pi
            ),
            action: .shell(
                shellAction(
                    id: id,
                    command: command,
                    effects: effects,
                    branchName: branchName,
                    path: path,
                    scope: scope,
                    gitAction: gitAction
                )
            ),
            reason: .hostAsk,
            continuation: .hostNative,
            timeoutPolicy: .keepWaiting,
            createdAt: now,
            expiresAt: now.addingTimeInterval(3600),
            state: .awaitingHuman
        )
    }

    /// Analyzed subjects derive their bag. Effect-only waits keep the stored bag.
    private func shellAction(
        id: String,
        command: String,
        effects: [ActionEffectKind],
        branchName: String?,
        path: String?,
        scope: FilesystemScope?,
        gitAction: GitAction?
    ) -> ShellAction {
        let fingerprint = ActionFingerprint(rawValue: "fp-\(id)")
        let actionScope = ActionScope(workingDirectory: wd("/tmp/ws"))
        let supportingCommand = ShellCommand(rawValue: command)
        if let gitAction {
            return ShellAction.analyzed(
                AnalyzedShell(
                    fingerprint: fingerprint,
                    scope: actionScope,
                    supportingCommand: supportingCommand,
                    analysis: .git(gitAction)
                )
            )
        }
        return ShellAction.effectOnly(
            EffectShell(
                fingerprint: fingerprint,
                effects: ActionEffects(kinds: effects),
                resources: ActionResources(
                    remoteName: "origin",
                    branchName: branchName,
                    path: path,
                    filesystemScope: scope
                ),
                scope: actionScope,
                supportingCommand: supportingCommand
            )
        )
    }
}

private func resetHardDeny() -> EvaluationResult {
    EvaluationResult(
        outcome: .deny(
            Deny(
                ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                reason: "git reset --hard destroys uncommitted changes"
            ),
            matched: nil
        ),
        matchingView: "git reset --hard"
    )
}

private struct PinDraftBody: Decodable {
    var polarity: String
    var predicate: PolicyPredicate?
    var fingerprint: String?
    var id: String?
    var v: Int
}

private func decodePinDraft(_ draft: String) throws -> PinDraftBody {
    let data = try #require(draft.data(using: .utf8))
    return try JSONDecoder().decode(PinDraftBody.self, from: data)
}

private func isolatedPinDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-rule-pin-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}
