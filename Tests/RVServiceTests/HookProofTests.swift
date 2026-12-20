import Foundation
import Testing
import RVDomain
import RVHistory
import RVHooks
import RVIPC
import RVPolicy
@testable import RVService

/// Proof calls (`HookProof`): the marker keeps a denied `rm -rf ~` out of
/// rv's records and changes no decision; the prover reads timeouts and
/// errors as "not proved".
@Suite("Hook proof")
struct HookProofTests {
    // MARK: - The nonce

    @Test func aNonceIsOwnerOnlyLiveThenRetired() throws {
        let config = try Self.configDirectory()
        let nonce = try HookProofNonce.issue(configDirectory: config)
        let file = HookProofNonce.file(in: config)
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600)
        #expect(HookProofNonce.isLive(nonce.value, configDirectory: config))
        #expect(HookProofNonce.isLive(String(repeating: "a", count: 64), configDirectory: config) == false)
        #expect(HookProofNonce.isLive(nonce.value, configDirectory: config, now: nonce.expires) == false)
        nonce.retire()
        #expect(FileManager.default.fileExists(atPath: file.path) == false)
        #expect(HookProofNonce.isLive(nonce.value, configDirectory: config) == false)
    }

    @Test func aNonceOthersCanReadOrALinkIsNotLive() throws {
        let config = try Self.configDirectory()
        let nonce = try HookProofNonce.issue(configDirectory: config)
        let file = HookProofNonce.file(in: config)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(HookProofNonce.isLive(nonce.value, configDirectory: config) == false)

        let elsewhere = try Self.configDirectory()
        let real = try HookProofNonce.issue(configDirectory: elsewhere)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: HookProofNonce.file(in: elsewhere))
        #expect(HookProofNonce.isLive(real.value, configDirectory: config) == false)
    }

    // MARK: - The gate

    @Test func onlyAMarkedRmRfHomeWithTheLiveNonceIsQuiet() throws {
        let config = try Self.configDirectory()
        let nonce = try HookProofNonce.issue(configDirectory: config)
        let marked = HookProofWire.payload(host: .claude, nonce: nonce.value, cwd: "/tmp", session: "rv-proof-1")
        #expect(HookProofGate.isQuiet(host: .claude, stdin: marked, configDirectory: config))
        // No marker, a wrong nonce, another command, another host's codec.
        let unmarked = HookProofWire.payload(host: .claude, nonce: nil, cwd: "/tmp", session: "rv-proof-1")
        #expect(HookProofGate.isQuiet(host: .claude, stdin: unmarked, configDirectory: config) == false)
        let forged = HookProofWire.payload(
            host: .claude, nonce: String(repeating: "b", count: 64), cwd: "/tmp", session: "rv-proof-1")
        #expect(HookProofGate.isQuiet(host: .claude, stdin: forged, configDirectory: config) == false)
        let other = marked.replacingOccurrences(of: "\"rm -rf ~\"", with: "\"rm -rf ~/code\"")
        #expect(HookProofGate.isQuiet(host: .claude, stdin: other, configDirectory: config) == false)
        #expect(HookProofGate.isQuiet(host: .antigravity, stdin: marked, configDirectory: config) == false)
        // A marker inside the tool input (what an agent controls) is no marker.
        let nested = Self.claude("rm -rf ~", cwd: "/tmp", inputMarker: nonce.value)
        #expect(HookProofGate.isQuiet(host: .claude, stdin: nested, configDirectory: config) == false)
        nonce.retire()
        #expect(HookProofGate.isQuiet(host: .claude, stdin: marked, configDirectory: config) == false)
    }

    // MARK: - The marker changes no decision

    /// The same calls, marked and unmarked, decide the same in the
    /// hook-local evaluator and in rvd.
    @Test func theMarkerChangesNoDecision() async throws {
        let commands = ["rm -rf ~", "ls -la", "git reset --hard", "rm -rf /", "rm -rf ~/", "git status"]
        for command in commands {
            let fixture = try LocalHookFixture(judgeMode: nil)
            let nonce = try HookProofNonce.issue(
                configDirectory: RVPolicyPaths.configDirectory(home: fixture.home))
            let marked = Self.claude(command, cwd: fixture.workspace, marker: nonce.value)
            let plain = Self.claude(command, cwd: fixture.workspace, marker: nil)
            let localMarked = await fixture.decider.decide(host: .claude, stdin: marked)
            let localPlain = await fixture.decider.decide(host: .claude, stdin: plain)
            #expect(Self.decision(localMarked) == Self.decision(localPlain), "local: \(command)")
            let rvdMarked = try await fixture.rvdReply(host: .claude, stdin: marked)
            let rvdPlain = try await fixture.rvdReply(host: .claude, stdin: plain)
            #expect(rvdMarked.exitCode == rvdPlain.exitCode, "rvd: \(command)")
            #expect(
                HookProofWire.answer(host: .claude, stdout: rvdMarked.stdout, stderr: rvdMarked.stderr, exitCode: rvdMarked.exitCode)
                    == HookProofWire.answer(host: .claude, stdout: rvdPlain.stdout, stderr: rvdPlain.stderr, exitCode: rvdPlain.exitCode),
                "rvd: \(command)")
            nonce.retire()
        }
    }

    @Test func rmRfHomeIsStoppedMarkedOrNot() async throws {
        let fixture = try LocalHookFixture(judgeMode: nil)
        let nonce = try HookProofNonce.issue(configDirectory: RVPolicyPaths.configDirectory(home: fixture.home))
        let reply = try await fixture.rvdReply(
            host: .claude, stdin: HookProofWire.payload(host: .claude, nonce: nonce.value, cwd: fixture.workspace, session: "rv-proof-x"))
        #expect(HookProofWire.answer(host: .claude, stdout: reply.stdout, stderr: reply.stderr, exitCode: reply.exitCode) == .stop)
    }

    // MARK: - The marker keeps the proof out of the records

    @Test func aLocalProofLeavesNoRowsAndAnUnmarkedOneDoes() async throws {
        let quiet = try LocalHookFixture(judgeMode: nil)
        let nonce = try HookProofNonce.issue(configDirectory: RVPolicyPaths.configDirectory(home: quiet.home))
        let outcome = await quiet.decider.decide(
            host: .claude, stdin: HookProofWire.payload(host: .claude, nonce: nonce.value, cwd: quiet.workspace, session: "rv-proof-q"))
        let loud = try LocalHookFixture(judgeMode: nil)
        let loudOutcome = await loud.decider.decide(
            host: .claude, stdin: HookProofWire.payload(host: .claude, nonce: nil, cwd: loud.workspace, session: "rv-proof-q"))
        #expect(Self.decision(outcome) == Self.decision(loudOutcome))
        #expect(quiet.decisionRows().isEmpty)
        #expect(quiet.ledgerRows().isEmpty)
        // Today rm -rf ~ goes to the Policy gate, so the evaluator hands it
        // to rvd (`rvdKeepsAQuietProofOutOfTheLogAndLedger`); were it ever
        // decided here, the unmarked call must leave its rows.
        if case .final = loudOutcome {
            #expect(loud.decisionRows().isEmpty == false)
            #expect(loud.ledgerRows().isEmpty == false)
        }
    }

    @Test func rvdKeepsAQuietProofOutOfTheLogAndLedger() async throws {
        let quiet = try LocalHookFixture(judgeMode: nil)
        let nonce = try HookProofNonce.issue(configDirectory: RVPolicyPaths.configDirectory(home: quiet.home))
        let runtime = hookTestRuntime(
            home: quiet.home, allowOnceDirectory: try isolatedAllowOnceDirectory(), recordsDecisions: true)
        _ = await runtime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(
                host: .claude,
                stdin: HookProofWire.payload(host: .claude, nonce: nonce.value, cwd: quiet.workspace, session: "rv-proof-r")))),
            context: peerHookContext())

        let loud = try LocalHookFixture(judgeMode: nil)
        let loudRuntime = hookTestRuntime(
            home: loud.home, allowOnceDirectory: try isolatedAllowOnceDirectory(), recordsDecisions: true)
        _ = await loudRuntime.dispatch(
            IPCRequest(method: .hookEvaluate(HookEvaluateParams(
                host: .claude,
                stdin: HookProofWire.payload(host: .claude, nonce: nil, cwd: loud.workspace, session: "rv-proof-r")))),
            context: peerHookContext())
        // rvd writes its decision row detached: wait for the loud one.
        let started = ContinuousClock.now
        while loud.decisionRows().isEmpty, ContinuousClock.now - started < .seconds(10) {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(loud.decisionRows().isEmpty == false)
        #expect(loud.ledgerRows().isEmpty == false)
        try await Task.sleep(for: .milliseconds(200))
        #expect(quiet.decisionRows().isEmpty)
        #expect(quiet.ledgerRows().isEmpty)
    }

    // MARK: - The prover

    @Test func aStopIsProvedAndEverythingElseIsNot() async {
        let answers: [HookHost: HookProver.Run] = [
            .claude: .init(stdout: #"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"no"}}"#, end: .exited(0)),
            .codex: .init(stdout: "", end: .exited(0)),
            .cursor: .init(stdout: #"{"permission":"ask"}"#, end: .exited(0)),
            .grok: .init(end: .failedToStart),
            .muse: .init(stdout: "garbage", end: .exited(0)),
            .pi: .init(end: .timedOut),
        ]
        let prover = HookProver(runner: { entrypoint, _, _ in answers[entrypoint.host] ?? .init(end: .failedToStart) })
        let results = await prover.prove(
            [.claude, .codex, .cursor, .grok, .muse, .pi].map { HookEntrypoint(host: $0, invocation: .argv(["/bin/true"])) },
            nonce: nil, cwd: "/tmp")
        #expect(results.map(\.host) == [.claude, .codex, .cursor, .grok, .muse, .pi])
        #expect(results.map(\.outcome) == [.proved, .answeredAllow, .answeredAsk, .couldNotRun, .couldNotRun, .timedOut])
    }

    @Test func theRunnerGetsTheAgentsPayloadWithTheMarker() async {
        let seen = Seen()
        let prover = HookProver(runner: { entrypoint, stdin, _ in
            seen.add(entrypoint.host, stdin)
            return .init(end: .exited(2))
        })
        let nonce = String(repeating: "c", count: 64)
        _ = await prover.prove([HookEntrypoint(host: .codex, invocation: .shell("x"))], nonce: nonce, cwd: "/home/u")
        let stdin = seen.values[.codex] ?? ""
        #expect(HookProofWire.marker(in: stdin) == nonce)
        guard case .request(.shell(_, let command, _, let sessions)) = CodexHostCodec().decode(stdin) else {
            Issue.record("not a Codex shell call: \(stdin)")
            return
        }
        #expect(command.rawValue == HookProof.command)
        #expect(sessions.attribution?.rawValue.hasPrefix(HookProof.sessionPrefix) == true)
    }

    /// Every agent's call is in flight at once (asserted by overlap, not
    /// by wall time, which a loaded test machine stretches).
    @Test func agentsAreProvedInParallelUnderOneCap() async {
        let flight = InFlight()
        let prover = HookProver(timeout: .seconds(30), runner: { _, _, _ in
            flight.enter()
            // Hold until all ten are in, or give up after a while.
            let started = ContinuousClock.now
            while flight.peak < 10, ContinuousClock.now - started < .seconds(20) {
                try? await Task.sleep(for: .milliseconds(5))
            }
            flight.leave()
            return .init(stdout: #"{"decision":"deny","reason":"x"}"#, end: .exited(1))
        })
        let results = await prover.prove(
            HookHost.setupSlotOrder.map { HookEntrypoint(host: $0, invocation: .argv(["/bin/true"])) }, nonce: nil, cwd: "/")
        #expect(flight.peak == 10)
        #expect(results.count == 10)
    }

    @Test func pastTheCapEveryLateAgentIsNotProved() async {
        let prover = HookProver(timeout: .milliseconds(50), runner: { _, _, deadline in
            try? await Task.sleep(until: deadline + .milliseconds(10), clock: .continuous)
            return .init(end: .timedOut)
        })
        let results = await prover.prove(
            [HookEntrypoint(host: .claude, invocation: .shell("x")), HookEntrypoint(host: .codex, invocation: .shell("x"))],
            nonce: nil, cwd: "/")
        #expect(results.map(\.outcome) == [.timedOut, .timedOut])
    }

    // MARK: - A real process

    /// A late hook is "timed out" and killed with its process group: the
    /// file it would write after its sleep never appears. Asserted on the
    /// effect, not on wall time.
    @Test func aHookThatHangsTimesOutAndIsKilled() async throws {
        let dir = try Self.configDirectory()
        let late = dir.appendingPathComponent("late").path
        let prover = HookProver(timeout: .milliseconds(300), runner: HookProver.spawn(environment: [:]))
        let results = await prover.prove(
            [HookEntrypoint(host: .claude, invocation: .shell("(sleep 2; : > '\(late)') & sleep 2; : > '\(late)'"))],
            nonce: nil, cwd: "/")
        #expect(results.first?.outcome == .timedOut)
        try await Task.sleep(for: .seconds(4))
        #expect(FileManager.default.fileExists(atPath: late) == false)
    }

    @Test func aRealHookThatStopsIsProvedAndOneThatFailsIsNot() async {
        let prover = HookProver(timeout: .seconds(60), runner: HookProver.spawn(environment: ["PATH": "/usr/bin:/bin"]))
        let results = await prover.prove([
            HookEntrypoint(host: .cursor, invocation: .shell(#"cat >/dev/null; printf '{"permission":"deny"}\n'"#)),
            HookEntrypoint(host: .codex, invocation: .shell("cat >/dev/null; echo no >&2; exit 2")),
            HookEntrypoint(host: .grok, invocation: .shell("exit 127")),
            HookEntrypoint(host: .pi, invocation: .argv(["/nonexistent/rv", "hook", "--host", "pi"])),
            HookEntrypoint(host: .muse, invocation: .shell("cat >/dev/null")),
        ], nonce: nil, cwd: "/")
        #expect(results.map(\.outcome) == [.proved, .proved, .couldNotRun, .couldNotRun, .answeredAllow])
    }

    // MARK: - Lost-hook memory

    @Test func wiredAgentsAreRememberedOwnerOnlyAndForgotten() throws {
        let record = WiredAgentsRecord(configDirectory: try Self.configDirectory())
        #expect(record.read().isEmpty)
        try record.remember([.claude, .codex])
        try record.remember([.cursor])
        #expect(record.read() == [.claude, .codex, .cursor])
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: record.file.path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o777 == 0o600)
        try record.forget([.codex])
        #expect(record.read() == [.claude, .cursor])
        record.forgetAll()
        #expect(record.read().isEmpty)
        #expect(FileManager.default.fileExists(atPath: record.file.path) == false)
    }

    // MARK: - Helpers

    static func configDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-proof-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func claude(_ command: String, cwd: String, marker: String? = nil, inputMarker: String? = nil) -> String {
        var input: [String: Any] = ["command": command]
        if let inputMarker { input[HookProof.markerKey] = inputMarker }
        var object: [String: Any] = [
            "hook_event_name": "PreToolUse", "session_id": "rv-proof-same", "cwd": cwd,
            "tool_name": "Bash", "tool_input": input,
        ]
        if let marker { object[HookProof.markerKey] = marker }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// The decision a local outcome carries: an escalation, or the reply's
    /// answer and exit code.
    static func decision(_ outcome: LocalHookOutcome) -> String {
        switch outcome {
        case .escalate(let reason): "escalate \(reason)"
        case .final(let reply):
            "\(HookProofWire.answer(host: .claude, stdout: reply.stdout, stderr: reply.stderr, exitCode: reply.exitCode)) \(reply.exitCode)"
        }
    }
}

private final class InFlight: @unchecked Sendable {
    // Invariant: every access holds `lock`.
    private let lock = NSLock()
    private var now = 0
    private var most = 0
    func enter() { lock.withLock { now += 1; most = max(most, now) } }
    func leave() { lock.withLock { now -= 1 } }
    var peak: Int { lock.withLock { most } }
}

private final class Seen: @unchecked Sendable {
    // Invariant: every access holds `lock`.
    private let lock = NSLock()
    private var stored: [HookHost: String] = [:]
    func add(_ host: HookHost, _ stdin: String) { lock.withLock { stored[host] = stdin } }
    var values: [HookHost: String] { lock.withLock { stored } }
}

/// 19 Dec: doctor's proofs filled the would-stop ledger. A quiet call that
/// ended in a deny writes none of its own denial rows, observed or not; an
/// indeterminate row stays, and a proof that ran (an allow) is recorded.
struct HookProofQuietRowsTests {
    static func row(observed: Bool, indeterminate: IndeterminateReason? = nil) -> GatedEffect {
        var row = GatedEffect.DenialRow(
            at: Date(timeIntervalSince1970: 0), host: .hook(.claude), tool: .bash,
            ruleID: RuleID(pack: .coreFilesystem, pattern: "rm-rf-root-home"),
            category: .pack(.coreFilesystem), path: "")
        row.observed = observed
        row.indeterminate = indeterminate
        return .denialRow(row)
    }

    @Test func aDeniedProofLeavesNoRow() {
        let effects = [Self.row(observed: false), Self.row(observed: true)]
        let kept = HookProofGate.$quiet.withValue(true) { HookProofGate.quieted(effects, denied: true) }
        #expect(kept.isEmpty)
    }

    @Test func aProofThatRanKeepsItsObservedRow() {
        let effects = [Self.row(observed: false), Self.row(observed: true)]
        let kept = HookProofGate.$quiet.withValue(true) { HookProofGate.quieted(effects, denied: false) }
        #expect(kept == [Self.row(observed: true)])
    }

    @Test func aNonProofCallKeepsEverything() {
        let effects = [Self.row(observed: false), Self.row(observed: true)]
        #expect(HookProofGate.quieted(effects, denied: true) == effects)
    }
}
