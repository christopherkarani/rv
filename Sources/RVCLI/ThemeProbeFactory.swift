#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVPolicy
import RVTheme

enum ThemeProbeFactory {
    static func make(
        jsonFlag: Bool,
        robotFlag: Bool,
        plainFlag: Bool,
        noColorFlag: Bool,
        stdinIsTTY: Bool,
        stdoutIsTTY: Bool,
        environment: [String: String],
        terminal channel: any TerminalQueryChannel = UnavailableTerminalChannel()
    ) -> ThemeProbe {
        let terminal = TTYPair(stdinIsTTY: stdinIsTTY, stdoutIsTTY: stdoutIsTTY)
        let forbid = OutputForbid(
            json: jsonFlag,
            robot: robotFlag,
            plain: plainFlag,
            ci: environment["CI"] != nil,
            noColor: OutputForbid.NoColor(
                flag: noColorFlag,
                env: environment["NO_COLOR"] != nil,
                termDumb: environment["TERM"] == "dumb"
            )
        )
        let asked: any TerminalQueryChannel = BackgroundProbe.isRemoteSession(environment: environment)
            ? UnavailableTerminalChannel() : channel
        return ThemeProbe(
            terminal: terminal,
            forbid: forbid,
            columns: stdoutColumns(stdoutIsTTY: stdoutIsTTY),
            background: BackgroundProbe.detect(
                preference: ThemePreference(environment: environment),
                terminal: terminal,
                forbid: forbid,
                channel: asked
            ),
            depth: ColorDepth(environment: environment, stdoutIsTTY: stdoutIsTTY),
            powers: TerminalPowers(
                environment: environment,
                isTerminal: stdoutIsTTY,
                quiet: forbid.ci || AgentHostMarkers.underAnAgent(in: environment)
                    || environment["RV_NO_MOTION"].map { $0.isEmpty == false && $0 != "0" } == true
            )
        )
    }

    static func live(
        jsonFlag: Bool,
        robotFlag: Bool,
        plainFlag: Bool,
        noColorFlag: Bool
    ) -> ThemeProbe {
        make(
            jsonFlag: jsonFlag,
            robotFlag: robotFlag,
            plainFlag: plainFlag,
            noColorFlag: noColorFlag,
            stdinIsTTY: CLIProcess.stdinIsTTY(),
            stdoutIsTTY: CLIProcess.stdoutIsTTY(),
            environment: CLIProcess.environment(),
            terminal: CLIProcess.terminalQueryChannel()
        )
    }
}

/// stdout's width in columns, or 80 off a terminal.
func terminalColumns(isTerminal: Bool) -> Int {
    stdoutColumns(stdoutIsTTY: isTerminal)
}

private func stdoutColumns(stdoutIsTTY: Bool) -> Int {
    guard stdoutIsTTY else { return 80 }
    var size = winsize()
#if canImport(Glibc)
    let request = UInt(TIOCGWINSZ)
#else
    let request = TIOCGWINSZ
#endif
    guard ioctl(CLIProcess.stdoutFileDescriptor(), request, &size) == 0, size.ws_col > 0 else {
        return 80
    }
    return Int(size.ws_col)
}

/// stdout's height in rows, or 0 off a terminal or when it can't be read.
func terminalRows(isTerminal: Bool) -> Int {
    guard isTerminal else { return 0 }
    var size = winsize()
#if canImport(Glibc)
    let request = UInt(TIOCGWINSZ)
#else
    let request = TIOCGWINSZ
#endif
    guard ioctl(CLIProcess.stdoutFileDescriptor(), request, &size) == 0 else { return 0 }
    return Int(size.ws_row)
}
