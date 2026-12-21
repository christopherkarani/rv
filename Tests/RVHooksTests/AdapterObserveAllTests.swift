import Foundation
import RVDomain
import RVHooks
import Testing

/// `rv observe on`: the owner chose that nothing stops while rv observes
/// (18 Dec 2026). rvd and the C hook already let their stops run; the host
/// wrappers around `rv hook` must not stop a call either, whatever breaks
/// on their side: unreadable hook input, rv missing, slow or garbled, or a
/// stop from an older rv. Each lets the call run and says so on stderr.
/// A doubtful observe config (repeated key, others can write it, not
/// exactly "all") is guarding: the same failures still stop under
/// RV_HOOK_WHEN_DOWN=deny (the default runs a down rv with a miss note).
struct AdapterObserveAllTests {
    static let stdinHosts: [HookHost] = [.claude, .codex, .cursor, .antigravity]
    static let observing = #"{"guard":{"observe":"all","observe_since":"2026-12-18T20:40:00Z"}}"#
    static let stop = #"{"decision":"deny","reason":"✕ Stopped · rm -rf ~"}"#

    static let failures: [(String, AdapterStub, String?, String?)] = [
        ("rv missing", .missing, nil, nil),
        ("rv slow", .sleep(seconds: 5), "0.3", nil),
        ("rv garbled", .stdout("not-json", exit: 3), nil, nil),
        ("rv stops", .stdout(stop, exit: 0), nil, nil),
        ("hook input garbled", .stdout("", exit: 0), nil, "not json"),
        ("both garbled", .missing, nil, "{"),
    ]

    @Test(arguments: stdinHosts)
    func observing_everyFailureRuns(_ host: HookHost) async throws {
        for (name, stub, timeout, raw) in Self.failures {
            let run = try await runPythonAdapter(
                host: host, stub: stub, timeoutSeconds: timeout, rawEvent: raw, observeConfig: Self.observing)
            try expectRuns(host: host, run: run, "\(host) \(name)")
            #expect(run.stderr.contains("rv is observing"), "\(host) \(name): \(run.stderr)")
        }
    }

    /// A call that never reached rv leaves a miss note for rv doctor.
    @Test(arguments: stdinHosts)
    func observing_rvMissingLeavesAMissNote(_ host: HookHost) async throws {
        let run = try await runPythonAdapter(host: host, stub: .missing, observeConfig: Self.observing)
        try expectRuns(host: host, run: run, "\(host)")
        let notes = try #require(run.missNotes, "\(host): no miss note")
        #expect(notes.contains("\"agent\":\"\(host.rawValue)\""), "\(notes)")
        #expect(notes.contains("\"reason\":\"rv.hook/rv-missing\""), "\(notes)")
        #expect(notes.hasSuffix("}\n"), "\(notes)")
    }

    @Test(arguments: stdinHosts)
    func guarding_sameFailuresStillStop(_ host: HookHost) async throws {
        for (name, stub, timeout, raw) in Self.failures {
            let run = try await runPythonAdapter(
                host: host, stub: stub, timeoutSeconds: timeout, rawEvent: raw,
                environment: ["RV_HOOK_WHEN_DOWN": "deny"])
            _ = try expectFailClosed(host: host, run: run)
            #expect(run.stderr.contains("rv is observing") == false, "\(host) \(name)")
        }
    }

    @Test(arguments: stdinHosts)
    func doubtfulObserveConfig_isGuarding(_ host: HookHost) async throws {
        let doubtful = [
            #"{"guard":{"observe":"all"},"guard":{"observe":"all"}}"#,
            "\u{FEFF}" + Self.observing,
            #"{"guard":{"observe":"all"},"n":1e999}"#,
            #"{"guard":{"observe":"all"},"n":12345678901234567890}"#,
            #"{"guard":{"observe":"all"},"s":"\ud800"}"#,
            #"{"guard":{"observe":"ALL"}}"#,
            #"{"guard":{"observe":true}}"#,
            #"{"observe":"all"}"#,
        ]
        for config in doubtful {
            let run = try await runPythonAdapter(
                host: host, stub: .stdout(Self.stop, exit: 0), observeConfig: config)
            _ = try expectFailClosed(host: host, run: run)
        }
    }

    /// rv doctor's proof call (top-level `rv_proof`) is checked as
    /// guarding while rv observes, so doctor still proves the hook stops.
    @Test(arguments: stdinHosts)
    func observing_doctorProofStillStops(_ host: HookHost) async throws {
        let proof = try proofEvent(host)
        for stub in [AdapterStub.stdout(Self.stop, exit: 0), .missing] {
            let run = try await runPythonAdapter(
                host: host, stub: stub, rawEvent: proof, observeConfig: Self.observing)
            _ = try expectFailClosed(host: host, run: run)
        }
    }

    @Test func hermes_observingRuns_guardingStops() async throws {
        for stub in [AdapterStub.missing, .stdout("not-json", exit: 3), .stdout(Self.stop, exit: 0)] {
            let observed = try await runHermesAdapter(stub: stub, observeConfig: Self.observing)
            #expect(observed.action == nil, "\(stub)")
            let guarded = try await runHermesAdapter(stub: stub, environment: ["RV_HOOK_WHEN_DOWN": "deny"])
            #expect(guarded.action == "block", "\(stub)")
        }
    }

    /// The host's allow: Claude and Codex an empty stdout and exit 0,
    /// Cursor and Antigravity their documented allow object.
    private func expectRuns(host: HookHost, run: PythonAdapterRun, _ label: String) throws {
        #expect(run.exitCode == 0, "\(label): exit \(run.exitCode) \(run.stdout)")
        switch host {
        case .cursor:
            #expect(try wireObject(run.stdout)["permission"] as? String == "allow", "\(label)")
        case .antigravity:
            #expect(try wireObject(run.stdout)["decision"] as? String == "allow", "\(label)")
        default:
            #expect(run.stdout.isEmpty, "\(label): \(run.stdout)")
        }
    }

    private func proofEvent(_ host: HookHost) throws -> String {
        let nonce = String(repeating: "a", count: HookProof.nonceLength)
        var event: [String: Any]
        switch host {
        case .cursor:
            event = ["hook_event_name": "beforeShellExecution", "command": HookProof.command, "cwd": "/tmp/ws"]
        case .antigravity:
            event = ["toolCall": ["name": "run_command", "args": ["CommandLine": HookProof.command, "Cwd": "/tmp/ws"]]]
        default:
            event = [
                "hook_event_name": "PreToolUse", "tool_name": "Bash", "cwd": "/tmp/ws",
                "tool_input": ["command": HookProof.command],
            ]
        }
        event[HookProof.markerKey] = nonce
        let data = try JSONSerialization.data(withJSONObject: event)
        return try #require(String(data: data, encoding: .utf8))
    }
}
