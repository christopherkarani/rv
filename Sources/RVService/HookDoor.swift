import Foundation
import Synchronization
import RVDomain
import RVEngine
import RVHistory
import RVHooks
import RVIsolation
import RVIPC
import RVPolicy

/// Server-side host codec door. Maps host stdin through gated evaluate to host wire.
public struct HookDoor: Sendable {
    /// Deny reason when the daemon ran past `HookDeadline.budget`: the client
    /// has already given up, so nothing was committed on its behalf.
    static let timeoutReason = hookCallStopNotice(.timedOut).why

    /// `deadline` defaults to a budget starting now. The daemon passes one
    /// started at frame receipt. Pass it with a `deadlineGuarded` world (as
    /// `live` builds) so mint and pending ports honor it too.
    public static func run(
        host: HookHost,
        stdin: String,
        world: HookEvaluateWorld,
        deadline: HookDeadline = HookDeadline()
    ) async throws -> HookEvaluateReply {
        try await run(host: host, stdin: stdin, world: world, deadline: deadline, slowLog: .shared)
    }

    /// How long past its deadline a request may still run before the
    /// watchdog logs it as stuck. Past the deadline but inside this, the
    /// completion line (with every phase) is the one written.
    static let hungGrace: Duration = .seconds(10)

    /// `run`, logging per-phase timings to `slowLog` when the request ran
    /// past its deadline (`HookTiming`), or is still running `hungGrace`
    /// after it. The timings change nothing else. With `admission` (rvd's
    /// one gate), the evaluation first takes a slot there; a full queue,
    /// or a wait that outlasts the deadline, gets the timeout deny at once.
    static func run(
        host: HookHost,
        stdin: String,
        world: HookEvaluateWorld,
        deadline: HookDeadline,
        slowLog: SlowHookLog,
        admission: HookAdmission? = nil,
        hungGrace: Duration = hungGrace,
        watchdogSleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await Task.sleep(until: $0, clock: .continuous)
        },
        replySleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = {
            try await Task.sleep(until: $0, clock: .continuous)
        }
    ) async throws -> HookEvaluateReply {
        let timing = HookTiming()
        timing.add(.queue, ContinuousClock.now - deadline.receivedAt)
        let watchdog = Task {
            do {
                try await watchdogSleep(deadline.expiresAt.advanced(by: hungGrace))
            } catch {
                return // the request finished
            }
            // The sleep can end just as the request finishes; its own
            // completion line covers it then.
            guard Task.isCancelled == false else { return }
            logIfSlow(timing, host: host, deadline: deadline, to: slowLog, running: true)
        }
        defer {
            watchdog.cancel()
            logIfSlow(timing, host: host, deadline: deadline, to: slowLog)
            RVDCallStats.shared.record(since: deadline.receivedAt)
        }
        guard deadline.permitsSideEffects() else {
            return timeoutReply(host: host, voice: world.voice)
        }
        var lease: HookAdmission.Lease?
        if let admission {
            let admissionStart = ContinuousClock.now
            let entry = await admission.enter(until: deadline.expiresAt)
            timing.add(.admission, ContinuousClock.now - admissionStart)
            lease = entry.lease
            guard lease != nil else {
                let load = admission.load
                slowLog.report(
                    "rvd: hook turned away (\(entry == .busy ? "busy" : "late")): host=\(host.rawValue) "
                        + "running=\(load.running) waiting=\(load.waiting)")
                return timeoutReply(host: host, voice: world.voice)
            }
        }
        // The slot may have come after the hook stopped waiting.
        guard deadline.permitsSideEffects() else {
            if let lease { admission?.release(lease) }
            return timeoutReply(host: host, voice: world.voice)
        }
        let wireStart = ContinuousClock.now
        // The evaluation runs on its own task, raced against the deadline:
        // rvd answers by then whatever the command costs to read (a padded
        // command must never outlast the hook's wait and run). Past the
        // deadline the evaluation commits nothing (`permitsSideEffects`),
        // its checks stop at their next `HookCutoff`, and it keeps its
        // admission slot until it ends, so a flood of such commands fills
        // the queue and is turned away instead of piling up.
        let started = EvaluationStart()
        let evaluation = Task {
            started.mark()
            defer { if let lease { admission?.release(lease) } }
            return await HookDeadline.$current.withValue(deadline) {
                await HookTiming.$current.withValue(timing) {
                    await hookWire(host: host, stdin: stdin, world: world)
                }
            }
        }
        let wire: HookWire
        if let answered = await firstOf(evaluation, orDeadline: deadline.expiresAt, sleep: replySleep) {
            wire = answered
        } else if started.hasStarted, deadline.hasPassed, deadline.claimLateReply() {
            // Still reading at the deadline: the stop, now.
            timing.add(.reply, .zero)
            return reply(productionHostCodec(host).encodeDeny(hookCallStopPresentation(.readTooLong, voice: world.voice)))
        } else {
            // A grant spent in time (its allow is delivered), an evaluation
            // that never got a thread (the client's own timeout is a stop),
            // or a deadline whose clock says it has not passed: wait for it.
            wire = await evaluation.value
        }
        let afterEvaluate = (ContinuousClock.now - wireStart) - (timing.durations[.evaluate] ?? .zero)
        timing.add(.reply, max(afterEvaluate, .zero))
        // A skipped side effect means the wire may promise a pending row or
        // unlock code that does not exist; the client gave up anyway. A
        // grant spent in time is the exception: its allow is delivered.
        if deadline.requiresTimeoutReply {
            return timeoutReply(host: host, voice: world.voice)
        }
        return reply(wire)
    }

    /// `evaluation`'s wire, or nil once `deadline` comes first (`sleep`
    /// returns). The evaluation is left running: the caller decides.
    static func firstOf(
        _ evaluation: Task<HookWire, Never>,
        orDeadline deadline: ContinuousClock.Instant,
        sleep: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void
    ) async -> HookWire? {
        let race = FirstAnswer<HookWire?>()
        let timer = Task {
            // A cancelled sleep is the evaluation's win: no answer from here.
            guard (try? await sleep(deadline)) != nil else { return }
            race.answer(nil)
        }
        let waiter = Task { race.answer(await evaluation.value) }
        let first = await race.value()
        timer.cancel()
        _ = waiter
        return first
    }

    private static func logIfSlow(
        _ timing: HookTiming,
        host: HookHost,
        deadline: HookDeadline,
        to log: SlowHookLog,
        running: Bool = false
    ) {
        let message = timing.slowMessage(
            host: host.rawValue,
            total: ContinuousClock.now - deadline.receivedAt,
            budget: deadline.expiresAt - deadline.receivedAt,
            tripped: deadline.hasTripped,
            running: running
        )
        if let message { log.report(message, running: running) }
    }

    private static func timeoutReply(host: HookHost, voice: StopVoice) -> HookEvaluateReply {
        reply(productionHostCodec(host).encodeDeny(hookCallStopPresentation(.timedOut, voice: voice)))
    }

    /// A host ask with no id to key its approval by: no row is created,
    /// and the wire must not tell the agent to wait for one.
    package struct UnkeyedAsk: Error, Equatable {}

    /// No pending store to record a host ask in.
    package struct NoPendingStore: Error, Equatable {}

    /// Create one awaiting row for a product Ask, keyed by the request's
    /// `approvalSession`. No store (`NoPendingStore`) or no approval
    /// session (`UnkeyedAsk`) throws, so the reply says the ask went
    /// unrecorded.
    /// A full store drops the row (spam protection): the consult still
    /// answers ask-denial and the TTY code path is unaffected, so the
    /// human can still approve the exact action out of band.
    package static func recordPending(
        request: HookRequest,
        action: ProposedAction,
        store: (any PendingApprovalCoordinating)?,
        now: Date
    ) async throws {
        guard let store else { throw NoPendingStore() }
        guard let session = request.approvalSession else { throw UnkeyedAsk() }
        // M6: shell asks bind the hidden payload in the dedupe key so
        // same-view different-payload asks mint separate waits. File
        // asks carry no shell payload; their fingerprint already covers
        // the action exactly.
        let payloadDigest: ContentPayloadDigest?
        if case .shell(_, let command, _, _) = request {
            payloadDigest = maskedPayloadContentDigest(Normalize.maskedSegments(of: command))
        } else {
            payloadDigest = nil
        }
        let pending = PendingApprovalRequest(
            id: PendingApprovalStore.makeID(),
            identity: ApprovalIdentity(
                session: session,
                agent: request.host
            ),
            action: action,
            reason: .hostAsk,
            continuation: .retry(action.fingerprint),
            timeoutPolicy: .autoDeny,
            payloadDigest: payloadDigest
        )
        do {
            _ = try await store.create(pending, now: now)
        } catch PendingApprovalError.storeFull {
            return
        }
    }

    private static func reply(_ wire: HookWire) -> HookEvaluateReply {
        HookEvaluateReply(stdout: wire.stdout, exitCode: wire.exitCode, stderr: wire.stderr)
    }
}

extension HookEvaluateWorld {
    /// Production ports over a `LiveEvaluateWorld`. Miss and warm rvd share this.
    package static func live(
        world: LiveEvaluateWorld,
        host: HookHost,
        pending: (any PendingApprovalCoordinating)?,
        clock: @escaping @Sendable () -> Date,
        recordDecision: (@Sendable (EvaluationResult) -> Void)? = nil,
        voice: StopVoice = .live,
        stdin: String? = nil
    ) -> HookEvaluateWorld {
        let ledger = LedgerHost.hook(host)
        return deadlineGuarded(HookEvaluateWorld(
            evaluate: { command, cwd in
                let result = await HookTiming.measure(.evaluate) {
                    await world.apply(command: command, cwd: cwd, host: ledger)
                }
                HookTiming.current?.settle(door: "shell", rule: HookTiming.ruleID(of: result))
                recordDecision?(result)
                return result
            },
            evaluateFile: { action, cwd in
                // Off the cooperative pool: the file door reads and writes
                // disk synchronously (`runFileOffloaded`).
                let result = await HookTiming.measure(.evaluate) {
                    await world.runFileOffloaded(action: action, cwd: cwd, host: ledger)
                }
                HookTiming.current?.settle(door: "file", rule: HookTiming.ruleID(of: result))
                return result
            },
            mintOnDeny: { result, cwd in
                await world.mintUnlockCode(for: result, cwd: cwd)
            },
            recordHostAsk: { request, action in
                try await HookDoor.recordPending(
                    request: request,
                    action: action,
                    store: pending,
                    now: clock()
                )
            },
            // M-07: the hook holds exact text, so its mint binds the
            // hidden payload; the row stores the digest only. B1: the mint
            // also binds the erased invocation prefix (wrappers live in the
            // exact text, never in the view). The exact text itself stays
            // in rvd's memory for the owner's allow-once prompt only.
            mintOnDenyWithCommand: { result, cwd, command in
                await world.mintUnlockCode(
                    for: result,
                    cwd: cwd,
                    maskedSegments: Normalize.maskedSegments(of: command),
                    invocationPrefix: Normalize.invocationPrefix(of: command),
                    invocationDisplay: Normalize.invocationDisplay(of: command),
                    rawCommand: command.rawValue,
                    // K2: who asked, and the agent's own line when the
                    // host sends one, for the menu bar's approval sheet.
                    // Decoded only here, on a stop that mints a code.
                    stop: AllowOnceStopContext(
                        asker: host, agentSays: stdin.flatMap { HookAgentSays.line(host: host, stdin: $0) })
                )
            },
            voice: voice,
            saferAllowed: { safer, cwd in await world.allowsSaferCommand(safer, cwd: cwd) },
            // B4: the session-start house rules, read with rvd's own
            // launch environment so the mode named is the one enforced.
            houseRules: { cwd in
                HouseRules.gather(
                    home: world.home, cwd: cwd, host: host,
                    environment: ProcessInfo.processInfo.environment)
            },
            countStop: { key in StopStreakCounter.shared.record(key, now: clock()) },
            askOwnerForKey: { word, cwd in
                guard let cwd, let home = world.home else { return nil }
                return BoxKeyNotice.asked(
                    word, agent: host.rawValue, directory: URL(fileURLWithPath: cwd.rawValue, isDirectory: true),
                    home: URL(fileURLWithPath: home.rawValue, isDirectory: true),
                    configDirectory: RVPolicyPaths.configDirectory(home: home), now: clock())
            }
        ))
    }

    /// Gates the ports whose effects only make sense if the client sees the
    /// reply (unlock-code mint, pending-approval row) on the task's bound
    /// `HookDeadline`. Grant spend and the denial ledger are gated inside
    /// `GatedEvaluate`, where they happen.
    package static func deadlineGuarded(_ world: HookEvaluateWorld) -> HookEvaluateWorld {
        let mintWithCommand = world.mintOnDenyWithCommand.map { mint in
            { @Sendable (result: EvaluationResult, cwd: WorkingDirectory?, command: ShellCommand) in
                guard HookDeadline.permitsSideEffects() else { return AllowOnceUnlockMint?.none }
                return await mint(result, cwd, command)
            }
        }
        return HookEvaluateWorld(
            evaluate: world.evaluate,
            evaluateFile: world.evaluateFile,
            mintOnDeny: { result, cwd in
                guard HookDeadline.permitsSideEffects() else { return nil }
                return await world.mintOnDeny(result, cwd)
            },
            recordHostAsk: { request, action in
                guard HookDeadline.permitsSideEffects() else { return }
                try await world.recordHostAsk(request, action)
            },
            mintOnDenyWithCommand: mintWithCommand,
            voice: world.voice,
            saferAllowed: world.saferAllowed,
            houseRules: world.houseRules,
            // A stop the agent never sees (the reply missed its deadline)
            // is not counted toward its streak.
            countStop: world.countStop.map { count in
                { @Sendable key in HookDeadline.permitsSideEffects() ? count(key) : 0 }
            },
            askOwnerForKey: world.askOwnerForKey.map { ask in
                { @Sendable word, cwd in HookDeadline.permitsSideEffects() ? await ask(word, cwd) : nil }
            }
        )
    }
}

/// The first of several racing answers; later ones are dropped.
final class FirstAnswer<Value: Sendable>: Sendable {
    private enum Slot {
        case open(CheckedContinuation<Value, Never>?)
        case answered(Value)

        /// The answer when there is one; otherwise `waiter` waits for it.
        mutating func wait(_ waiter: CheckedContinuation<Value, Never>) -> Value? {
            switch self {
            case .answered(let value):
                return value
            case .open:
                self = .open(waiter)
                return nil
            }
        }
    }

    private let slot = Mutex(Slot.open(nil))

    func answer(_ value: Value) {
        let waiter: CheckedContinuation<Value, Never>?? = slot.withLock { slot in
            guard case .open(let waiter) = slot else { return .none }
            slot = .answered(value)
            return .some(waiter)
        }
        if case .some(.some(let waiter)) = waiter { waiter.resume(returning: value) }
    }

    func value() async -> Value {
        await withCheckedContinuation { continuation in
            let ready: Value? = slot.withLock { $0.wait(continuation) }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// Whether a hook's evaluation task has begun running.
final class EvaluationStart: Sendable {
    private let started = Mutex(false)

    func mark() { started.withLock { $0 = true } }

    var hasStarted: Bool { started.withLock { $0 } }
}
