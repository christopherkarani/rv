import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check everything, and fix what it can."
    )

    @OptionGroup
    var format: FormatFlags

    @Flag(name: .long, help: "Every fact: each agent, the service, rules, settings and box leftovers.")
    var details = false

    @Flag(name: .long, help: "Write a redacted report (versions, rvd's timings, stopped-command counts) and print its path.")
    var report = false

    func run() async throws {
        let ctx = CommandContext.current(command: "doctor", format: format)
        if report {
            try await DoctorReportRun.run(ctx: ctx)
            return
        }
        let collect = {
            await DoctorRun.collect(
                environment: { DoctorEnvironment.live() },
                client: ServiceClient.probing(home: ctx.home),
                appearance: ctx.appearance,
                details: details
            )
        }
        guard let outcome = await collect() else {
            try ctx.failHomeMissing()
        }
        // Second CLI cut: doctor fixes what it finds. At a terminal, and
        // never in an agent's run or CI, one question runs every fix it
        // can make itself (`rv setup` or `rv service restart`, and
        // stopping box helpers from an older rv), then doctor checks again.
        if let plan = outcome.repair, Self.mayAsk(environment: CLIProcess.environment()) {
            let palette = ctx.appearance.palette
            CommandContext.writeStdout(outcome.stdout)
            var ran = false
            if plan.count > 0 {
                CommandContext.writeStderr(Self.question(plan, palette: palette))
                if DoctorRepair.accepts(readLine()) {
                    await Self.perform(plan, palette: palette, home: ctx.home)
                    ran = true
                } else if plan.admin.isEmpty {
                    throw ExitCode(outcome.exitCode)
                }
            }
            // Guardrail 7: every admin fix behind one password prompt,
            // with the list shown first.
            if plan.admin.isEmpty == false {
                CommandContext.writeStderr(DoctorCheckFix.adminList(plan.admin, palette: palette))
                CommandContext.writeStderr(DoctorCheckFix.adminQuestion(plan.admin, palette: palette))
                if DoctorRepair.accepts(readLine()) {
                    DoctorCheckFix.runAdmin(plan.admin, palette: palette)
                    ran = true
                }
            }
            guard ran else { throw ExitCode(outcome.exitCode) }
            let spinner = InkSpinner.start("Checking again…", palette: palette)
            let again = await collect()
            spinner.stop()
            guard let again else { try ctx.failHomeMissing() }
            if plan.stopHelpers.isEmpty == false, again.boxHelpersClean {
                CommandContext.writeStderr(Ink(palette).doneLine("Boxes open again") + "\n")
            }
            try ctx.emit(stdout: again.stdout, stderr: again.stderr, exitCode: again.exitCode)
        }
        try ctx.emit(
            stdout: outcome.stdout,
            stderr: outcome.stderr,
            exitCode: outcome.exitCode
        )
    }

    /// `  Fix it? rv runs rv service restart [Y/n] `, the command blue;
    /// `  Fix it? Stop 2 old box helpers [Y/n] `; with both,
    /// `  Fix 2 now? rv runs rv setup, and stop 2 old box helpers [Y/n] `.
    static func question(_ plan: DoctorRepairPlan, palette: Palette) -> String {
        let ink = Ink(palette)
        var items: [String] = []
        if let service = plan.service { items.append("rv runs \(ink.command(service.command))") }
        if plan.stopHelpers.isEmpty == false {
            let stop = BoxHelperWords.stopAction(plan.stopHelpers.count)
            items.append(items.isEmpty ? stop : stop.prefix(1).lowercased() + stop.dropFirst())
        }
        if let speed = plan.speed {
            let action = speed.action
            items.append(items.isEmpty ? action : action.prefix(1).lowercased() + action.dropFirst())
        }
        for step in plan.oneYes.map(\.step) {
            items.append(items.isEmpty ? step : step.prefix(1).lowercased() + step.dropFirst())
        }
        let lead = plan.count == 1 ? "Fix it?" : "Fix \(plan.count) now?"
        return "\n  \(lead) \(items.joined(separator: ", and ")) \(ink.detail("[Y/n]")) "
    }

    /// Both ends a terminal, no agent markers, not CI (`KeysGate`).
    static func mayAsk(environment: [String: String]) -> Bool {
        let interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        let gate = KeysGate.decide(
            interactive: interactive, agents: AgentHostMarkers.callingHosts(in: environment),
            ci: (environment["CI"] ?? "").isEmpty == false)
        return gate == .open
    }

    /// Runs the fixes in this process, as typed; their own lines say how
    /// they went. Helpers first: stopping them needs nothing else. Exit
    /// codes are not doctor's: the check that follows is.
    static func perform(_ plan: DoctorRepairPlan, palette: Palette, home: HomeDirectory? = nil) async {
        if plan.stopHelpers.isEmpty == false {
            _ = BoxHelperFix.stop(plan.stopHelpers, palette: palette)
        }
        if let speed = plan.speed, let home {
            let spinner = InkSpinner.start("Restarting rvd…", palette: palette)
            let fix = DoctorSpeedFix.live(home: home.rawValue, client: ServiceClient.probing(home: home))
            let lines = await fix.perform(speed, ink: Ink(palette))
            spinner.stop()
            CommandContext.writeStderr(lines.map { $0 + "\n" }.joined())
        }
        DoctorCheckFix.run(plan.oneYes, palette: palette)
        guard let repair = plan.service else { return }
        do {
            switch repair {
            case .setup:
                var setup = try Setup.parse([])
                try await setup.run()
            case .restart:
                var restart = try Restart.parse([])
                try restart.run()
            }
        } catch is ExitCode {
        } catch {
            CommandContext.writeStderr("rv: \(repair.command) failed: \(error)\n")
        }
    }
}
