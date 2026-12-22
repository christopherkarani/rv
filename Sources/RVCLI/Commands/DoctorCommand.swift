import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVService
import RVTUI
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check everything, and fix what it can.",
        subcommands: [DoctorHistoryCommand.self]
    )

    @OptionGroup
    var format: FormatFlags

    @Flag(name: .long, help: "Every fact: each agent, the service, rules, settings and box leftovers.")
    var details = false

    @Flag(name: .long, help: "Write a redacted report (versions, rvd's timings, stopped-command counts) and print its path.")
    var report = false

    /// rv's keeper (`dev.rv.keeper`): the checks, then only the heals.
    @Flag(name: .long, help: .hidden)
    var heal = false

    func run() async throws {
        if heal {
            let code = await KeeperRun.run()
            if code != 0 { throw ExitCode(code) }
            return
        }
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
        // The approved doctor mockup: a spinner while the checks run.
        var motion: DoctorMotion?
        if case .pretty(let palette) = ctx.appearance {
            // The version is in the glance's header now, which waits for
            // the verdict's pill: nothing prints before the spinner.
            motion = DoctorMotion.start(palette: palette, version: nil)
        }
        guard let outcome = await collect() else {
            motion?.abandon()
            try ctx.failHomeMissing()
        }
        /// The report: played line by line under motion, else at once.
        func show(_ shown: DoctorOutcome) {
            if motion != nil {
                motion?.reveal(shown.stdout, healthy: shown.exitCode == 0)
            } else {
                CommandContext.writeStdout(shown.stdout)
            }
        }
        // The person looked: bare `rv` won't repeat what doctor's week line said.
        if case .pretty = ctx.appearance, let home = ctx.home {
            DoctorHistoryLog.markSeen(
                configDirectory: DoctorHistoryRun.configDirectory(home: home), now: Int64(Date().timeIntervalSince1970))
        }
        // Second CLI cut: doctor fixes what it finds. At a terminal, and
        // never in an agent's run or CI, one question runs every fix it
        // can make itself (`rv setup` or `rv service restart`, and
        // stopping box helpers from an older rv), then doctor checks again.
        if let plan = outcome.repair, Self.mayAsk(environment: CLIProcess.environment()) {
            let palette = ctx.appearance.palette
            show(outcome)
            var ran = false
            // A helper with an agent in it: its own question, first.
            // Stopping it closes that box; its files are kept.
            if plan.closeHelpers.isEmpty == false {
                CommandContext.writeStderr(Self.closeQuestion(plan.closeHelpers, palette: palette))
                if DoctorRepair.accepts(readLine()) {
                    CommandContext.writeStderr("\n")
                    _ = BoxHelperFix.stop(plan.closeHelpers, palette: palette, closing: true)
                    ran = true
                }
            }
            // A box VM rv can't tell is empty: its own question, default
            // no. Anyone in it is stopped; its files stay.
            // One question for each, so the person picks which.
            for vm in plan.closeVMs {
                CommandContext.writeStderr(Self.closeVMQuestion([vm], palette: palette))
                if DoctorRepair.acceptsOnlyYes(readLine()) {
                    CommandContext.writeStderr("\n")
                    BoxHelperFix.stopVMs([vm], palette: palette, askedPerson: true)
                    ran = true
                }
            }
            if plan.count > 0 {
                CommandContext.writeStderr(Self.question(plan, palette: palette))
                if DoctorRepair.accepts(readLine()) {
                    await Self.perform(plan, palette: palette, home: ctx.home)
                    ran = true
                } else if plan.admin.isEmpty, ran == false {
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
            CommandContext.writeStdout("\n")
            let spinner = motion == nil ? InkSpinner.start("\(DoctorMotion.provingAgain)…", palette: palette) : nil
            motion?.again()
            let clock = ContinuousClock()
            let began = clock.now
            let again = await collect()
            spinner?.stop()
            motion?.settle()
            guard let again else {
                motion?.showCursor()
                try ctx.failHomeMissing()
            }
            let took = began.duration(to: clock.now).components
            let seconds = Double(took.seconds) + Double(took.attoseconds) / 1e18
            if let home = ctx.home { Self.recordFixes(before: outcome, after: again, home: home) }
            var opened = false
            if plan.stopHelpers.isEmpty == false || plan.closeHelpers.isEmpty == false, again.boxHelpersClean {
                // The mockup's `✓ Boxes open again [2.6s]`. Its "proved" is
                // left out: the second pass sees the helpers gone, it
                // doesn't open a box.
                CommandContext.writeStderr(Ink(palette).doneLine("Boxes open again", seconds: seconds) + "\n")
                opened = true
            }
            // Only what is left, not the whole report again.
            if let model = again.model {
                let rest = DoctorGlanceRenderer(
                    machine: DoctorRun.machine, seconds: seconds, width: terminalColumns(isTerminal: CLIProcess.stdoutIsTTY()))
                    .afterFix(model, before: outcome.model, palette: palette, verdictShown: opened)
                if rest.isEmpty == false {
                    let text = (opened ? "\n" : "") + PrettyWriter.join(rest)
                    if motion != nil {
                        motion?.reveal(text, healthy: false)
                    } else {
                        CommandContext.writeStdout(text)
                    }
                }
            } else {
                show(again)
            }
            motion?.showCursor()
            try ctx.emit(stdout: "", stderr: again.stderr, exitCode: again.exitCode)
        }
        show(outcome)
        try ctx.emit(stdout: "", stderr: outcome.stderr, exitCode: outcome.exitCode)
    }

    /// `Close rv_test's box (its files are kept) and stop the old helper? [Y/n] `,
    /// flush left as in the doctor mockup.
    /// `  Turn off rv_test's box VM? If anyone is in it, they stop; its files stay [y/N] `.
    static func closeVMQuestion(_ vms: [DoctorVMOn], palette: Palette) -> String {
        "\n  \(BoxHelperWords.closeVMQuestion(vms.map(\.place))) \(Ink(palette).detail("[y/N]")) "
    }

    static func closeQuestion(_ helpers: [DoctorBoxHelper], palette: Palette) -> String {
        "\n\(BoxHelperWords.closeQuestion(helpers)) \(Ink(palette).detail("[Y/n]")) "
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

    /// History: each check the person's yes fixed is `fixed-by-you`.
    static func recordFixes(before: DoctorOutcome, after: DoctorOutcome, home: HomeDirectory) {
        guard let was = before.model, let now = after.model else { return }
        let context = KeeperContext.live(home: home)
        let items = { (model: DoctorViewModel) in
            KeeperPlan.items(model, remembered: context.remembered, offHosts: context.offHosts)
        }
        let seconds = Int64(Date().timeIntervalSince1970)
        let config = DoctorHistoryRun.configDirectory(home: home)
        let history = DoctorHistoryLog.read(url: DoctorHistoryLog.url(configDirectory: config), now: seconds)
        DoctorHistoryRun.record(
            KeeperHistory.fixedByYou(before: items(was), after: items(now), history: history, now: seconds),
            home: home, now: seconds)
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
            CommandContext.writeStderr(CLIErrorLine.text("\(repair.command) failed: \(error)"))
        }
    }
}
