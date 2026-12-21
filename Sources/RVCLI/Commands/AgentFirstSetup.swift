import Foundation
import RVDomain
import RVPolicy
import RVTheme
import ArgumentParser
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Second CLI cut: setup runs itself on the first `rv claude`. When rvd
/// was never registered on this machine (no LaunchAgent plist, no systemd
/// unit), a person at a terminal gets one line and `rv setup`'s own
/// lines, then the agent starts. An agent's run, CI and pipes never set
/// anything up (`KeysGate`); they start as before.
enum AgentFirstSetup {
    /// `◆ First run: setting rv up on this machine`.
    static let line = CommandVocabulary.Glyph.rv.rawValue + " First run: setting rv up on this machine"

    /// Setup runs when rvd's service file is missing and the gate is open.
    static func shouldRun(serviceFileExists: Bool, gate: KeysGate) -> Bool {
        serviceFileExists == false && gate == .open
    }

    /// Runs `rv setup` in this process when `shouldRun` says so, without
    /// the keys step that follows a typed setup (the box asks for what it
    /// needs). Never fails the launch: setup's own lines say what failed.
    static func runIfNeeded(home: HomeDirectory, palette: Palette) async {
        let environment = CLIProcess.environment()
        let interactive = isatty(STDIN_FILENO) == 1 && isatty(STDERR_FILENO) == 1
        let gate = KeysGate.decide(
            interactive: interactive, agents: AgentHostMarkers.callingHosts(in: environment),
            ci: (environment["CI"] ?? "").isEmpty == false)
        let exists = FileManager.default.fileExists(atPath: OwnedPaths(home: home).evaluateServiceFile)
        guard shouldRun(serviceFileExists: exists, gate: gate) else { return }
        let glyph = CommandVocabulary.Glyph.rv.rawValue
        CommandContext.writeStderr(palette.heading + glyph + palette.reset + String(line.dropFirst(glyph.count)) + "\n")
        let resolved = CeremonyCLI.appearance(json: false, robot: false, plain: false, noColor: false)
        guard let setup = try? Setup.parse([]) else { return }
        let outcome = await setup.setupOutcome(
            intent: SetupIntent(
                kind: .install, force: false, appearance: resolved.appearance, animate: resolved.animate,
                ceremonyKind: .fromInstallEnvironment(), observe: false, json: false),
            clock: LiveSetupCeremonyClock(),
            write: CeremonyCLI.stdoutWriter(),
            mcpHint: Setup.liveMCPHint)
        CeremonyCLI.write(outcome)
    }
}
