import Foundation
import RVDomain
import RVIPC
import RVPolicy
import Synchronization
import Testing
@testable import RVService

/// rvd under load: eight agents each make one hook call a second for
/// about 25 s while spinner threads keep every core busy. Every call must
/// be answered (none timed out or failed) and the 99th percentile answer
/// must stay under 300 ms: the uptime plan's bar for rvd's own work, far
/// below the 7 s hook budget.
///
/// Calls are open-loop: each is sent at its own scheduled second whether
/// or not earlier calls have answered, so a stall shows up as latency on
/// every call behind it instead of as calls never sent. The mix is what an
/// agent sends: shell allows and denies (deny writes the audit chain and
/// the denial ledger), and file-tool Edit, Write and Read checks (the file
/// door). The runtime uses the real hook budget.
///
/// A wall-clock test: it lives in `Scripts/ci-timing-tests.txt`, so CI
/// runs it in the non-blocking timing step and on the nightly job, where a
/// shared runner's bad minute warns instead of failing a PR.
/// `RV_LOAD_TEST_SECONDS` changes its length (default 25).
@Suite("rvd load", .serialized, .timeLimit(.minutes(3)))
struct RVDLoadTests {
    static let agents = 8
    static let p99Bar: Duration = .milliseconds(300)

    @Test func eightAgentsOnBusyCoresAreAllAnsweredInTime() async throws {
        let seconds = ProcessInfo.processInfo.environment["RV_LOAD_TEST_SECONDS"].flatMap(Int.init) ?? 25
        let homeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-load-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: homeURL.appendingPathComponent(".config/rv", isDirectory: true), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: homeURL) }
        let workspace = homeURL.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let home = try #require(HomeDirectory(validating: homeURL.path))
        let runtime = hookTestRuntime(
            home: home, allowOnceDirectory: try isolatedAllowOnceDirectory(), hookBudget: HookDeadline.budget)

        // Warm: the first call compiles the packs.
        for call in Self.calls(workspace: workspace.path) {
            _ = await Self.send(call, to: runtime)
        }

        let spinners = Spinners(count: ProcessInfo.processInfo.activeProcessorCount)
        defer { spinners.stop() }
        let clock = ContinuousClock()
        let start = clock.now.advanced(by: .milliseconds(200))
        let calls = Self.calls(workspace: workspace.path)
        let outcomes = await withTaskGroup(of: Outcome.self) { group in
            for agent in 0..<Self.agents {
                for second in 0..<seconds {
                    // Agents spread across each second, as real agents are.
                    let at = start.advanced(by: .seconds(second) + .milliseconds(agent * 1_000 / Self.agents))
                    let call = calls[(agent + second) % calls.count]
                    group.addTask {
                        try? await Task.sleep(until: at, clock: .continuous)
                        return await Self.send(call, to: runtime, scheduled: at)
                    }
                }
            }
            var all: [Outcome] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        spinners.stop()

        let latencies = outcomes.map(\.latency).sorted()
        let missed = outcomes.filter { $0.answered == false }
        let p50 = Self.percentile(latencies, 0.50)
        let p99 = Self.percentile(latencies, 0.99)
        let wake = Self.percentile(outcomes.map(\.wakeLate).sorted(), 0.99)
        print(
            "rvd load: \(outcomes.count) calls, \(Self.agents) agents, \(seconds) s, "
                + "\(spinners.count) spinners on \(ProcessInfo.processInfo.activeProcessorCount) cores: "
                + "p50 \(Self.ms(p50)) ms, p99 \(Self.ms(p99)) ms, max \(Self.ms(latencies.last ?? .zero)) ms, "
                + "missed \(missed.count), p99 send lateness \(Self.ms(wake)) ms")
        #expect(outcomes.count == Self.agents * seconds)
        #expect(missed.isEmpty, "missed calls: \(missed.map(\.detail))")
        #expect(p99 < Self.p99Bar, "p99 \(Self.ms(p99)) ms is over \(Self.ms(Self.p99Bar)) ms")
    }

    // MARK: - Calls

    struct Outcome: Sendable {
        var latency: Duration
        /// How late the call was sent after its scheduled time (the test's
        /// own task waking on the same busy machine); reported, not judged.
        var wakeLate: Duration
        var answered: Bool
        var detail: String
    }

    /// Shell allow, shell deny, file-tool Edit (allow), Write to `.env`
    /// (deny), Read: one stdin each, as Claude Code sends them.
    static func calls(workspace: String) -> [String] {
        func encode(_ object: [String: Any]) -> String {
            String(decoding: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), as: UTF8.self)
        }
        func shell(_ command: String) -> String {
            encode([
                "hook_event_name": "PreToolUse", "session_id": "load-1", "cwd": workspace,
                "tool_name": "Bash", "tool_input": ["command": command],
            ])
        }
        func file(_ tool: String, _ path: String) -> String {
            var input: [String: Any] = ["file_path": path]
            if tool == "Edit" { input["old_string"] = "a"; input["new_string"] = "b" }
            if tool == "Write" { input["content"] = "x" }
            return encode([
                "hook_event_name": "PreToolUse", "session_id": "load-1", "cwd": workspace,
                "tool_name": tool, "tool_input": input,
            ])
        }
        return [
            shell("git status"),
            file("Edit", workspace + "/main.swift"),
            shell("git reset --hard"),
            file("Write", workspace + "/.env"),
            shell("ls -la && swift build"),
            file("Read", workspace + "/README.md"),
        ]
    }

    static func send(
        _ stdin: String, to runtime: ServiceRuntime, scheduled: ContinuousClock.Instant? = nil
    ) async -> Outcome {
        let sent = ContinuousClock.now
        let request = IPCRequest(method: .hookEvaluate(HookEvaluateParams(
            host: .claude, stdin: stdin, clientSemver: ProtocolVersion.serviceSemver)))
        // Served as rvd's transports serve a frame: on its own lane.
        let (response, answeredAt) = await servedOnALane {
            await runtime.dispatch(request, context: peerHookContext(), receivedAt: sent)
        }
        let latency = answeredAt - sent
        let wakeLate = scheduled.map { max(.zero, sent - $0) } ?? .zero
        guard case .hookEvaluate(let reply) = response.result else {
            return Outcome(latency: latency, wakeLate: wakeLate, answered: false, detail: "\(response.result)")
        }
        // A timeout reply is a call the hook would have shown as missed.
        let timedOut = (reply.stdout + reply.stderr).contains(HookDoor.timeoutReason)
        return Outcome(
            latency: latency, wakeLate: wakeLate,
            answered: timedOut == false && latency < HookDeadline.budget,
            detail: timedOut ? "timed out after \(ms(latency)) ms" : "answered in \(ms(latency)) ms")
    }

    static func percentile(_ sorted: [Duration], _ fraction: Double) -> Duration {
        guard sorted.isEmpty == false else { return .zero }
        let index = min(sorted.count - 1, Int((Double(sorted.count) * fraction).rounded(.up)) - 1)
        return sorted[max(0, index)]
    }

    static func ms(_ duration: Duration) -> Int {
        let (seconds, attoseconds) = duration.components
        return Int(seconds) * 1_000 + Int(attoseconds / 1_000_000_000_000_000)
    }
}

/// Threads that spin until stopped, one per core: every core stays busy,
/// as when an agent runs a build beside rvd.
final class Spinners: Sendable {
    let count: Int
    private let running = Atomic<Bool>(true)
    private let stopped = Atomic<Int>(0)

    init(count: Int) {
        self.count = count
        for _ in 0..<count {
            let thread = Thread { [self] in
                var x: UInt64 = 0
                while running.load(ordering: .relaxed) {
                    x &+= 1
                }
                _ = x
                stopped.add(1, ordering: .relaxed)
            }
            thread.start()
        }
    }

    func stop() {
        running.store(false, ordering: .relaxed)
    }
}
