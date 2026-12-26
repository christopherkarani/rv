import Foundation
import Testing
import RVDomain
import RVHistory
import RVHooks
import RVIPC
import RVPolicy
import Synchronization
@testable import RVService

@Suite("Daemon-side hook deadline", .timeLimit(.minutes(3)))
struct HookDeadlineTests {
    private static let now = Date(timeIntervalSince1970: 1_700_000_000)
    private static let askStdin = """
    {"toolName":"bash","cwd":"/tmp/ws","sessionId":"sess-pi","input":{"command":"git reset --hard"}}
    """

    @Test func budgetStaysBelowTheClientHookTimeout() {
        // Sources/rv-c/rv.c gives hookEvaluate 8 s; the daemon must stop
        // committing side effects before the client gives up.
        #expect(HookDeadline.budget < .seconds(8))
        #expect(HookDeadline.budget == .seconds(7))
    }

    @Test func expiredDeadlineIsStickyAndFreshOneAdmits() {
        let fresh = HookDeadline()
        #expect(fresh.permitsSideEffects())
        #expect(fresh.hasTripped == false)

        let stale = HookDeadline(receivedAt: .now - .seconds(30))
        #expect(stale.permitsSideEffects() == false)
        #expect(stale.hasTripped)
        #expect(stale.permitsSideEffects() == false)
    }

    /// The deadline check and the grant spend are one step: a claim past
    /// the budget refuses (and trips), a claim in time marks the grant
    /// spent so a later trip still delivers its allow.
    @Test func grantClaimIsAtomicWithTheDeadline() {
        let stale = HookDeadline(receivedAt: .now - .seconds(30))
        #expect(stale.claimGrantSpend() == false)
        #expect(stale.hasTripped)
        #expect(stale.requiresTimeoutReply)

        let fresh = HookDeadline()
        #expect(fresh.claimGrantSpend())
        #expect(fresh.hasTripped == false)

        let clock = Mutex(ContinuousClock.now)
        let expiresAt = clock.withLock { $0 }.advanced(by: .seconds(1))
        let late = HookDeadline(expiresAt: expiresAt, now: { clock.withLock { $0 } })
        #expect(late.claimGrantSpend())
        clock.withLock { $0 = expiresAt.advanced(by: .seconds(1)) }
        #expect(late.permitsSideEffects() == false)
        #expect(late.requiresTimeoutReply == false)
    }

    /// rvd's runtime gives every hookEvaluate the real budget.
    @Test func runtimeHookBudgetDefaultsToTheDeadlineBudget() async throws {
        let homeURL = try isolatedHomeDirectory()
        let allowOnceDirectory = try isolatedAllowOnceDirectory()
        defer {
            try? FileManager.default.removeItem(at: homeURL)
            try? FileManager.default.removeItem(at: allowOnceDirectory)
        }
        let home = try #require(HomeDirectory(validating: homeURL.path))
        let runtime = ServiceRuntime(home: home, allowOnceDirectory: allowOnceDirectory)
        #expect(await runtime.hookBudget == HookDeadline.budget)
    }

    /// A runtime whose budget is spent on arrival answers the timeout deny
    /// for a frame received just now, and commits nothing.
    @Test func aSpentRuntimeBudgetTimesOutAndCommitsNothing() async throws {
        let env = try DeadlineEnv(hookBudget: .zero)
        defer { env.tearDown() }

        let wire = await env.runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: Self.askStdin))),
            context: peerHookContext(),
            receivedAt: .now
        )
        try assertDeny(wire)
        #expect(try await env.pending.list(now: Self.now).isEmpty)
        #expect(env.allowOnceRows().isEmpty)
        #expect(env.denialRecords().isEmpty)
    }

    /// The real budget, through dispatch: a frame received 30 s ago.
    @Test func lateHookEvaluateDoesNotConsumeTheAllowOnceGrant() async throws {
        let env = try DeadlineEnv(hookBudget: HookDeadline.budget)
        defer { env.tearDown() }
        #expect(await env.plantResetHardGrant() == .planted)

        let wire = await env.runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: Self.askStdin))),
            context: peerHookContext(),
            receivedAt: .now - .seconds(30)
        )
        try assertDeny(wire)
        #expect(await env.grantStillLive())
        #expect(try await env.pending.list(now: Self.now).isEmpty)
    }

    @Test func lateHookEvaluateWritesNoPendingRowOrUnlockCode() async throws {
        let env = try DeadlineEnv()
        defer { env.tearDown() }

        let wire = await env.runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: Self.askStdin))),
            context: peerHookContext(),
            receivedAt: env.lateReceipt
        )
        try assertDeny(wire)
        #expect(try await env.pending.list(now: Self.now).isEmpty)
        #expect(env.allowOnceRows().isEmpty)
        #expect(env.denialRecords().isEmpty)

        // Control: the same consult inside the budget logs its stop, and
        // still files no pending row or code (no asks in the free product).
        let inTime = await env.runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: Self.askStdin))),
            context: peerHookContext(),
            receivedAt: .now
        )
        guard case .hookEvaluate(let reply) = inTime.result else {
            Issue.record("expected hookEvaluate, got \(inTime.result)")
            return
        }
        #expect(reply.stdout.contains(lateWords) == false)
        #expect(try await env.pending.list(now: Self.now).isEmpty)
        #expect(env.allowOnceRows().isEmpty)
        #expect(env.denialRecords().isEmpty == false)
    }

    @Test func expiryMidEvaluationSkipsLaterSideEffects() async throws {
        let env = try DeadlineEnv()
        defer { env.tearDown() }
        let deadline = HookDeadline(receivedAt: .now, budget: .milliseconds(200))
        // The evaluation outlives the budget: it ends only once the reply is in.
        let (gate, open) = AsyncStream<Void>.makeStream()
        let finished = Mutex(false)
        var world = hookWorld(
            evaluate: { command, _ in
                for await _ in gate { break }
                defer { finished.withLock { $0 = true } }
                return EvaluationResult(
                    outcome: .deny(
                        Deny(ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"), reason: "x"),
                        matched: nil),
                    matchingView: MatchingView(command.rawValue))
            },
            mintOnDeny: { _, _ in
                Issue.record("mint must not run past the deadline")
                return nil
            },
            recordHostAsk: { _, _ in
                Issue.record("pending row must not be written past the deadline")
            }
        )
        world.countStop = { _ in
            Issue.record("the stop must not be counted past the deadline")
            return 1
        }
        let gated = HookEvaluateWorld.deadlineGuarded(world)
        // rvd answers at the deadline, not when the evaluation ends: the
        // evaluation cannot end before this returns.
        let reply = try await HookDoor.run(
            host: .pi, stdin: Self.askStdin, world: gated, deadline: deadline)
        #expect(finished.withLock { $0 } == false)
        #expect(deadline.hasTripped)
        let json = try #require(
            JSONSerialization.jsonObject(with: Data(reply.stdout.utf8)) as? [String: Any])
        #expect(json["decision"] as? String == "deny")
        #expect(reply.stdout.contains(lateReadWords))
        // The evaluation still finishes in the background: it commits nothing.
        open.yield()
        open.finish()
        while finished.withLock({ $0 }) == false { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(100))
    }

    /// Review of build 29: a padded command (`f() { :; }; ` or `ls a b c |
    /// wc; ` repeated, then the real command) took rvd 30 to 90 s to read,
    /// past the C hook's 8 s wait, so the hook's down path ran it. rvd now
    /// answers the stop at its deadline, whatever the command costs to read.
    @Test(arguments: [
        String(repeating: "f() { :; }; ", count: 1500) + "git reset --hard",
        String(repeating: "ls a b c | wc; ", count: 1500) + "rm -rf ~",
    ])
    func aPaddedCommandIsStoppedAtTheDeadline(command: String) async throws {
        let budget: Duration = .seconds(2)
        let env = try DeadlineEnv(hookBudget: budget)
        defer { env.tearDown() }
        // Warm: the packs compile on the first call, not in the budget tested.
        _ = await env.runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: Self.askStdin))),
            context: peerHookContext(), receivedAt: .now)
        let body: [String: Any] = ["toolName": "bash", "cwd": "/tmp/ws", "sessionId": "s", "input": ["command": command]]
        let stdin = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        let start = ContinuousClock.now
        // Served as rvd's transports serve a frame: on its own lane.
        let runtime = env.runtime
        let (wire, answeredAt) = await servedOnALane {
            await runtime.dispatch(
                IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: stdin))),
                context: peerHookContext(), receivedAt: start)
        }
        #expect(start.duration(to: answeredAt) < budget + .seconds(3))
        guard case .hookEvaluate(let reply) = wire.result else {
            Issue.record("expected hookEvaluate, got \(wire.result)")
            return
        }
        let json = try #require(JSONSerialization.jsonObject(with: Data(reply.stdout.utf8)) as? [String: Any])
        #expect(json["decision"] as? String == "deny")
        #expect(reply.stdout.contains(lateReadWords))
    }

    /// The door's race, with no wall clock (the alarm is injected): the
    /// evaluation's wire when it answers first, the late-read stop when the
    /// alarm fires while it is still reading.
    @Test func theReplyRaceTakesTheFirstAnswer() async throws {
        let quiet = SlowHookLog(write: { _ in })
        let won = try await HookDoor.run(
            host: .pi, stdin: Self.askStdin,
            world: hookWorld(evaluate: { _, _ in EvaluationResult(outcome: .plain) }),
            deadline: HookDeadline(), slowLog: quiet, replyAlarm: { _, _ in })
        #expect(won.stdout.contains(lateReadWords) == false)

        // Due now, but its clock reads past due only once the evaluation
        // has begun; the alarm fires then, while it is still reading.
        let start = ContinuousClock.now
        let passed = Mutex(false)
        let deadline = HookDeadline(
            expiresAt: start, now: { passed.withLock { $0 } ? start + .seconds(1) : start - .seconds(1) })
        let reading = Mutex<(@Sendable () -> Void)?>(nil)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let lost = try await HookDoor.run(
            host: .pi, stdin: Self.askStdin,
            world: hookWorld(evaluate: { _, _ in
                passed.withLock { $0 = true }
                reading.withLock { $0 }?()
                for await _ in gate { break }
                return EvaluationResult(outcome: .plain)
            }),
            deadline: deadline, slowLog: quiet,
            replyAlarm: { _, fire in
                // Fires at once if the evaluation already began, else when it does.
                let now: Bool = reading.withLock { slot in
                    if passed.withLock({ $0 }) { return true }
                    slot = fire
                    return false
                }
                if now { fire() }
            })
        #expect(lost.stdout.contains(lateReadWords))
        #expect(deadline.hasTripped)
        open.finish()
    }

    /// Build 36 CI: with the cooperative pool busy, the evaluation's task
    /// waited seconds to start and the client's timeout answered a cheap
    /// command. With every pool thread held, the door still answers in
    /// time: neither the door, its evaluation nor its deadline stop waits
    /// for the pool.
    @Test func theDoorAnswersWhileThePoolIsHeld() async throws {
        let held = Mutex(0)
        let released = Mutex(false)
        defer { released.withLock { $0 = true } }
        let width = ProcessInfo.processInfo.activeProcessorCount
        for _ in 0..<width {
            Task.detached {
                held.withLock { $0 += 1 }
                // Blocks this pool thread until the door has answered.
                while released.withLock({ $0 }) == false { usleep(1_000) }
            }
        }
        // This test's own thread is one more pool thread, held below too.
        let holdBy = ContinuousClock.now + .seconds(5)
        while held.withLock({ $0 }) < width - 1, ContinuousClock.now < holdBy { usleep(1_000) }

        let answer = Mutex<HookEvaluateReply?>(nil)
        let budget: Duration = .seconds(2)
        let deadline = HookDeadline(receivedAt: .now, budget: budget)
        // From a plain thread, as the transports serve.
        Thread {
            Task(executorPreference: HookLane("rv.test.serve")) {
                let reply = try? await HookDoor.run(
                    host: .pi, stdin: Self.askStdin,
                    world: hookWorld(evaluate: { _, _ in EvaluationResult(outcome: .plain) }),
                    deadline: deadline)
                answer.withLock { $0 = reply }
            }
        }.start()
        let waitBy = deadline.expiresAt
        while answer.withLock({ $0 }) == nil, ContinuousClock.now < waitBy { usleep(1_000) }
        let reply = answer.withLock { $0 }
        released.withLock { $0 = true }
        let stdout = try #require(reply, "no answer within the \(budget) budget with the pool held").stdout
        #expect(stdout.contains(lateReadWords) == false)
        #expect(stdout.contains(HookDoor.timeoutReason) == false)
    }

    /// The budget runs out after the pre-spend check but before the spend:
    /// the allowlist load is the last step before it. The table's claim
    /// re-checks the deadline atomically with removal, so the grant stays
    /// live for the retry instead of being spent on a reply past the budget.
    /// (Delivery of a grant spent in time, with the deadline passing after,
    /// is pinned by `grantClaimIsAtomicWithTheDeadline`.)
    @Test func expiryJustBeforeTheSpendKeepsTheGrantLive() async throws {
        let env = try DeadlineEnv()
        defer { env.tearDown() }
        #expect(await env.plantResetHardGrant() == .planted)

        let expired = Mutex(false)
        let start = ContinuousClock.now
        let deadline = HookDeadline(
            expiresAt: start.advanced(by: .seconds(7)),
            now: { expired.withLock { $0 } ? start.advanced(by: .seconds(8)) : start }
        )
        let live = LiveEvaluateWorld(
            home: env.home,
            store: AllowOnceStore(baseDirectory: env.allowOnceDirectory),
            grants: env.grants,
            clock: { Date(timeIntervalSince1970: 1_700_000_000) },
            allowlist: { _, _ in
                expired.withLock { $0 = true }
                return .empty
            }
        )
        let world = HookEvaluateWorld.live(
            world: live, host: .pi, pending: nil,
            clock: { Date(timeIntervalSince1970: 1_700_000_000) })
        let reply = try await HookDoor.run(
            host: .pi, stdin: Self.askStdin, world: world, deadline: deadline)

        #expect(deadline.hasTripped)
        #expect(await env.grantStillLive())
        // The timeout stop; or, when the evaluation outlives the real 7 s on
        // a loaded machine, the stop rvd answers at its deadline.
        #expect(reply.stdout.contains(lateWords) || reply.stdout.contains(lateReadWords))
    }

    @Test func inTimeHookEvaluateStillConsumesTheGrant() async throws {
        let env = try DeadlineEnv()
        defer { env.tearDown() }
        #expect(await env.plantResetHardGrant() == .planted)

        let wire = await env.runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: Self.askStdin))),
            context: peerHookContext(),
            receivedAt: .now
        )
        guard case .hookEvaluate(let reply) = wire.result else {
            Issue.record("expected hookEvaluate, got \(wire.result)")
            return
        }
        #expect(reply.stdout.contains(lateWords) == false)
        #expect(await env.grantStillLive() == false)
    }
}

/// The hook-call stop's words when rvd's answer comes too late.
private let lateWords = "rv didn't answer in time, so nothing ran"
/// The words when rvd was still reading the command at its deadline.
private let lateReadWords = "rv couldn't finish reading this in time, so nothing ran"

private func assertDeny(_ wire: IPCResponse) throws {
    guard case .hookEvaluate(let reply) = wire.result else {
        Issue.record("expected hookEvaluate, got \(wire.result)")
        return
    }
    let json = try #require(
        JSONSerialization.jsonObject(with: Data(reply.stdout.utf8)) as? [String: Any])
    #expect(json["decision"] as? String == "deny")
    #expect(reply.stdout.contains(lateWords))
}

private struct DeadlineEnv {
    let homeURL: URL
    let allowOnceDirectory: URL
    let home: HomeDirectory
    let grants = EphemeralAllowOnceTable()
    let runtime: ServiceRuntime
    let pending: PendingApprovalStore
    let hookBudget: Duration

    init(hookBudget: Duration = testHookBudget) throws {
        homeURL = try isolatedHomeDirectory()
        allowOnceDirectory = try isolatedAllowOnceDirectory()
        home = try #require(HomeDirectory(validating: homeURL.path))
        self.hookBudget = hookBudget
        runtime = hookTestRuntime(
            home: home,
            allowOnceDirectory: allowOnceDirectory,
            grants: grants,
            clock: { Date(timeIntervalSince1970: 1_700_000_000) },
            pendingApprovals: .automatic,
            hookBudget: hookBudget
        )
        pending = PendingApprovalStore.makeLive(home: home)
    }

    /// A frame received long enough ago that this runtime's budget is spent.
    var lateReceipt: ContinuousClock.Instant { .now - hookBudget - .seconds(30) }

    func plantResetHardGrant() async -> EphemeralAllowOnceTable.PlantResult {
        await grants.plant(
            matchingView: "git reset --hard", cwd: wd("/tmp/ws"), codeHash: "deadline",
            now: Date(timeIntervalSince1970: 1_700_000_000))
    }

    func grantStillLive() async -> Bool {
        await grants.hasGrant(
            matchingView: "git reset --hard", cwd: wd("/tmp/ws"),
            now: Date(timeIntervalSince1970: 1_700_000_000), maskedSegments: [])
    }

    func allowOnceRows() -> [String] {
        let file = allowOnceDirectory.appendingPathComponent("allow-once.jsonl")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }

    func denialRecords() -> [DenialLedgerRecord] {
        DenialLedger(configDirectory: RVPolicyPaths.configDirectory(home: home))
            .records(asOf: Date(timeIntervalSince1970: 1_700_000_000))
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: homeURL)
        try? FileManager.default.removeItem(at: allowOnceDirectory)
    }
}

@Suite("Runtime live-grant query for idle exit", .timeLimit(.minutes(2)))
struct RuntimeLiveGrantTests {
    @Test func runtimeReportsLiveAllowOnceGrants() async throws {
        let env = try DeadlineEnv()
        defer { env.tearDown() }
        #expect(await env.runtime.hasLiveAllowOnceGrants() == false)
        #expect(await env.plantResetHardGrant() == .planted)
        #expect(await env.runtime.hasLiveAllowOnceGrants())
    }
}
