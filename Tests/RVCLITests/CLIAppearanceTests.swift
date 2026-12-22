import Testing
import RVTheme
@testable import RVCLI

/// The one look (2026-12-20): CI gets the words a person sees, without
/// colour. JSON comes only from --json / --robot.
@Test func cliAppearance_ciGetsWordsWithoutColour() {
    let appearance = CLIAppearance.resolve(
        probe: operatorProbe(ci: true, stdoutIsTTY: true),
        requested: .automatic
    )
    #expect(appearance == .pretty(colorOffPalette))
}

@Test func cliAppearance_aPipeGetsWordsWithoutColour() {
    let appearance = CLIAppearance.resolve(
        probe: operatorProbe(stdoutIsTTY: false),
        requested: .automatic
    )
    #expect(appearance == .pretty(colorOffPalette))
}

@Test func cliAppearance_jsonFlagIsRobotEvenOnATerminal() {
    let appearance = CLIAppearance.resolve(
        probe: operatorProbe(json: true, stdoutIsTTY: true),
        requested: .automatic
    )
    #expect(appearance == .robot)
}

@Test func cliAppearance_ttyAutomaticWithoutCIIsPretty() {
    let probe = operatorProbe(ci: false, stdoutIsTTY: true, noColor: true)
    let appearance = CLIAppearance.resolve(probe: probe, requested: .automatic)
    #expect(appearance == .pretty(colorOffPalette))
}

@Test func cliAppearance_robotFlagIsRobot() {
    let appearance = CLIAppearance.resolve(
        probe: operatorProbe(robot: true, stdoutIsTTY: true),
        requested: .robot
    )
    #expect(appearance == .robot)
}

@Test func serviceStatus_textFollowsAppearance() throws {
    let report = ServiceStatusReport(state: "down", fallback: "down")
    let text = try ServiceStatusCommand.text(report, appearance: .robot)
    let robot = try ServiceStatusCommand.robotText(report)
    #expect(text == robot)
    #expect(
        try ServiceStatusCommand.text(report, appearance: .pretty(colorOffPalette))
            == ServiceStatusCommand.plainText(report)
    )
}

private func operatorProbe(
    json: Bool = false,
    robot: Bool = false,
    ci: Bool = false,
    stdoutIsTTY: Bool,
    noColor: Bool = false
) -> ThemeProbe {
    ThemeProbe(
        terminal: TTYPair(stdinIsTTY: true, stdoutIsTTY: stdoutIsTTY),
        forbid: OutputForbid(
            json: json,
            robot: robot,
            plain: false,
            ci: ci,
            noColor: OutputForbid.NoColor(flag: noColor, env: false, termDumb: false)
        )
    )
}
