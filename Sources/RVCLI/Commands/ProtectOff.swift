import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPacks
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import RVTUI

/// Turning a tool off: for an hour, for today, or until the owner turns it
/// on (Chris, 22 Dec 2026, choice 6). The owner check comes first, every
/// time.
extension ProtectFlow {
    /// Files and Disks: their rules judge what a command touches, not its
    /// verb.
    static let pathTools: Set<PackID> = [.coreFilesystem, .systemDisk]

    /// Loosening. Says what agents could run and what it stopped this week
    /// before asking; never celebrates.
    static func turnOff(
        _ target: ProtectTarget, lasting said: ProtectRequest.Lasting? = nil, propose: Bool = false, screen: ProtectScreen
    ) async throws {
        let home = try CommandContext.requireHome(command: "protect")
        let ink = screen.ink
        let name = ProtectView.name(target)
        if case .seconds(let seconds)? = said, seconds > GuardWindow.packOffLimit {
            try CommandContext.fail(ink.error(
                "A tool goes off for a day at most, or until you turn it on. Nothing changed.",
                commands: [ProtectText.protect(target, off: true) + " today", ProtectText.protect(target, off: true) + " forever"]))
        }
        try preflightPackMutation(ids: target.packIDs.map(\.rawValue), enabling: false)
        // A tool whose packs the team requires stays on; one of several
        // required keeps that one and turns the rest off.
        let required = Set(ManagedGate.requiredPacks(home: home))
        let configured = try onByConfig(home: home)
        let turning = target.packIDs.filter { required.contains($0) == false }
        guard turning.isEmpty == false else {
            try CommandContext.fail(ProtectText.required(target, ink: ink))
        }
        guard turning.contains(where: configured.contains) else {
            CommandContext.writeStdout("\n\(ink.detail("○")) \(name) isn't protected. Nothing to do.\n")
            return
        }
        let typed = ProtectText.protect(target, off: true)
        guard propose || LoosenRoute.isOwnerTerminal() else {
            try CommandContext.fail(ProtectText.onlyYou(typed, ink: ink), exitCode: OwnerConfirmation.refusalExitCode)
        }
        if propose {
            guard let authorization = try await packsOffAuthorization(
                "turn off \(name) protection", sheet: "turn off protection for \(name)", packs: turning.map(\.rawValue),
                command: "protect", propose: true)
            else { return }
            try ConfigChangeAudit.$authorization.withValue(authorization) {
                try applyLoosening(ids: turning.map(\.rawValue), home: home)
            }
            return
        }
        let observing = ProtectScreen.observing(home: home)
        var steps = screen.steps()
        steps.line(screen.page(target.tool, state: .watching, right: said.map(pageWord) ?? "turning off"))
        steps.line()
        for line in loss(target, home: home, observing: observing) { steps.detail(line) }
        steps.line()

        let lasting: ProtectRequest.Lasting
        if let said {
            lasting = said
        } else if CLIProcess.context == nil, InkPicker.available(environment: CLIProcess.environment()) {
            let choice = InkChoice(ink: ink, question: "Off for", answers: ["1 hour", "today", "until I turn it on"])
            guard let answer = choice.choose() else {
                steps.line()
                steps.detail("Nothing changed. \(name) is still protected.")
                return
            }
            lasting = answer == 0 ? .seconds(60 * 60) : answer == 1 ? .today : .untilTurnedOn
            steps.line()
        } else {
            // No way to ask here: what `off` alone has always meant.
            lasting = .untilTurnedOn
        }
        // `Docker off for 1 hour`: the sheet says how long, too.
        let span = pageWord(lasting)
        let authorization = try await approve(
            "turn off \(name) protection\(lasting == .untilTurnedOn ? "" : " " + span.dropFirst("off ".count))",
            sheet: "turn off protection for \(name)\(lasting == .untilTurnedOn ? "" : " " + span.dropFirst("off ".count))",
            refused: "Not approved. \(name) is still protected.", steps: &steps)
        // The hour starts when it was approved, not when it was asked for.
        let now = Date()
        let window = window(lasting, now: now)
        steps.begin("Turning off \(name)")
        do {
            try ConfigChangeAudit.$authorization.withValue(authorization) {
                if let window {
                    try PackPauseStore(home: home).save(window, for: turning.filter(configured.contains))
                } else {
                    try applyLoosening(ids: turning.map(\.rawValue), home: home)
                }
            }
        } catch let exit as ExitCode {
            throw exit
        } catch ProtectionWriteError.unrecorded(let unrecorded) {
            steps.abandon()
            try ConfigChangeRefusal.fail(command: "protect", unrecorded)
        } catch {
            steps.abandon()
            try CommandContext.failError("\(ProtectView.tilde(RVPolicyPaths.configDirectory(home: home).path, home: home))/config.json could not be written; nothing changed.")
        }
        steps.finish { _ in
            window.map { .watched("\(name) is off until \(ProtectView.time($0.until, now: now))") }
                ?? .plain("\(ink.warn("▲")) \(name) is off until you turn it on")
        }
        if window != nil { steps.detail("Then rv turns it back on by itself.") }
        if target.packIDs.contains(where: pathTools.contains) {
            steps.detail("Still stopped: wiping your Mac, your home folder or a disk.")
        }
        steps.line()
        steps.line(ProtectRenderer.next(ProtectText.protect(target) + " on", window == nil ? "turn it on" : "back on now", ink))
    }

    /// `off for 1 hour`, `off for today`, `turning off`.
    static func pageWord(_ lasting: ProtectRequest.Lasting) -> String {
        switch lasting {
        case .today: return "off for today"
        case .untilTurnedOn: return "turning off"
        case .seconds(let seconds):
            let minutes = Int(seconds / 60)
            if minutes % 60 == 0 { return "off for \(minutes / 60) hour\(minutes == 60 ? "" : "s")" }
            return "off for \(minutes) minute\(minutes == 1 ? "" : "s")"
        }
    }

    /// Nil: no end, so `[packs]` keeps it off.
    static func window(_ lasting: ProtectRequest.Lasting, now: Date, calendar: Calendar = .current) -> GuardWindow? {
        switch lasting {
        case .untilTurnedOn: return nil
        case .seconds(let seconds): return GuardWindow(startingAt: now, lasting: seconds)
        case .today:
            // To midnight; at 23:59 that is still a minute, never a day.
            let next = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))
                ?? now.addingTimeInterval(60 * 60)
            return GuardWindow(from: Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down)), until: min(
                next, now.addingTimeInterval(GuardWindow.packOffLimit - 1)))
        }
    }

    /// What going without costs: `Agents could go back to deleting volumes
    /// and their data.` and how often that happened this week.
    private static func loss(_ target: ProtectTarget, home: HomeDirectory, observing: Bool) -> [String] {
        var lines: [String] = []
        if let line = PackListText.stops[target.packID.rawValue] {
            lines.append("Agents could go back to \(line).")
        } else if let checks = try? ProtectView.details(home: home, target: target).checks, let first = checks.first {
            lines.append("Agents could run \(first.command)\(checks.count > 1 ? " and \(checks.count - 1) more" : "").")
        }
        guard DecisionLog.isEnabled(inConfigDirectory: RVPolicyPaths.configDirectory(home: home)) else { return lines }
        let count = PackWeek.load(home: home, watching: observing).count(in: target.packIDs)
        let would = observing ? "It would have stopped" : "It stopped"
        lines.append(count == 0 ? "\(would) nothing this week." : "\(would) \(count) of these this week.")
        return lines
    }

    /// The owner's yes, as one step of the page. Refused: nothing changed.
    static func approve(_ summary: String, sheet: String, refused: String, steps: inout InkSteps) async throws -> String {
#if canImport(LocalAuthentication)
        steps.begin("Waiting for Touch ID")
        do {
            let authorization = try await OwnerConfirmation.check(summary, sheet: sheet, announce: false)
            steps.finish { .done("Approved with Touch ID", detail: Ink.worthTiming($0)) }
            return authorization
        } catch let refusal as OwnerConfirmation.Refused {
            steps.finish { _ in .stopped(refused) }
            CommandContext.writeStderr(refusal.text)
            throw ExitCode(OwnerConfirmation.refusalExitCode)
        }
#else
        // The password is typed at this terminal: no spinner over it.
        return try await OwnerConfirmation.require(summary, sheet: sheet)
#endif
    }

    /// The packs `[packs]` turns on, whether or not one is off for now: a
    /// tool that is off for an hour can still be turned off for good.
    private static func onByConfig(home: HomeDirectory) throws -> Set<PackID> {
        do {
            return Set(try PacksFacade.configuredIDs(home: home))
        } catch let error as PacksCommandError {
            try failPackMutation(error, home: home)
        }
    }

    private static func applyLoosening(ids: [String], home: HomeDirectory) throws {
        do {
            _ = try PacksFacade.disable(home: home, ids: ids)
        } catch let error as PacksCommandError where error != .configUnwritable {
            try failPackMutation(error, home: home)
        } catch let unrecorded as ConfigChangeUnrecorded {
            try ConfigChangeRefusal.fail(command: "protect", unrecorded)
        } catch {
            try CommandContext.failError("\(PacksConfigStore.configURL(home: home).path) could not be written; nothing changed.")
        }
    }
}
