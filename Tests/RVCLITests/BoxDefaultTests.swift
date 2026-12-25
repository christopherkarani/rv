import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import Testing
@testable import RVCLI
import RVIPC

/// L5: boxed by default is opt-in (Q6), and turning it on or off is the
/// owner's alone: a terminal, then the owner check.
@Suite("rv box default")
struct BoxDefaultTests {
    /// A terminal with colour off, so the words compare as typed.
    static let plain = ["NO_COLOR": "1", "TERM": "xterm-256color"]

    @Test func itIsOffUntilTheOwnerTurnsItOn() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            try await BoxDefaultFlow.run(.show, supportsBoxes: true)
        }
        #expect(capture.stdout == """
            ◆ rv · boxed by default is off · a boxed agent's changes land in your project when it exits
              > take them back: rv undo
              > turn it on: rv box default on

            """)
        #expect(BoxDefaultSetting.isOn(home: home) == false)
        // `rv opencode` is a front door like `rv claude`: boxed either way.
        #expect(OpenCodeRun.startsBoxed(executable: nil, workspace: nil, home: home))
    }

    @Test("where no launch asks first, it says what happens instead of offering the setting")
    func nothingToTurnOn() {
        #expect(BoxDefaultText.status(on: false, supported: false) == """
            ◆ rv · a boxed agent's changes land in your project when it exits
              > take them back: rv undo

            """)
        #expect(BoxDefaultText.macOnly.text == """
            ✕ There is nothing to turn on here: on Linux a boxed agent's changes land in your project when it exits.
              > take them back: rv undo

            """)
    }

    @Test(arguments: [true, false])
    func withoutATerminalNothingChanges(on: Bool) async throws {
        let home = try isolatedHome()
        if on == false { try BoxDefaultSetting.write(true, home: home) }
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, ownerAuthOutcome: .authenticated, output: capture) {
            await #expect(throws: ExitCode(OwnerConfirmation.refusalExitCode)) {
                try await BoxDefaultFlow.run(.turn(on: on), supportsBoxes: true)
            }
        }
        let word = on ? "on" : "off"
        #expect(capture.stderr == """
            ✕ Only you can turn boxed by default \(word), at your terminal.
              > type it in Terminal: rv box default \(word)

            """)
        #expect(BoxDefaultSetting.isOn(home: home) == (on == false))
    }

    @Test func atATerminalItStillNeedsTheOwner() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, environment: Self.plain, stdinIsTTY: true, stdoutIsTTY: true, output: capture) {
            await #expect(throws: ExitCode(OwnerConfirmation.refusalExitCode)) {
                try await BoxDefaultFlow.run(.turn(on: true), supportsBoxes: true)
            }
        }
        #expect(capture.stderr.contains("Turn boxed by default on needs owner authentication"))
        #expect(BoxDefaultSetting.isOn(home: home) == false)
    }

    @Test func theOwnerTurnsItOn_andHearsWhichAgentsItReaches() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(
            home: home, environment: Self.plain, stdinIsTTY: true, stdoutIsTTY: true,
            ownerAuthOutcome: .authenticated, output: capture
        ) {
            try await BoxDefaultFlow.run(.turn(on: true), supportsBoxes: true)
        }
        #expect(capture.stdout == """
              ✓ Boxed by default is on. rv opencode --workspace or --executable asks before its changes land.
                any other boxed agent's changes land in your project when it exits; rv undo takes them back
              ◐ claude isn't boxed yet: rv hears its tool calls, not its start · rv box claude boxes it
              ◐ codex isn't boxed yet: rv hears its tool calls, not its start · rv box codex boxes it
              ◐ cursor isn't boxed yet: it's an app, and rv can't start an app in a box
              > Undo: rv box default off

            """)
        #expect(BoxDefaultSetting.isOn(home: home))
        #expect(OpenCodeRun.startsBoxed(executable: nil, workspace: nil, home: home))
        // Typed flags keep the launch as typed.
        #expect(OpenCodeRun.startsBoxed(executable: "/opt/homebrew/bin/opencode", workspace: nil, home: home) == false)
        // The change is in the audit log, with how the owner was checked.
        let audit = try String(contentsOf: RVPolicyPaths.configDirectory(home: home).appendingPathComponent("audit.jsonl"), encoding: .utf8)
        #expect(audit.contains("box.default"))
        #expect(audit.contains(OwnerConfirmation.testAuthorization))

        let status = CLIOutputCapture()
        try await withCLIProcess(home: home, output: status) {
            try await BoxDefaultFlow.run(.show, supportsBoxes: true)
        }
        #expect(status.stdout == """
            ◆ rv · boxed by default is on · rv opencode --workspace or --executable asks before its changes land
                any other boxed agent's changes land in your project when it exits; rv undo takes them back
              ✓ opencode · rv opencode starts in a box
              ◐ claude isn't boxed yet: rv hears its tool calls, not its start · rv box claude boxes it
              ◐ codex isn't boxed yet: rv hears its tool calls, not its start · rv box codex boxes it
              ◐ cursor isn't boxed yet: it's an app, and rv can't start an app in a box
              > turn it off: rv box default off

            """)
    }

    @Test func theOwnerTurnsItOff() async throws {
        let home = try isolatedHome()
        try BoxDefaultSetting.write(true, home: home)
        let capture = CLIOutputCapture()
        try await withCLIProcess(
            home: home, environment: Self.plain, stdinIsTTY: true, stdoutIsTTY: true,
            ownerAuthOutcome: .authenticated, output: capture
        ) {
            try await BoxDefaultFlow.run(.turn(on: false), supportsBoxes: true)
        }
        #expect(capture.stdout == """
              ✓ Boxed by default is off. A boxed agent's changes land in your project when it exits.
              > take them back: rv undo
              > Turn it back on: rv box default on

            """)
        #expect(BoxDefaultSetting.isOn(home: home) == false)
    }

    @Test func alreadyThereAsksNobody() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(home: home, output: capture) {
            try await BoxDefaultFlow.run(.turn(on: false), supportsBoxes: true)
        }
        #expect(capture.stdout == "  ✓ Boxed by default is already off.\n")
    }

    @Test(arguments: [
        (false, "✕ Boxes run on macOS only today"), (true, "✕ There is nothing to turn on here: on Linux"),
    ])
    func whereBoxesCantRunItWontTurnOn(agentsBoxed: Bool, refusal: String) async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(
            home: home, environment: Self.plain, stdinIsTTY: true, stdoutIsTTY: true,
            ownerAuthOutcome: .authenticated, output: capture
        ) {
            await #expect(throws: ExitCode(1)) {
                try await BoxDefaultFlow.run(.turn(on: true), supportsBoxes: false, agentsBoxed: agentsBoxed)
            }
        }
        #expect(capture.stderr.hasPrefix(refusal))
        #expect(BoxDefaultSetting.isOn(home: home) == false)
    }

    /// The refusal goes to stderr, so stderr decides its colour: a
    /// terminal on stdout must not paint a captured or piped stderr.
    @Test func aRefusalIsPlainWhenStderrIsNotATerminal() async throws {
        let home = try isolatedHome()
        let capture = CLIOutputCapture()
        try await withCLIProcess(
            home: home, environment: ["TERM": "xterm-256color"], stdinIsTTY: true, stdoutIsTTY: true,
            ownerAuthOutcome: .authenticated, output: capture
        ) {
            await #expect(throws: ExitCode(1)) {
                try await BoxDefaultFlow.run(.turn(on: true), supportsBoxes: false, agentsBoxed: false)
            }
        }
        #expect(capture.stderr.hasPrefix("✕ Boxes run on macOS only today"))
        #expect(capture.stderr.contains("\u{1B}[") == false)
    }

    @Test func anUnreadableSettingIsOff() throws {
        let home = try isolatedHome()
        let url = BoxDefaultSetting.url(home: home)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{not json".utf8).write(to: url)
        #expect(BoxDefaultSetting.isOn(home: home) == false)
    }

    @Test func theWordsParse() {
        #expect(BoxPlan.target(["default"]) == .success(.defaultSwitch(.show)))
        #expect(BoxPlan.target(["default", "on"]) == .success(.defaultSwitch(.turn(on: true))))
        #expect(BoxPlan.target(["default", "off"]) == .success(.defaultSwitch(.turn(on: false))))
        #expect(BoxPlan.target(["done"]) == .success(.done))
        #expect(BoxPlan.target(["done", "--help"]) == .success(.done))
        #expect(BoxPlan.target(["--", "done"]) == .success(.command("done", arguments: [])))
        guard case .failure(let maybe) = BoxPlan.target(["default", "maybe"]),
              case .failure(let extra) = BoxPlan.target(["done", "now"]),
              case .failure(let wall) = BoxPlan.target(["done", "--linux"])
        else {
            Issue.record("default, done and walls must refuse stray words")
            return
        }
        #expect(maybe.text == "✕ rv box default takes on or off.\n  > rv box default on\n")
        #expect(extra.text == "✕ rv box done takes no now.\n  > rv box done\n")
        #expect(wall.text == "✕ rv box done takes no --linux, --mac or --profile.\n  > rv box done\n")
        #expect(BoxPlan.checkFlags(linux: false, mac: true, profile: nil, target: .defaultSwitch(.show))?.text
            == "✕ rv box default takes no --linux, --mac or --profile.\n  > rv box default\n")
    }

    @Test func theBoxedLineIsTheOnlySign() {
        let launch = BoxLaunch(
            wall: .cage, project: "/Users/chris/code/app", executable: "/opt/homebrew/bin/opencode", arguments: [],
            hook: .opencode, profile: nil, keys: .placeholders(["ANTHROPIC_API_KEY"]))
        #expect(BoxPlan.boxedLine(launch, home: "/Users/chris")
            == "◆ boxed · ~/code/app · keys via rv · public HTTPS only\n")
        var keyless = launch
        keyless.keys = .none(next: "rv init")
        #expect(BoxPlan.boxedLine(keyless, home: "/Users/chris")
            == "◆ boxed · ~/code/app · no keys staged · public HTTPS only\n  > rv init\n")
        #expect(launch.agentName == "opencode")
    }
}
