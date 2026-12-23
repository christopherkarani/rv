import ArgumentParser
import Foundation
import RVAnalytics
import RVDomain
import RVHistory
import RVPolicy
import RVTheme

/// `rv analytics [on|off]`: the opt-out for rv's anonymized counts (Chris
/// approved the mockup, 2026-12-22). `AnalyticsRun` holds the logic.
struct AnalyticsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "analytics",
        abstract: "Turn rv's anonymized usage counts off or on."
    )

    @Argument(help: "on or off. Without it, shows whether analytics is on.")
    var state: String?

    @OptionGroup
    var format: FormatFlags

    func validate() throws {
        if let state, state != "on", state != "off" {
            throw ValidationError("expected on or off")
        }
    }

    func run() async throws {
        guard let env = SetupEnvironment.live() else {
            try CommandContext.failHomeMissing(command: "analytics")
        }
        let palette = CeremonyCLI.appearance(
            json: false, robot: false, plain: format.plain || format.json || format.robot, noColor: format.noColor
        ).appearance.palette
        let world = AnalyticsRun.World(
            configDirectory: URL(fileURLWithPath: OwnedPaths(home: env.home).configDirectory, isDirectory: true), environment: CLIProcess.environment())
        let ink = Ink(palette)
        switch state {
        case "on"?: try CeremonyCLI.emit(await AnalyticsRun.set(enabled: true, world, ink: ink, owner: AnalyticsRun.liveOwner))
        case "off"?: try CeremonyCLI.emit(await AnalyticsRun.set(enabled: false, world, ink: ink, owner: AnalyticsRun.liveOwner))
        default: try CeremonyCLI.emit(AnalyticsRun.status(world, ink: ink))
        }
    }
}

/// What `rv analytics` shows and writes. Off is `analytics.enabled: false`
/// in config.json, the same switch the README documents; rvd reads it
/// before each send, so it takes effect without a restart.
enum AnalyticsRun {
    struct World: Sendable {
        var configDirectory: URL
        var environment: [String: String]
    }

    /// Why analytics is off, or nil when it is on.
    enum Off: Equatable {
        case config
        case environment(String)
        case noKey
    }

    static func off(_ world: World) -> Off? {
        if AnalyticsCredentials.apiKey(environment: world.environment).isEmpty { return .noKey }
        if let value = world.environment["DO_NOT_TRACK"], value.isEmpty == false, value != "0" {
            return .environment("DO_NOT_TRACK")
        }
        if AnalyticsPreferences.optedOut(environment: world.environment) { return .environment("RV_ANALYTICS") }
        let paths = AnalyticsPaths(configDirectory: world.configDirectory)
        return AnalyticsPreferences.load(from: paths).isEnabled ? nil : .config
    }

    /// `Analytics  ON  anonymized counts · never commands, paths or keys`,
    /// then the one command that changes it.
    static func status(_ world: World, ink: Ink) -> SetupOutcome {
        let lines: [String]
        switch off(world) {
        case nil:
            lines = [
                "  \(ink.name("Analytics"))  \(ink.pill(.on))  \(ink.detail("anonymized counts · never commands, paths or keys"))",
                "  \(ink.detail("Opt out:")) \(ink.command("rv analytics off"))",
            ]
        case .config?:
            lines = [
                "  \(ink.name("Analytics"))  \(ink.pill(.off))  \(ink.detail("nothing is sent"))",
                "  \(ink.detail("Back on:")) \(ink.command("rv analytics on"))",
            ]
        case .environment(let name)?:
            lines = ["  \(ink.name("Analytics"))  \(ink.pill(.off))  \(ink.detail("\(name) is set, so nothing is sent"))"]
        case .noKey?:
            lines = ["  \(ink.name("Analytics"))  \(ink.pill(.off))  \(ink.detail("this build sends nothing"))"]
        }
        return SetupOutcome(stdout: lines.joined(separator: "\n") + "\n", exitCode: 0)
    }

    /// The owner check: Touch ID or the password at rvd's prompt on macOS,
    /// the login password checked by rvd elsewhere. Tests pass their own.
    typealias OwnerCheck = @Sendable (String) async throws -> OwnerApproval

    static let liveOwner: OwnerCheck = { summary in
        try await OwnerConfirmation.check(summary, sheet: "turn rv analytics on")
    }

    /// On sends counts again, so only the owner turns it on ("Only you,
    /// with Touch ID", Chris); a refusal changes nothing. Off tightens and
    /// asks nobody.
    static func set(enabled: Bool, _ world: World, ink: Ink, owner: OwnerCheck) async -> SetupOutcome {
        let authority: ChangeAuthority
        if enabled {
            do {
                authority = .owner(try await owner("turn rv analytics on"))
            } catch {
                return SetupOutcome(
                    stdout: "", stderr: OwnerConfirmation.refusalText(error), exitCode: OwnerConfirmation.refusalExitCode)
            }
        } else {
            authority = .notAsked
        }
        do throws(ObserveConfigWriteError) {
            try HostModeStore(configDirectory: world.configDirectory).setAnalytics(enabled: enabled, by: authority)
        } catch {
            switch error {
            case .unreadable:
                return SetupOutcome(
                    stdout: "", stderr: ConfigUnreadableRefusal.message, exitCode: ConfigUnreadableRefusal.exitCode)
            case .unrecorded(let unrecorded):
                return SetupOutcome(
                    stdout: "", stderr: ConfigChangeRefusal.message(command: "analytics", unrecorded),
                    exitCode: ConfigChangeRefusal.exitCode(unrecorded.reason))
            case .unwritable:
                return SetupOutcome(
                    stdout: "", stderr: CLIErrorLine.text("rv could not write config.json, so analytics did not change"),
                    exitCode: EX_CANTCREAT)
            }
        }
        let line: String
        if enabled == false {
            line = "  \(ink.done) Analytics off   \(ink.detail("back on:")) \(ink.command("rv analytics on"))"
        } else if case .environment(let name)? = off(world) {
            line = "  \(ink.watched) Analytics stays off   \(ink.detail("\(name) is set"))"
        } else {
            line = "  \(ink.done) Analytics on   \(ink.detail("anonymized counts · opt out:")) \(ink.command("rv analytics off"))"
        }
        return SetupOutcome(stdout: line + "\n", exitCode: 0)
    }
}
