import ArgumentParser
import Foundation
import RVDomain
import RVPresentation
import RVTheme
import Testing
@testable import RVCLI

/// The one look's agent contract (Chris, 2026-12-20): a pipe gets words,
/// JSON only with --json, bare `rv why` explains the last stop, bare `rv`
/// off a terminal prints the status lines, nothing to undo is not a failure.
@Suite("the one look: agent contract")
struct OneLookContractTests {
    private static let now = Date(timeIntervalSince1970: 1_764_252_000)

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    // MARK: Bare rv why

    @Test func bareWhyWithNothingStoppedSaysSoAndExitsZero() async throws {
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: try isolatedHome(), output: capture) {
            let command = try Explain.parse([])
            await #expect(throws: ExitCode(0)) { try await command.run() }
        }
        #expect(capture.stdout == "> Nothing stopped in the last 7 days. Ask about a command: rv why '<command>'\n")
        #expect(capture.stderr.isEmpty)
    }

    @Test func bareWhyJSONWithNothingStoppedIsFoundFalse() async throws {
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: try isolatedHome(), output: capture) {
            let command = try Explain.parse(["--json"])
            await #expect(throws: ExitCode(0)) { try await command.run() }
        }
        let object = try #require(try JSONSerialization.jsonObject(with: Data(capture.stdout.utf8)) as? [String: Any])
        #expect(object["schema"] as? String == DecisionStoryRobotPayload.schema)
        #expect(object["found"] as? Bool == false)
    }

    // MARK: rv status --json

    private static func statusJSON(_ inputs: StatusInputs) throws -> [String: Any] {
        let model = StatusViewModel(inputs, now: now, calendar: utc)
        let text = try RobotJSON.encode(StatusRobotPayload(model, inputs: inputs))
        #expect(text.contains("\n") == false)
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func statusJSONCarriesTheStatusFactsAndTheNextStep() throws {
        let inputs = StatusInputs(
            version: "0.3.0", service: .running, agents: [.claude: .enforce, .codex: .observe],
            events: [StatusEvent(time: Self.now.addingTimeInterval(-120), agent: "claude", stopped: true,
                                 what: "core.git:reset-hard")],
            secrets: 2, consoleConnected: true)
        let json = try Self.statusJSON(inputs)
        #expect(Set(json.keys) == [
            "schema", "version", "service", "agents", "observing_all", "today", "week", "last", "keys",
            "console_connected", "next",
        ])
        #expect(json["schema"] as? String == "rv.status.v1")
        #expect((json["week"] as? [Int])?.count == 7)
        #expect(json["version"] as? String == "0.3.0")
        #expect(json["service"] as? String == "running")
        #expect(json["agents"] as? [String: String] == ["claude": "enforce", "codex": "observe"])
        #expect(json["observing_all"] as? Bool == false)
        let today = try #require(json["today"] as? [String: Any])
        #expect(today["recorded"] as? Bool == true)
        #expect(today["checked"] == nil)
        #expect(today["stopped"] as? Int == 1)
        #expect(today["would_stop"] as? Int == 0)
        let last = try #require(json["last"] as? [String: String])
        #expect(last == ["age": "2m", "agent": "claude", "what": "core.git:reset-hard", "verdict": "stopped"])
        #expect(json["keys"] as? Int == 2)
        #expect(json["console_connected"] as? Bool == true)
        let next = try #require(json["next"] as? [String: Any])
        // A stop today points at it.
        #expect(next["command"] as? String == "rv why")
        #expect(next["say"] as? String == "see why")
        #expect(next["needs_you"] as? Bool == false)
    }

    @Test func statusJSONBeforeSetupAsksForThePerson() throws {
        let json = try Self.statusJSON(StatusInputs(
            version: "0.3.0", service: .notInstalled, agents: [:], events: [], secrets: 0, consoleConnected: false))
        #expect(json["service"] as? String == "not_installed")
        #expect(json["last"] == nil)
        let next = try #require(json["next"] as? [String: Any])
        #expect(next["command"] as? String == "rv setup")
        #expect(next["needs_you"] as? Bool == true)
        let down = try Self.statusJSON(StatusInputs(
            version: "0.3.0", service: .down, agents: [.claude: .enforce], events: [], secrets: 0,
            consoleConnected: false))
        #expect(down["service"] as? String == "down")
    }

    @Test func statusTakesJSON() throws {
        let parsed = try #require(try RV.parseAsRoot(["status", "--json"]) as? StatusSummary)
        #expect(parsed.json)
    }

    // MARK: Bare rv

    @Test(arguments: [(false, false), (true, false), (false, true)])
    func bareRvOffATerminalPrintsTheStatusLines(stdin: Bool, stdout: Bool) {
        #expect(BareRV.route(stdinIsTTY: stdin, stdoutIsTTY: stdout, environment: ["TERM": "xterm-256color"]) == .status)
    }

    // MARK: rv undo

    @Test func undoWithNothingKeptIsNotAFailure() async throws {
        try await withCLIProcess(home: try isolatedHome()) {
            let command = try Undo.parse([])
            try await command.run()
        }
    }
}
