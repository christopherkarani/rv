import Foundation
import Testing
import RVDomain
import RVHooks
import RVIPC
import RVPolicy
import Synchronization
@testable import RVService
import RVHistory

/// A clock tests move by hand.
private final class StepClock: Sendable {
    private let value: Mutex<ContinuousClock.Instant>
    init(_ start: ContinuousClock.Instant = .now) { value = Mutex(start) }
    var now: ContinuousClock.Instant { value.withLock { $0 } }
    func advance(_ by: Duration) { value.withLock { $0 = $0.advanced(by: by) } }
}

/// rvd under heavy CPU load: check budgets count CPU time, so a starved
/// process is not stopped as unanalyzable; the wall backstop still ends
/// every check indeterminate.
@Suite("rvd under load: CPU-time check budgets", .timeLimit(.minutes(2)))
struct CheckBudgetTests {
    private static let allow = EvaluationResult(outcome: .plain)
    private static let echo = ShellCommand(rawValue: "echo hi && ls -la | head")

    private static func floor(
        _ command: ShellCommand = echo,
        budget: Duration = ObserveFloor.lifecycleBudget,
        wallBackstop: ContinuousClock.Instant?,
        cpuNow: @escaping () -> Duration,
        wallNow: @escaping () -> ContinuousClock.Instant
    ) -> ObserveFloor.Ruling {
        ObserveFloor.rule(
            allow,
            door: .shell(command, store: .gather(home: nil, cwd: nil)),
            context: ObserveFloor.Context(
                home: nil, cwd: nil, rvdPIDs: { [] }, budget: budget,
                wallBackstop: wallBackstop, cpuNow: cpuNow, wallNow: wallNow))
    }

    @Test("a starved rvd (wall time passing, little CPU used) still observes an ordinary command")
    func starvationIsNotUnanalyzable() {
        let wall = StepClock()
        let backstop = wall.now.advanced(by: .seconds(3600))
        // Every clock read finds 5 s of wall time gone: far past the 2 s
        // budget, which before counted wall time.
        let ruling = Self.floor(
            wallBackstop: backstop, cpuNow: { .zero },
            wallNow: {
                wall.advance(.seconds(5))
                return wall.now
            })
        #expect(ruling == .observed)
    }

    @Test("a spent CPU budget fails closed as unanalyzable, never allow")
    func spentCPUFailsClosed() {
        let cpu = Mutex(Duration.zero)
        let ruling = Self.floor(
            wallBackstop: .now.advanced(by: .seconds(3600)),
            cpuNow: { cpu.withLock { $0 += .seconds(3); return $0 } },
            wallNow: { .now })
        #expect(ruling == .enforce(EvaluationResult(outcome: .indeterminate(.observeUnanalyzable))))
    }

    @Test("the wall backstop still ends the read: indeterminate, never allow")
    func wallBackstopFailsClosed() {
        let ruling = Self.floor(wallBackstop: .now.advanced(by: .seconds(-1)), cpuNow: { .zero }, wallNow: { .now })
        #expect(ruling == .enforce(EvaluationResult(outcome: .indeterminate(.observeUnanalyzable))))
    }

    @Test("the wall backstop is the served hook call's deadline, else the fallback")
    func backstopFollowsTheHookDeadline() {
        let now = ContinuousClock.now
        #expect(CheckBudget.wallBackstop(fallback: .seconds(6), now: now) == now.advanced(by: .seconds(6)))
        let deadline = HookDeadline(receivedAt: now, budget: .seconds(7))
        let bound = HookDeadline.$current.withValue(deadline) {
            CheckBudget.wallBackstop(fallback: .seconds(60), now: now)
        }
        #expect(bound == deadline.expiresAt)
        let offloaded = JudgeOffload.$hookCall.withValue(deadline) {
            CheckBudget.wallBackstop(fallback: .seconds(60), now: now)
        }
        #expect(offloaded == deadline.expiresAt)
    }

    @Test("CheckBudget ends on either CPU or wall")
    func checkBudgetEnds() {
        let cpu = Mutex(Duration.zero)
        let wall = StepClock()
        let budget = CheckBudget(
            cpu: .seconds(1), wallDeadline: wall.now.advanced(by: .seconds(10)),
            cpuNow: { cpu.withLock { $0 } }, wallNow: { wall.now })
        #expect(budget.inTime)
        wall.advance(.seconds(9))
        #expect(budget.inTime, "wall time alone, under the backstop, spends nothing")
        cpu.withLock { $0 = .seconds(1) }
        #expect(budget.inTime == false)
        cpu.withLock { $0 = .zero }
        wall.advance(.seconds(1))
        #expect(budget.inTime == false)
    }

    @Test("the thread CPU clock moves forward")
    func threadClockMoves() {
        let start = ThreadCPUClock.now()
        var x = 0
        for i in 0..<2_000_000 { x &+= i &* 31 }
        #expect(x != 1)
        #expect(ThreadCPUClock.now() >= start)
    }
}

/// Once the hook stopped waiting, rvd stops the check's steps and ends
/// indeterminate, with no effects.
@Suite("rvd under load: work dropped after the hook gave up", .timeLimit(.minutes(2)))
struct HookCutoffTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func inputs(_ mode: GuardMode) -> EvaluationInputs {
        EvaluationInputs(
            guardMode: mode,
            judge: JudgeSelection(engine: .ft, bundle: nil, shadow: false),
            store: .gather(home: nil, cwd: nil))
    }

    private static func decide(
        _ command: String, mode: GuardMode, deadline: HookDeadline,
        inputs: @escaping @Sendable () -> EvaluationInputs
    ) async -> (result: EvaluationResult, effects: [GatedEffect]) {
        await HookDeadline.$current.withValue(deadline) {
            await GatedEvaluate().decide(
                .apply, EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
                cwd: nil, home: nil, grants: EphemeralAllowOnceTable(), now: now,
                allowlist: { .empty }, host: .hook(.claude), tool: .bash, inputs: inputs())
        }
    }

    @Test("a deadline passed before the check: nothing runs, indeterminate, no effects", arguments: [GuardMode.enforce, .observe])
    func passedBeforeTheCheck(mode: GuardMode) async {
        let clock = StepClock()
        let deadline = HookDeadline(expiresAt: clock.now.advanced(by: .seconds(-1)), now: { clock.now })
        let read = Mutex(false)
        let decided = await Self.decide("echo hi", mode: mode, deadline: deadline) {
            read.withLock { $0 = true }
            return Self.inputs(mode)
        }
        #expect(decided.result == HookCutoff.result)
        #expect(decided.effects.isEmpty)
        #expect(read.withLock { $0 } == false)
        #expect(deadline.requiresTimeoutReply)
    }

    @Test("a deadline that passes mid-check skips policy and screen: indeterminate, never allow", arguments: [GuardMode.enforce, .observe])
    func passesMidCheck(mode: GuardMode) async {
        let clock = StepClock()
        let deadline = HookDeadline(expiresAt: clock.now.advanced(by: .seconds(7)), now: { clock.now })
        // The config read is where the starved request runs out of time.
        let decided = await Self.decide("rm -rf ~/Documents", mode: mode, deadline: deadline) {
            clock.advance(.seconds(8))
            return Self.inputs(mode)
        }
        #expect(decided.result == HookCutoff.result)
        #expect(decided.effects.isEmpty, "no denial row, judge log or would-be row for a reply nobody reads")
        #expect(deadline.requiresTimeoutReply)
    }

    @Test("in time, the same check runs as before")
    func inTimeRunsAsBefore() async {
        // A clock that never moves: "in time" must not depend on how loaded
        // the test machine is (a real 7 s deadline passed under CI load). The
        // pattern search holds the same deadline against the real clock, so it
        // is an hour away.
        let clock = StepClock()
        let deadline = HookDeadline(expiresAt: clock.now.advanced(by: .seconds(3600)), now: { clock.now })
        let decided = await Self.decide("rm -rf ~/Documents", mode: .enforce, deadline: deadline) { Self.inputs(.enforce) }
        guard case .deny = decided.result.decision else {
            Issue.record("expected the pack deny, got \(decided.result)")
            return
        }
        #expect(deadline.hasTripped == false)
    }

    @Test("with no hook call bound nothing is cut off")
    func noHookCallNoCutoff() {
        #expect(HookCutoff.passed == false)
        let stale = HookDeadline(receivedAt: .now - .seconds(30))
        #expect(HookDeadline.$current.withValue(stale) { HookCutoff.passed })
        #expect(JudgeOffload.$hookCall.withValue(stale) { HookCutoff.passed })
        #expect(stale.hasTripped == false, "asking trips nothing")
    }

    @Test("the offload rebinds the hook call on its thread")
    func offloadSeesTheHookCall() async {
        let stale = HookDeadline(receivedAt: .now - .seconds(30))
        let seen = await HookDeadline.$current.withValue(stale) {
            await JudgeOffload.run { HookCutoff.passed }
        }
        #expect(seen)
        #expect(await JudgeOffload.run { HookCutoff.passed } == false)
    }
}

/// rvd caps its hook evaluations, queues a burst, and never lets a hung
/// check lock every agent out.
@Suite("rvd under load: bounded hook admission", .timeLimit(.minutes(2)))
struct HookAdmissionTests {
    private static let stdin = """
    {"toolName":"bash","cwd":"/tmp/ws","sessionId":"sess-pi","input":{"command":"ls"}}
    """
    private static let far = ContinuousClock.now.advanced(by: .seconds(3600))

    @Test("standard limits come from the core count, with a queue as deep as the transport's")
    func standardLimits() {
        let limits = HookAdmission.Limits.standard
        #expect(limits.running >= 2)
        #expect(limits.waiting >= 64)
        #expect(limits.running >= ProcessInfo.processInfo.activeProcessorCount)
    }

    @Test("admits up to the running cap, queues up to the waiting cap, then turns away at once")
    func fullQueueIsBusy() async throws {
        let gate = HookAdmission(limits: .init(running: 1, waiting: 1))
        let held = try #require(await gate.enter(until: Self.far).lease)
        let queued = Task { await gate.enter(until: Self.far) }
        while gate.load.waiting < 1 { await Task.yield() }
        #expect(await gate.enter(until: Self.far) == .busy)
        gate.release(held)
        let next = try #require(await queued.value.lease)
        #expect(gate.load.running == 1)
        gate.release(next)
        #expect(gate.load.running == 0)
        #expect(await gate.enter(until: Self.far).lease != nil)
    }

    @Test("a burst of parallel calls on an idle gate waits its turn instead of being turned away")
    func burstQueues() async throws {
        let gate = HookAdmission(limits: .standard)
        let burst = gate.limits.running + 8
        let entries = await withTaskGroup(of: HookAdmission.Entry.self) { group in
            for _ in 0..<burst {
                group.addTask {
                    let entry = await gate.enter(until: Self.far)
                    if let lease = entry.lease {
                        try? await Task.sleep(for: .milliseconds(5))
                        gate.release(lease)
                    }
                    return entry
                }
            }
            var all: [HookAdmission.Entry] = []
            for await entry in group { all.append(entry) }
            return all
        }
        #expect(entries.count == burst)
        #expect(entries.allSatisfy { $0.lease != nil })
        #expect(gate.load.running == 0)
    }

    @Test("a released slot goes to the oldest waiter")
    func firstInFirstOut() async throws {
        let gate = HookAdmission(limits: .init(running: 1, waiting: 2))
        let held = try #require(await gate.enter(until: Self.far).lease)
        let order = Mutex<[Int]>([])
        let first = Task {
            let entry = await gate.enter(until: Self.far)
            order.withLock { $0.append(1) }
            return entry
        }
        while gate.load.waiting < 1 { await Task.yield() }
        let second = Task {
            let entry = await gate.enter(until: Self.far)
            order.withLock { $0.append(2) }
            return entry
        }
        while gate.load.waiting < 2 { await Task.yield() }
        gate.release(held)
        let one = try #require(await first.value.lease)
        gate.release(one)
        let two = try #require(await second.value.lease)
        #expect(order.withLock { $0 } == [1, 2])
        gate.release(two)
    }

    @Test("a queued call whose hook stops waiting is turned away, and leaves the queue")
    func queuedPastTheDeadlineIsLate() async throws {
        // The timer's sleep returns at once: the deadline has come.
        let gate = HookAdmission(limits: .init(running: 1, waiting: 1), sleep: { _ in })
        let held = try #require(await gate.enter(until: Self.far).lease)
        #expect(await gate.enter(until: Self.far) == .late)
        #expect(gate.load.waiting == 0)
        #expect(await gate.enter(until: .now.advanced(by: .seconds(-1))) == .late)
        gate.release(held)
        #expect(gate.load.running == 0)
    }

    @Test("a check hung past its deadline and grace stops counting; its late release frees nothing more")
    func hungCheckIsReclaimed() async throws {
        let clock = Mutex(ContinuousClock.now)
        let gate = HookAdmission(
            limits: .init(running: 1, waiting: 4, hungGrace: .seconds(10)), now: { clock.withLock { $0 } })
        let deadline = clock.withLock { $0 }.advanced(by: .seconds(7))
        let hung = try #require(await gate.enter(until: deadline).lease)
        // Still inside its grace: the next call has to queue.
        clock.withLock { $0 = $0.advanced(by: .seconds(16)) }
        #expect(gate.load.running == 1)
        // Past deadline + grace: the slot is reclaimed for the next call.
        clock.withLock { $0 = $0.advanced(by: .seconds(2)) }
        let fresh = try #require(await gate.enter(until: clock.withLock { $0 }.advanced(by: .seconds(7))).lease)
        #expect(gate.abandoned == 1)
        #expect(gate.load.running == 1)
        // The hung check finally returns: the fresh call keeps its slot.
        gate.release(hung)
        #expect(gate.load.running == 1)
        gate.release(fresh)
        #expect(gate.load.running == 0)
    }

    @Test("a reclaimed slot goes to a waiter already in the queue")
    func reclaimedSlotGoesToTheQueue() async throws {
        let clock = Mutex(ContinuousClock.now)
        let gate = HookAdmission(
            limits: .init(running: 1, waiting: 4, hungGrace: .seconds(1)), now: { clock.withLock { $0 } })
        _ = try #require(await gate.enter(until: clock.withLock { $0 }.advanced(by: .seconds(1))).lease)
        let waiting = Task { await gate.enter(until: Self.far) }
        while gate.load.waiting < 1 { await Task.yield() }
        clock.withLock { $0 = $0.advanced(by: .seconds(3)) }
        // Reading the load reclaims and hands over. A call counts as waiting
        // a moment before it is parked; it then takes the slot as it parks.
        while gate.load.running < 1 { await Task.yield() }
        #expect(gate.abandoned == 1)
        let lease = try #require(await waiting.value.lease)
        gate.release(lease)
        #expect(gate.load.running == 0)
    }

    @Test("HookDoor answers a full queue with the timeout deny and evaluates nothing")
    func hookDoorTurnsAwayWhenFull() async throws {
        let gate = HookAdmission(limits: .init(running: 1, waiting: 0))
        let held = try #require(await gate.enter(until: Self.far).lease)
        let world = hookWorld(evaluate: { _, _ in
            Issue.record("a turned-away call must not evaluate")
            return EvaluationResult(outcome: .plain)
        })
        let lines = Mutex<[String]>([])
        let reply = try await HookDoor.run(
            host: .pi, stdin: Self.stdin, world: world, deadline: HookDeadline(),
            slowLog: SlowHookLog(write: { line in lines.withLock { $0.append(line) } }), admission: gate)
        let json = try #require(JSONSerialization.jsonObject(with: Data(reply.stdout.utf8)) as? [String: Any])
        #expect(json["decision"] as? String == "deny")
        #expect(reply.stdout.contains("rv didn't answer in time, so nothing ran"))
        #expect(lines.withLock { $0 }.contains { $0.contains("turned away (busy)") })
        gate.release(held)
    }

    @Test("HookDoor releases its slot when the evaluation ends")
    func hookDoorReleases() async throws {
        let gate = HookAdmission(limits: .init(running: 1, waiting: 0))
        let world = hookWorld(evaluate: { _, _ in EvaluationResult(outcome: .plain) })
        for _ in 0..<3 {
            let reply = try await HookDoor.run(
                host: .pi, stdin: Self.stdin, world: world, deadline: HookDeadline(),
                slowLog: SlowHookLog(write: { _ in }), admission: gate)
            #expect(reply.stdout.contains(HookDoor.timeoutReason) == false)
            // The reply leaves as soon as the evaluation has its answer; the
            // slot goes back when the evaluation's task ends, a moment later.
            // One never given back is reclaimed as hung or ends at the time limit.
            while gate.load.running > 0 { await Task.yield() }
        }
        #expect(gate.load.running == 0)
        #expect(gate.abandoned == 0, "given back, not reclaimed as hung")
    }
}

/// Hello is answered without the actor or the admission gate.
@Suite("rvd under load: Hello skips the queue", .timeLimit(.minutes(2)))
struct HelloFastPathTests {
    @Test("helloReply answers a Hello off the actor, as acknowledge does")
    func helloReplyMatchesAcknowledge() async throws {
        let runtime = hookTestRuntime()
        let hello = Hello(protocolName: ProtocolVersion.name, clientSemver: ProtocolVersion.serviceSemver)
        let body = try IPCJSON.encode(hello)
        let reply = try #require(runtime.helloReply(body))
        let ack = try IPCJSON.decode(HelloAck.self, from: reply.frame)
        #expect(ack == (await runtime.acknowledge(hello)))
        #expect(reply.handshakeAccepted == (ack.status == .ok))
        #expect(await runtime.handleIncoming(body, handshakeOK: false) == reply)
    }

    @Test("helloReply leaves every other frame to the runtime")
    func otherFramesAreNotHello() throws {
        let runtime = hookTestRuntime()
        let request = IPCRequest(method: .hookEvaluate(HookEvaluateParams(host: .pi, stdin: "{}")))
        #expect(runtime.helloReply(try IPCJSON.encode(request)) == nil)
        #expect(runtime.helloReply(Data("not json".utf8)) == nil)
        let legacy = Hello(protocolName: ProtocolVersion.name, clientSemver: "")
        #expect(runtime.helloReply(try IPCJSON.encode(legacy)) == nil)
    }

    @Test("a skewed Hello is refused on the fast path too")
    func skewedHello() throws {
        let runtime = hookTestRuntime()
        let reply = try #require(runtime.helloReply(try IPCJSON.encode(Hello(protocolName: "other", clientSemver: "1.0.0"))))
        #expect(reply.handshakeAccepted == false)
    }

    @Test("a Hello is answered while the admission gate is full")
    func helloWhileFull() async throws {
        let runtime = hookTestRuntime()
        var leases: [HookAdmission.Lease] = []
        for _ in 0..<runtime.hookAdmission.limits.running {
            leases.append(try #require(await runtime.hookAdmission.enter(until: .now.advanced(by: .seconds(60))).lease))
        }
        defer { for lease in leases { runtime.hookAdmission.release(lease) } }
        let hello = Hello(protocolName: ProtocolVersion.name, clientSemver: ProtocolVersion.serviceSemver)
        let reply = try #require(runtime.helloReply(try IPCJSON.encode(hello)))
        #expect(reply.handshakeAccepted)
    }
}
