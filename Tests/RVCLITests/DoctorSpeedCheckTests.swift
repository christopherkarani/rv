#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVPresentation
import RVService
import RVTheme
import Synchronization
import Testing
@testable import RVCLI
import RVHooks

/// rv doctor's speed piece through its seams: the timed check, today's
/// hook miss notes, two rvds or a stale socket, the restart fix, and the
/// redacted report.
struct DoctorSpeedCheckTests {
    // MARK: The timed check

    @Test func sendsTwentyAndTimesEach() async {
        let calls = Mutex(0)
        let timing = await DoctorSpeedCheck.time(probe: {
            calls.withLock { $0 += 1 }
            return true
        })
        #expect(calls.withLock { $0 } == 20)
        #expect(timing.sent == 20)
        #expect(timing.answeredMs.count == 20)
        #expect(timing.isSlow == false)
    }

    @Test func aSickRvdCostsAFewSecondsNotTwentyBudgets() async {
        let calls = Mutex(0)
        let timing = await DoctorSpeedCheck.time(budget: .milliseconds(150), probe: {
            calls.withLock { $0 += 1 }
            try? await Task.sleep(for: .milliseconds(100))
            return false
        })
        // No call starts once the budget is spent: a few, never all 20.
        let made = calls.withLock { $0 }
        #expect(made >= 1 && made <= 3)
        #expect(timing.sent == made)
        #expect(timing.unanswered == made)
        #expect(timing.isSlow)
    }

    // MARK: Hook miss notes

    @Test func todaysNotesAndARecentOne() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15 08:00 UTC
        let notes = [
            HookMissNote(at: 1_800_000_000 - 86_400, agent: "claude", reason: "rv.hook/timeout"),
            HookMissNote(at: 1_800_000_000 - 7_200, agent: "claude", reason: "rv.hook/timeout", waitedMs: 8_004),
            HookMissNote(at: 1_800_000_000 - 600, agent: "codex", reason: "rv.hook/untrusted"),
        ]
        let misses = DoctorSpeedCheck.misses(notes, now: now, calendar: calendar)
        #expect(misses.today == [
            DoctorMiss(time: "06:00", kind: .slow, waitedMs: 8_004),
            DoctorMiss(time: "07:50", kind: .untrusted),
        ])
        #expect(misses.recent)
        #expect(DoctorSpeedCheck.misses(Array(notes.prefix(2)), now: now, calendar: calendar).recent == false)
    }

    /// `rv observe on`: notes from its start on are commands that ran, and
    /// an overruled stop (`rv.observe/ran`) is rvd not finishing a check,
    /// never "too slow" or "stopped".
    @Test func observingNotesRanUnchecked() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let since = Date(timeIntervalSince1970: 1_800_000_000 - 3_600)
        let notes = [
            HookMissNote(at: 1_800_000_000 - 7_200, agent: "claude", reason: "rv.hook/timeout"),
            HookMissNote(at: 1_800_000_000 - 1_200, agent: "claude", reason: "rv.hook/unreachable"),
            HookMissNote(at: 1_800_000_000 - 600, agent: "codex", reason: HookMissNote.observeRan),
            HookMissNote(at: 1_800_000_000 - 300, agent: "codex", reason: HookMissNote.observeRan),
            HookMissNote(at: 1_800_000_000 - 200, agent: "claude", reason: "rv.hook/rv-missing"),
        ]
        let view = DoctorSpeedCheck.view(
            timing: nil, notes: notes, instances: nil, now: now, calendar: calendar, observingSince: since)
        // rv.hook/rv-missing is a wrapper's note (6f3bfd80): the call ran
        // unchecked, like an overruled stop.
        #expect(view.missesToday.map(\.kind) == [.slow, .down, .unchecked, .unchecked, .unchecked])
        #expect(view.missesToday.map(\.ran) == [false, true, true, true, true])
        let lines = view.findings.map(\.what)
        // Doctor shows one miss line (68ff21dd); its detail tells the kinds apart.
        #expect(lines.count == 1, "\(lines)")
        #expect(view.findings.first?.body == ["1 too slow, 1 not running, 3 not fully checked · last at 07:56"])
    }

    // MARK: Two rvds or a stale socket

    final class FakeProcesses: Sendable {
        let running: Mutex<Set<Int32>>
        let signals = Mutex<[String]>([])
        let removed = Mutex<[String]>([])
        let ignoresTerm: Set<Int32>
        init(_ pids: Set<Int32>, ignoresTerm: Set<Int32> = []) {
            running = Mutex(pids)
            self.ignoresTerm = ignoresTerm
        }

        func probe(socket: RvdInstanceProbe.Socket, removes: Bool = true) -> RvdInstanceProbe {
            RvdInstanceProbe(
                pids: { self.running.withLock { Array($0).sorted() } },
                socket: { socket },
                isRvd: { pid in self.running.withLock { $0.contains(pid) } },
                signal: { pid, signal in
                    self.signals.withLock { $0.append("\(signal == SIGTERM ? "TERM" : "KILL") \(pid)") }
                    if signal == SIGKILL || self.ignoresTerm.contains(pid) == false {
                        self.running.withLock { _ = $0.remove(pid) }
                    }
                    return true
                },
                removeStaleSocket: { path in
                    self.removed.withLock { $0.append(path) }
                    return removes
                })
        }
    }

    @Test func twoRvdsAreSeenAndOnlyTheExtraIsStopped() {
        let processes = FakeProcesses([412, 977])
        let probe = processes.probe(socket: .serving(pid: 412))
        let instances = probe.instances()
        #expect(instances == DoctorRvdInstances(pids: [412, 977], servingPid: 412))
        #expect(instances?.toStop == [977])
        let left = probe.cleanup(stop: [977], socket: nil, grace: .milliseconds(50))
        #expect(left.left.isEmpty)
        #expect(left.removedSocket == false)
        #expect(processes.signals.withLock { $0 } == ["TERM 977"])
        #expect(processes.running.withLock { $0 } == [412])
    }

    @Test func aStaleSocketIsRemovedAndAStubbornRvdIsKilled() {
        let processes = FakeProcesses([412], ignoresTerm: [412])
        let probe = processes.probe(socket: .stale(path: "/run/user/1/rv/evaluate.sock"))
        let instances = probe.instances()
        #expect(instances?.staleSocket == "/run/user/1/rv/evaluate.sock")
        #expect(instances?.toStop == [412])
        _ = probe.cleanup(stop: [412], socket: "/run/user/1/rv/evaluate.sock", grace: .milliseconds(50))
        #expect(processes.signals.withLock { $0 } == ["TERM 412", "KILL 412"])
        #expect(processes.removed.withLock { $0 } == ["/run/user/1/rv/evaluate.sock"])
    }

    @Test func aPidThatIsNoLongerRvdIsNeverSignalled() {
        let processes = FakeProcesses([412])
        let probe = processes.probe(socket: .absent)
        _ = probe.cleanup(stop: [977], socket: nil, grace: .milliseconds(10))
        #expect(processes.signals.withLock { $0 }.isEmpty)
    }

    @Test func theLiveSocketProbeTellsStaleFromAbsent() throws {
        let path = "/tmp/rv-speed-\(getpid()).sock"
        defer { unlink(path) }
        #expect(RvdInstanceProbe.probeSocket(path) == .absent)
        // A bound socket nothing listens on: what a crashed rvd leaves.
        #if os(Linux)
        let fd = Glibc.socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in path.utf8.enumerated() { raw[index] = byte }
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        try #require(bound == 0)
        #expect(RvdInstanceProbe.probeSocket(path) == .stale(path: path))
        #expect(listen(fd, 1) == 0)
        if case .serving(let pid) = RvdInstanceProbe.probeSocket(path) {
            #if os(Linux)
            #expect(pid == getpid())
            #endif
        } else {
            Issue.record("a listening socket must read as serving")
        }
    }

    /// A container without an init never collects a process that ended.
    @Test(arguments: [
        ("62609 (rvd) S 1 62609 62609 0 -1 4227340", true), ("62609 (rvd) R 1 62609", true),
        ("62609 (rvd) Z 1 62609 62609 0 -1 4227340", false), ("62609 (rvd) X 1 62609", false),
        ("62609 (rvd-old) S 1 62609", false), ("7 (rvd) S) S 1 7", false), ("7 (a (rvd) S 1 7", false), ("", false),
    ])
    func anRvdThatEndedIsNotRunning(_ line: String, _ runs: Bool) {
        #expect(RvdInstanceProbe.runs("rvd", procStat: line) == runs)
    }

    // MARK: The restart fix

    final class Recorder: Sendable {
        let items = Mutex<[String]>([])
    }

    static func fix(
        timing: DoctorSpeedTiming, restartFails: String? = nil, sampled: Recorder,
        processes: FakeProcesses = FakeProcesses([412])
    ) -> DoctorSpeedFix {
        DoctorSpeedFix(
            instances: processes.probe(socket: .serving(pid: 412)),
            restart: { restartFails },
            retime: { timing },
            sample: { pid, path in
                sampled.items.withLock { $0.append("\(pid) \(path)") }
                return true
            },
            stateDirectory: "/state",
            clock: { Date(timeIntervalSince1970: 1_800_000_000) })
    }

    @Test func aRestartThatWorksIsTimedAgain() async {
        let sampled = Recorder()
        let fast = DoctorSpeedTiming(answeredMs: Array(repeating: 9, count: 19) + [31], sent: 20)
        let lines = await Self.fix(timing: fast, sampled: sampled).perform(.restart, ink: Ink(colorOffPalette))
        #expect(lines.count == 1)
        // The fake restart takes no time: under 100 ms no time is shown.
        #expect(lines[0] == "✓ Restarted rvd · 20 of 20 answered under 50 ms")
        #expect(sampled.items.withLock { $0 }.isEmpty)
        #expect(DoctorSpeedFix.resultLines(fast, seconds: 1.4, ink: Ink(colorOffPalette))
            == ["✓ Restarted rvd · 20 of 20 answered under 50 ms [1.4s]"])
    }

    @Test func stillSlowIsACrossAndKeepsASample() async {
        let sampled = Recorder()
        let slow = DoctorSpeedTiming(answeredMs: Array(repeating: 900, count: 20), sent: 20)
        let lines = await Self.fix(timing: slow, sampled: sampled).perform(.restart, ink: Ink(colorOffPalette))
        #expect(lines[0].hasPrefix("✕ Still slow after a restart · 20 of 20 answered under 1.0s, middle 900 ms, slowest 900 ms"))
        #expect(lines.contains { $0.contains("rv doctor --report") })
        #expect(lines.contains { $0.contains("sample") } == true)
        #expect(sampled.items.withLock { $0 } == ["412 /state/rvd-sample-20270115-080000.txt"])
    }

    @Test func aRestartThatFailsIsNeverATick() async {
        let sampled = Recorder()
        let fast = DoctorSpeedTiming(answeredMs: [9], sent: 1)
        let lines = await Self.fix(timing: fast, restartFails: "systemctl failed", sampled: sampled)
            .perform(.restart, ink: Ink(colorOffPalette))
        #expect(lines.first == "✕ rvd didn't restart · systemctl failed")
        #expect(lines.contains { $0.hasPrefix("✓") } == false)
    }

    @Test func cleanupStopsTheExtraThenRestarts() async {
        let sampled = Recorder()
        let processes = FakeProcesses([412, 977])
        let fast = DoctorSpeedTiming(answeredMs: [9], sent: 1)
        let lines = await Self.fix(timing: fast, sampled: sampled, processes: processes)
            .perform(.cleanup(stop: [977], socket: "/run/user/1/rv/evaluate.sock"), ink: Ink(colorOffPalette))
        #expect(lines[0] == "✓ Stopped the extra rvd")
        #expect(lines[1] == "✓ Removed the stale socket")
        #expect(lines[2].hasPrefix("✓ Restarted rvd"))
        #expect(processes.running.withLock { $0 } == [412])
    }

    /// The tick is for a socket that went. One a new rvd took meanwhile
    /// says nothing; one still stale says how to remove it.
    @Test func aSocketThatStayedIsNeverATick() async {
        let path = "/run/user/1/rv/evaluate.sock"
        for (socket, says) in [(RvdInstanceProbe.Socket.stale(path: path), true), (.serving(pid: 412), false)] {
            var fix = Self.fix(
                timing: DoctorSpeedTiming(answeredMs: [9], sent: 1), sampled: Recorder(), processes: FakeProcesses([412]))
            fix.instances = FakeProcesses([412]).probe(socket: socket, removes: false)
            let lines = await fix.perform(.cleanup(stop: [], socket: path), ink: Ink(colorOffPalette))
            #expect(lines.contains { $0.contains("Removed the stale socket") } == false)
            #expect(lines.contains { $0.contains("The stale socket is still there") } == says)
            #expect(lines.contains { $0.contains("rm ") && $0.contains(path) } == says)
        }
    }

    // MARK: Hook stops leave a note (Swift fallback)

    @Test func aStopTheDaemonCausedIsNotedWithoutTheCommand() async throws {
        let notes = Mutex<[HookMissNote]>([])
        var client = try isolatedClient(transport: nil)
        client.missNotes = { note in notes.withLock { $0.append(note) } }
        let stdin = #"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"rm -rf ~/secret"}}"#
        let wire = await client.hookEvaluate(host: .codex, stdin: stdin, whenDown: .deny)
        #expect(wire.exitCode == 2)
        // No transport proves nothing about rvd (`.connection`): the
        // default stops it too, and notes it the same way.
        let ran = await client.hookEvaluate(host: .codex, stdin: stdin, whenDown: .allow)
        #expect(ran.exitCode == 2)
        let noted = notes.withLock { $0 }
        #expect(noted.count == 2)
        #expect(noted.last?.reason == "rv.hook/connection")
        #expect(noted.first?.agent == "codex")
        #expect(noted.first?.reason == "rv.hook/connection")
        let line = try #require(noted.first.flatMap(HookMissNotes.line))
        #expect(line.contains("rm") == false && line.contains("secret") == false)
    }

    @Test func observeAndTheNativeAskLeaveNoNote() {
        #expect(HookDaemonFallback.notesMiss(host: .claude, failure: .unreachable, mode: .allow, ownerObserves: true) == false)
        #expect(HookDaemonFallback.notesMiss(host: .claude, failure: .stopped, mode: .ask, ownerObserves: true) == false)
        #expect(HookDaemonFallback.notesMiss(host: .codex, failure: .stopped, mode: .ask, ownerObserves: true))
        // Every host that got its own prompt, not only Claude and Cursor.
        for failure in [HookDaemonFailure.unreachable, .stopped] {
            for host in HookHost.allCases {
                let asks = HookDaemonFallback.wire(host: host, failure: failure, mode: .ask, owner: .unknown)
                    != HookDaemonFallback.wire(host: host, failure: failure, mode: .deny, owner: .unknown)
                #expect(asks == [.claude, .cursor, .pi, .opencode].contains(host), "\(host)")
                #expect(HookDaemonFallback.notesMiss(host: host, failure: failure, mode: .ask, ownerObserves: false) == !asks, "\(host)")
            }
        }
        for failure in HookDaemonFailure.allCases where failure != .unreachable && failure != .stopped {
            #expect(HookDaemonFallback.notesMiss(host: .claude, failure: failure, mode: .ask, ownerObserves: true))
        }
    }

    @Test func aFailedNoteNeverChangesTheStop() async throws {
        var noting = try isolatedClient(transport: nil)
        noting.missNotes = { _ in }
        let quiet = try isolatedClient(transport: nil)
        for host in HookHost.allCases {
            let a = await noting.hookEvaluate(host: host, stdin: "{}", whenDown: .allow)
            let b = await quiet.hookEvaluate(host: host, stdin: "{}", whenDown: .allow)
            #expect(a == b, "\(host)")
        }
    }

    // MARK: rv doctor --report

    @Test func theReportHoldsNoHomePathsButRvsOwnAndNoKeys() {
        let home = "/Users/chris"
        let text = """
            Binary Images: /Users/chris/.local/bin/rvd and /Users/chris/.local/bin/rv-workspace-host
            state /Users/chris/.config/rv/hook-misses.jsonl
            open /Users/chris/Documents/taxes-2026.pdf and /Users/chrisx/notes
            other /home/alice/.ssh/id_ed25519 and /Users/bob/x
            env OPENAI_API_KEY=sk-proj-abcdefghijklmnopqrstuvwx ghp_abcdefghijklmnopqrstuvwxyz0123
            Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payload
            aws AKIAABCDEFGHIJKLMNOP token 3f9a8c7d6e5f4a3b2c1d0e9f8a7b6c5d4e3f2a1b
            frame 0x0000000104a2b3c4 rvd`ServiceRuntime.dispatch + 120
            """
        let out = DoctorReport.redact(text, home: home)
        #expect(out.contains("~/.local/bin/rvd"))
        #expect(out.contains("~/.local/bin/rv-workspace-host"))
        #expect(out.contains("~/.config/rv/hook-misses.jsonl"))
        #expect(out.contains("taxes") == false)
        #expect(out.contains("Documents") == false)
        #expect(out.contains("chrisx") == false)
        #expect(out.contains("alice") == false)
        #expect(out.contains("bob") == false)
        #expect(out.contains("sk-proj") == false)
        #expect(out.contains("ghp_") == false)
        #expect(out.contains("eyJ") == false)
        #expect(out.contains("AKIA") == false)
        #expect(out.contains("3f9a8c7d6e5f") == false)
        #expect(out.contains("rvd`ServiceRuntime.dispatch + 120"))
        #expect(out.contains("/Users/chris") == false)
    }

    @Test func theReportIsVersionsTimingsAndCountsOnly() {
        let facts = DoctorReport.Facts(
            written: Date(timeIntervalSince1970: 1_800_000_000),
            rvVersion: "rv 0.4.1", rvdVersion: "1.0.0", rvdState: "running", system: "Darwin 25.0.0 arm64",
            timing: DoctorSpeedTiming(answeredMs: [9, 12], sent: 2),
            notes: [
                HookMissNote(at: 1_799_990_000, agent: "claude", reason: "rv.hook/timeout", waitedMs: 8_010),
                HookMissNote(at: 1_799_990_060, agent: "codex", reason: "rv.hook/timeout"),
            ],
            instances: DoctorRvdInstances(pids: [412]), sample: "Call graph:\n  rvd`main")
        let text = DoctorReport.text(facts)
        #expect(text.contains("rv        rv 0.4.1"))
        #expect(text.contains("rvd       running · api 1.0.0"))
        #expect(text.contains("speed     2 of 2 answered under 20 ms · middle 9 ms · slowest 12 ms"))
        #expect(text.contains("timings   9 12 (ms)"))
        #expect(text.contains("2027-01-15 rv.hook/timeout  2"))
        #expect(text.contains("claude  rv.hook/timeout  8010 ms"))
        #expect(text.contains("rvd`main"))
    }

    @Test func theReportFileIsOwnerOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rv-report-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let facts = DoctorReport.Facts(
            written: Date(timeIntervalSince1970: 1_800_000_000), rvVersion: "rv 0.4.1", rvdVersion: nil,
            rvdState: "not answering", system: "Linux", timing: nil, notes: [], instances: nil, sample: nil)
        let path = try DoctorReport.write(facts, home: "/home/c", stateDirectory: dir.path)
        #expect(path.hasSuffix("/doctor-report-20270115-080000.txt"))
        var info = stat()
        #expect(stat(path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        #expect(try String(contentsOfFile: path, encoding: .utf8).contains("speed     not timed"))
    }
}
