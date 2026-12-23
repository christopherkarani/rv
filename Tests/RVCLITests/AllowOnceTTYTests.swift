import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVEngine
import RVIPC
@testable import RVPolicy
@testable import RVCLI
import RVHistory
import Synchronization

struct AllowOnceTTYTests {
    @Test func nonTTYMintRefuses() async throws {
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: false, stdoutIsTTY: false, ci: false)
        await #expect(throws: AllowOnceError.ttyRequired) {
            try await AllowOnceCLI.mint(
                command: ShellCommand(rawValue: "git reset --hard"),
                cwd: wd("/tmp/a"),
                tty: tty,
                robot: false,
                store: store,
                now: now,
                client: noRvd(store)
            )
        }
        #expect(
            FileManager.default.fileExists(
                atPath: RVPolicyPaths.allowOnceFile(inConfigDir: store.baseDirectory).path
            ) == false
        )
    }

    @Test func ciRedeemRefuses() async throws {
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ok = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let code = try await store.mint(
            matchingView: "git reset --hard",
            cwd: wd("/tmp/a"),
            ruleID: nil,
            tty: ok,
            now: now
        )
        let ci = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: true)
        await #expect(throws: AllowOnceError.ttyRequired) {
            try await AllowOnceCLI.redeem(
                code: code.rawValue,
                tty: ci,
                robot: false,
                store: store,
                now: now
            )
        }
    }

    @Test func redeemWithoutDaemonFailsClosedAndKeepsPending() async throws {
        // Step 8B.1: no daemon reachable means no attestation, no flip,
        // no grant. The pending row stays live so the human can retry
        // once rvd is up; the gate denies throughout.
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let code = try await store.mint(
            matchingView: "git reset --hard", cwd: wd("/tmp/a"), ruleID: nil, tty: tty, now: now)
        await #expect(throws: AllowOnceAttestError.serviceUnavailable) {
            try await withCLIProcess(ownerAuthOutcome: .authenticated) {
                try await AllowOnceCLI.redeem(
                    code: code.rawValue,
                    tty: tty,
                    robot: false,
                    store: store,
                    now: now,
                    client: noRvd(store)
                )
            }
        }
        #expect((await store.list(now: now)).contains { $0.kind == .pending })
        let denied = EvaluationResult(
            outcome: .deny(
                Deny(
                    ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                    reason: "git reset --hard destroys uncommitted changes"
                ),
                matched: nil
            ),
            matchingView: "git reset --hard"
        )
        let gated = await PolicyGate.consumingGrant(
            for: denied,
            cwd: wd("/tmp/a"),
            grants: EphemeralAllowOnceTable(),
            now: now
        )
        #expect(gated.override == .none)
        guard case .deny = gated.result.decision else {
            Issue.record("gate must deny with no daemon attestation")
            return
        }
    }

    @Test func mintWithoutAuthenticationRefuses() async throws {
        // No seamed outcome: the tripwire fails closed before the store.
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        await #expect(throws: AllowOnceAuthError.required) {
            try await withCLIProcess {
                try await AllowOnceCLI.mint(
                    command: ShellCommand(rawValue: "git reset --hard"),
                    cwd: wd("/tmp/a"),
                    tty: tty,
                    robot: false,
                    store: store,
                    now: now,
                    client: noRvd(store)
                )
            }
        }
        #expect(await store.list(now: now).isEmpty)
    }

    @Test func redeemDeniedAuthenticationThrowsBeforeAttest() async throws {
        // Failed/cancelled LA throws at the tripwire: no attestation is
        // attempted, no flip happens, the pending row stays live.
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let code = try await store.mint(
            matchingView: "git reset --hard", cwd: wd("/tmp/a"), ruleID: nil, tty: tty, now: now)
        for outcome in [UIAuthenticationOutcome.failed, .cancelled, .timedOut] {
            await #expect(throws: AllowOnceAuthError.required) {
                try await withCLIProcess(ownerAuthOutcome: outcome) {
                    try await AllowOnceCLI.redeem(
                        code: code.rawValue,
                        tty: tty,
                        robot: false,
                        store: store,
                        now: now
                    )
                }
            }
        }
        #expect((await store.list(now: now)).contains { $0.kind == .pending })
    }

    @Test func robotMintRefused() async throws {
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        await #expect(throws: AllowOnceError.robotRefused) {
            try await AllowOnceCLI.mint(
                command: ShellCommand(rawValue: "git reset --hard"),
                cwd: wd("/tmp/a"),
                tty: tty,
                robot: true,
                store: store,
                now: now,
                client: noRvd(store)
            )
        }
    }

    @Test func mintRefusesPinnedCommandBeforeAuthentication() async throws {
        // M-33 manual-mint gate: a pinned deny refuses BEFORE the LA
        // tripwire and writes nothing. No seamed auth outcome: any LA
        // attempt throws .required, so .notUnlockable proves the gate
        // runs first.
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let pinned = EvaluationResult(
            outcome: .deny(
                Deny(
                    ruleID: RuleID(pack: .coreSecrets, pattern: "secret-path"),
                    reason: "reads a secret path"
                ),
                matched: nil
            ),
            matchingView: "cat ~/.ssh/id_rsa"
        )
        await #expect(throws: AllowOnceError.notUnlockable) {
            try await withCLIProcess {
                _ = try await AllowOnceCLI.mint(
                    command: ShellCommand(rawValue: "cat ~/.ssh/id_rsa"),
                    cwd: wd("/tmp/a"),
                    tty: tty,
                    robot: false,
                    store: store,
                    now: now,
                    client: noRvd(store),
                    peek: { _, _ in pinned }
                )
            }
        }
        #expect(await store.list(now: now).isEmpty)
    }

    @Test func mintProceedsWhenPeekIsUncertain() async throws {
        // M-33: only a definite pinned deny refuses. Indeterminate
        // (evaluation uncertainty) proceeds to the ceremony.
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let uncertain = EvaluationResult(
            outcome: .indeterminate(.commandTooLarge),
            matchingView: "git reset --hard"
        )
        let (transport, client) = scriptedRvd([.mintAllowOnce(MintAllowOnceReply(code: "abc123"))], store: store)
        let code = try await withCLIProcess(ownerAuthOutcome: .authenticated) {
            try await AllowOnceCLI.mint(
                command: ShellCommand(rawValue: "git reset --hard"),
                cwd: wd("/tmp/a"),
                tty: tty,
                robot: false,
                store: store,
                now: now,
                client: client,
                peek: { _, _ in uncertain }
            )
        }
        #expect(code.rawValue == "abc123")
        #expect(transport.sendCount == 1)
    }

    @Test func mintRefusesLivePinnedCommand() async throws {
        // M-33: the default (nil-seam) live peek flags a real pinned
        // command — core.secrets denies no grant can unlock — so manual
        // mint refuses without reaching LA (no seamed auth outcome) and
        // writes nothing. Day-one door, no HOME: hermetic.
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        await #expect(throws: AllowOnceError.notUnlockable) {
            try await withCLIProcess {
                _ = try await AllowOnceCLI.mint(
                    command: ShellCommand(rawValue: "cat ~/.ssh/id_rsa"),
                    cwd: wd("/tmp/a"),
                    tty: tty,
                    robot: false,
                    store: store,
                    now: now,
                    client: noRvd(store)
                )
            }
        }
        #expect(await store.list(now: now).isEmpty)
    }

    @Test func redemptionGateRejectsCwdSwapUnderIdenticalFingerprint() async throws {
        // 8B.1 review H2: the post-LA recheck must compare the full row,
        // not just the fingerprint. A same-user file swap that preserves
        // the action hash but redirects cwd must read as changed.
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let code = try await store.mint(
            matchingView: "git reset --hard",
            cwd: wd("/tmp/a"),
            ruleID: nil,
            tty: tty,
            now: now
        )
        let reviewed = try #require(await store.validatePending(code: code.rawValue, now: now))
        #expect(AllowOnceCLI.redemptionUnchanged(before: reviewed, after: reviewed))

        var cwdSwapped = reviewed
        cwdSwapped.row.cwd = wd("/tmp/victim")
        #expect(AllowOnceCLI.redemptionUnchanged(before: reviewed, after: cwdSwapped) == false)

        let actionSwapped = (
            row: reviewed.row, fingerprint: String(repeating: "0", count: 64),
            payloadDigest: reviewed.payloadDigest
        )
        #expect(AllowOnceCLI.redemptionUnchanged(before: reviewed, after: actionSwapped) == false)
    }

    @Test func redeemUnknownCodeFailsWithoutAuthentication() async throws {
        // 8B.1 review finding 8: no seamed auth outcome means any LA
        // attempt throws .required. Unknown codes must report unknownCode
        // instead, proving LA never fired for garbage.
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        await #expect(throws: AllowOnceError.unknownCode) {
            try await withCLIProcess(stdinIsTTY: true, stdoutIsTTY: true) {
                try await AllowOnceCLI.redeem(
                    code: "abc123",
                    tty: tty,
                    robot: false,
                    store: store,
                    now: now
                )
            }
        }
    }

    @Test func mintSendsTheExactCommandToRvdAndWritesNothingItself() async throws {
        // rvd mints, binds the invocation prefix and writes the pending
        // row; the CLI sends the exact typed text and keeps no local copy.
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let (transport, client) = scriptedRvd([.mintAllowOnce(MintAllowOnceReply(code: "abc123"))], store: store)
        let code = try await withCLIProcess(ownerAuthOutcome: .authenticated) {
            try await AllowOnceCLI.mint(
                command: ShellCommand(rawValue: "sudo -u deploy git reset --hard"),
                cwd: wd("/tmp/a"),
                tty: tty,
                robot: false,
                store: store,
                now: now,
                client: client,
                peek: { _, _ in EvaluationResult(outcome: .plain, matchingView: "git reset --hard") }
            )
        }
        #expect(code.rawValue == "abc123")
        let sent = try sentMints(transport)
        #expect(sent.map(\.command) == ["sudo -u deploy git reset --hard"])
        #expect(sent.map(\.cwd) == [wd("/tmp/a")])
        #expect(sent.map(\.ownerProof) == [nil])
        #expect(await store.list(now: now).isEmpty)
    }

    @Test func mintWithoutRvdFailsWithoutALocalCode() async throws {
        // A code rvd did not issue can never be redeemed, so there is no
        // local fallback.
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        await #expect(throws: AllowOnceAttestError.serviceUnavailable) {
            try await withCLIProcess(ownerAuthOutcome: .authenticated) {
                try await AllowOnceCLI.mint(
                    command: ShellCommand(rawValue: "git reset --hard"), cwd: wd("/tmp/a"), tty: tty,
                    robot: false, store: store, now: now, client: noRvd(store),
                    peek: { _, _ in EvaluationResult(outcome: .plain, matchingView: "git reset --hard") })
            }
        }
        #expect(await store.list(now: now).isEmpty)
        #expect(AllowOnceCLI.mintServiceUnavailableMessage.contains("nothing was minted"))
    }

    @Test func mintLinuxShowsRvdsDescriptionThenSendsThePassword() async throws {
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let described = "pre-arm a code to allow once \"git reset --hard\" in /tmp/a"
        let (transport, client) = scriptedRvd([
            .mintAllowOnce(MintAllowOnceReply(
                ownerCheck: ConfirmOwnerActionReply(outcome: .proofRequired), promptText: described)),
            .mintAllowOnce(MintAllowOnceReply(code: "abc123")),
        ], store: store)
        let shown = ShownReasons()
        let code = try await withCLIProcess(ownerAuthOutcome: .authenticated) {
            try await AllowOnceCLI.mint(
                command: ShellCommand(rawValue: "git reset --hard"), cwd: wd("/tmp/a"), tty: tty,
                robot: false, store: store, now: now, client: client,
                peek: { _, _ in EvaluationResult(outcome: .plain, matchingView: "git reset --hard") },
                readOwnerProof: { reason in
                    shown.reasons.withLock { $0.append(reason) }
                    return OwnerProof(password: "pw")
                })
        }
        #expect(code.rawValue == "abc123")
        #expect(shown.reasons.withLock { $0 } == [described])
        #expect(try sentMints(transport).map(\.ownerProof) == [nil, OwnerProof(password: "pw")])
    }

    @Test func mintRefusalsFromRvdMintNothing() async throws {
        let cases: [(IPCResult, AllowOnceAttestError?, AllowOnceError?)] = [
            (.mintAllowOnce(MintAllowOnceReply(
                ownerCheck: ConfirmOwnerActionReply(outcome: .unavailable), notShowable: true)), .notShowable, nil),
            (.mintAllowOnce(MintAllowOnceReply(alreadyPending: true)), nil, .alreadyPending),
            (.mintAllowOnce(MintAllowOnceReply(ownerCheck: ConfirmOwnerActionReply(outcome: .declined))),
             .notApproved(ConfirmOwnerActionReply(outcome: .declined)), nil),
            // G1: an approval rvd could not record mints nothing.
            (.mintAllowOnce(MintAllowOnceReply(ownerCheck: ConfirmOwnerActionReply(outcome: .auditUnwritable))),
             .notApproved(ConfirmOwnerActionReply(outcome: .auditUnwritable)), nil),
            (.mintAllowOnce(MintAllowOnceReply(code: "not-a-code")), .serviceDenied, nil),
            (.mintAllowOnce(MintAllowOnceReply()), .serviceDenied, nil),
            (.error(.authorizationDenied), .serviceDenied, nil),
            (.error(.unknownMethod), .serviceDenied, nil),
        ]
        for (reply, attestError, storeError) in cases {
            let store = try isolatedStore()
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
            let (_, client) = scriptedRvd([reply], store: store)
            do {
                _ = try await withCLIProcess(ownerAuthOutcome: .authenticated) {
                    try await AllowOnceCLI.mint(
                        command: ShellCommand(rawValue: "git reset --hard"), cwd: wd("/tmp/a"), tty: tty,
                        robot: false, store: store, now: now, client: client,
                        peek: { _, _ in EvaluationResult(outcome: .plain, matchingView: "git reset --hard") })
                }
                Issue.record("\(reply) must not hand out a code")
            } catch let error as AllowOnceAttestError {
                #expect(error == attestError, "\(reply)")
            } catch let error as AllowOnceError {
                #expect(error == storeError, "\(reply)")
            }
            #expect(await store.list(now: now).isEmpty)
        }
    }

    @Test func anUnrecordedPreArmNamesTheAuditLog() {
        let text = AllowOnceCLI.mintNotApprovedMessage(ConfirmOwnerActionReply(outcome: .auditUnwritable))
        #expect(text.contains("audit.jsonl"))
        #expect(text.contains("nothing was minted"))
    }

    @Test func theMintedMessageSaysTheCodeDiesWithRvd() {
        let text = AllowOnceCLI.mintedMessage(code: "abc123")
        #expect(text.hasPrefix("allow-once code: abc123\nrv unlock abc123\n"))
        #expect(text.contains("lost if rvd restarts"))
        #expect(text.contains("24 hours"))
    }

    @Test func mintThrottlesPastLAPromptBudget() async throws {
        // M5: an exhausted budget fails closed before LA fires (the
        // authenticated seam would succeed, so throttled proves the
        // budget — not LA — refused).
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        for _ in 0..<AllowOnceStore.maxLAPromptsPerWindow {
            #expect(await store.reserveLAPrompt(now: now))
        }
        await #expect(throws: AllowOnceAuthError.throttled) {
            try await withCLIProcess(ownerAuthOutcome: .authenticated) {
                try await AllowOnceCLI.mint(
                    command: ShellCommand(rawValue: "git reset --hard"),
                    cwd: wd("/tmp/a"),
                    tty: tty,
                    robot: false,
                    store: store,
                    now: now,
                    client: noRvd(store)
                )
            }
        }
    }

    @Test func redeemThrottlesPastLAPromptBudget() async throws {
        let store = try isolatedStore()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let code = try await store.mint(
            matchingView: "git reset --hard", cwd: wd("/tmp/a"), ruleID: nil, tty: tty, now: now)
        for _ in 0..<AllowOnceStore.maxLAPromptsPerWindow {
            #expect(await store.reserveLAPrompt(now: now))
        }
        await #expect(throws: AllowOnceAuthError.throttled) {
            try await withCLIProcess(ownerAuthOutcome: .authenticated) {
                try await AllowOnceCLI.redeem(
                    code: code.rawValue,
                    tty: tty,
                    robot: false,
                    store: store,
                    now: now
                )
            }
        }
        // The throttled redeem prompted nothing and flipped nothing.
        #expect((await store.list(now: now)).contains { $0.kind == .pending })
    }
}

struct AllowlistCommandTests {
    @Test func mutationRefusesWithoutTTY() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-allowlist-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = AllowlistStore(baseDirectory: root)
        let tty = TTYCapability(stdinIsTTY: false, stdoutIsTTY: true, ci: false)
        let ruleID = try #require(RuleID(rawValue: "core.git:reset-hard"))
        #expect(throws: AllowOnceError.ttyRequired) {
            try store.add(
                AllowlistEntry(selector: .rule(ruleID), reason: "ci", addedAt: Date()),
                tty: tty
            )
        }
        #expect(
            FileManager.default.fileExists(
                atPath: RVPolicyPaths.allowlistFile(inConfigDir: root).path
            ) == false
        )
    }

    @Test func listValidateAllowedWithoutTTY() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-allowlist-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = AllowlistStore(baseDirectory: root)
        #expect(store.loadForValidate(workspacePath: nil) == .missing)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let ruleID = try #require(RuleID(rawValue: "core.git:reset-hard"))
        try store.add(
            AllowlistEntry(selector: .rule(ruleID), reason: "ci", addedAt: Date()),
            tty: tty
        )
        guard case .ok(let entries) = store.loadForValidate(workspacePath: nil) else {
            Issue.record("validate should succeed")
            return
        }
        #expect(entries.count == 1)
    }

    @Test func removeMatchesNormalizedExactCommandAlias() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-allowlist-cli-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = AllowlistStore(baseDirectory: root)
        let tty = TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        let normalized = MatchingView("rm -rf ./build")
        try store.add(
            AllowlistEntry(selector: .exactCommand(normalized), reason: "build", addedAt: Date()),
            tty: tty
        )
        let removed = try store.remove(
            matching: "sudo rm -rf ./build",
            tty: tty,
            exactCommandAliases: [normalized.rawValue],
            by: .notAsked
        )
        #expect(removed == 1)
        #expect(store.loadForValidate(workspacePath: nil) == .ok([]))
    }
}

struct CommandRunAllowlistTests {
    @Test func evaluateCommandHonorsAllowlistFromStoreDirectory() async throws {
        let root = try isolatedAllowOnceDirectory()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ruleID = try #require(RuleID(rawValue: "core.git:reset-hard"))
        try AllowlistStore(baseDirectory: root).add(
            AllowlistEntry(selector: .rule(ruleID), reason: "ci", addedAt: now),
            tty: TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        )
        let result = await CommandRun.evaluateCommand(
            "git reset --hard",
            cwd: wd("/tmp/ws"),
            store: AllowOnceStore(baseDirectory: root),
            now: now,
            home: try isolatedHome()
        )
        #expect(result.decision == .allow)
    }

    @Test func inProcessServiceClientHonorsAllowlistFromStoreDirectory() async throws {
        let root = try isolatedAllowOnceDirectory()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ruleID = try #require(RuleID(rawValue: "core.git:reset-hard"))
        try AllowlistStore(baseDirectory: root).add(
            AllowlistEntry(selector: .rule(ruleID), reason: "ci", addedAt: now),
            tty: TTYCapability(stdinIsTTY: true, stdoutIsTTY: true, ci: false)
        )
        let client = ServiceClient(
            transport: nil,
            allowOnceDirectory: root,
            home: try isolatedHome(),
            clock: { now }
        )
        let reply = await client.evaluate(
            command: ShellCommand(rawValue: "git reset --hard"),
            cwd: wd("/tmp/ws")
        )
        #expect(reply.result.decision == .allow)
    }
}

struct OperatorHomeStoreTests {
    @Test func allowOnceCLI_emptyHOME_isAbsence() {
        #expect(AllowOnceCLI.home(from: [:]) == nil)
        #expect(AllowOnceCLI.home(from: ["HOME": ""]) == nil)
        #expect(throws: ExitCode(1)) {
            try AllowOnceCLI.requireHome(from: [:])
        }
        #expect(throws: ExitCode(1)) {
            try AllowOnceCLI.requireHome(from: ["HOME": ""])
        }
    }

    @Test func allowOnceCLI_store_usesConfigDirNotSharedFallback() throws {
        let home = try #require(HomeDirectory(validating: "/tmp/rv-allow-once-home-\(UUID().uuidString)"))
        let store = AllowOnceCLI.store(home: home)
        #expect(store.baseDirectory == RVPolicyPaths.configDirectory(home: home))
        #expect(store.baseDirectory.path.contains("rv-allow-once-nohome") == false)
    }

    @Test(arguments: [[:], ["HOME": ""]])
    func allowlistCLI_emptyHOME_isAbsence(environment: [String: String]) async throws {
        try await withCLIProcess(environment: environment) {
            #expect(World.current().home == nil)
            #expect(throws: Stop.homeMissing) { try World.current().requireHome() }
            let list = try AllowlistList.parse([])
            await #expect(throws: ExitCode(1)) { try await list.run() }
        }
    }

    @Test func allowlistCLI_store_usesConfigDirNotSharedFallback() throws {
        let home = try #require(HomeDirectory(validating: "/tmp/rv-allowlist-home-\(UUID().uuidString)"))
        let store = AllowlistCLI.store(home: home)
        #expect(store.baseDirectory == RVPolicyPaths.configDirectory(home: home))
        #expect(store.baseDirectory.path.contains("rv-allowlist-nohome") == false)
    }

    @Test func commandInvocation_nilHome_usesUniqueEphemeralNotSharedFallback() {
        let first = CommandInvocation.allowOnceStore(home: nil)
        let second = CommandInvocation.allowOnceStore(home: nil)
        #expect(first.baseDirectory.path.contains("rv-allow-once-nohome") == false)
        #expect(second.baseDirectory.path.contains("rv-allow-once-nohome") == false)
        #expect(first.baseDirectory != second.baseDirectory)
    }
}

/// No rvd: mint and redeem must fail closed, never reach a live daemon.
private func noRvd(_ store: AllowOnceStore) -> ServiceClient {
    ServiceClient(transport: nil, allowOnceDirectory: store.baseDirectory)
}

/// An rvd that answers with `replies`, in order.
private func scriptedRvd(_ replies: [IPCResult], store: AllowOnceStore) -> (ScriptedTransport, ServiceClient) {
    let transport = ScriptedTransport(
        ack: HelloAckView(protocolName: "rv.ipc.v1", serviceSemver: "1.0.0", status: .ok),
        responseResults: replies)
    return (transport, ServiceClient(transport: transport, allowOnceDirectory: store.baseDirectory))
}

private func sentMints(_ transport: ScriptedTransport) throws -> [MintAllowOnceParams] {
    try transport.sends.compactMap { body in
        guard case .mintAllowOnce(let params) = try IPCJSON.decode(IPCRequest.self, from: body).method
        else { return nil }
        return params
    }
}

private final class ShownReasons: Sendable {
    let reasons = Mutex<[String]>([])
}

private func isolatedStore() throws -> AllowOnceStore {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-allow-once-cli-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return AllowOnceStore(baseDirectory: root)
}
