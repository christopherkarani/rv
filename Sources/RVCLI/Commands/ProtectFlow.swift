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

/// Turning tools on, and what every change in `rv protect` shares. Both
/// directions check `[packs]` first.
enum ProtectFlow {
    /// Tightening: no owner check. Says what the tool would have stopped in
    /// the last seven days, only ever adds its packs, then proves rvd is
    /// using them with a test stop (fail closed: never ✓ unproven).
    static func turnOn(_ target: ProtectTarget, screen: ProtectScreen) async throws {
        let home = try CommandContext.requireHome(command: "protect")
        try preflightPackMutation(ids: target.packIDs.map(\.rawValue))
        if try isOn(target.packIDs, any: false, home: home) {
            try await screen.details(target, home: home, limit: 3)
            return
        }
        let ink = screen.ink
        let name = ProtectView.name(target)
        let observing = ProtectScreen.observing(home: home)
        var steps = screen.steps()
        let undo = ProtectText.protect(target, off: true)
        let tests = ProtectView.packTests(home: home, target: target)
        steps.line(screen.page(target.tool, state: observing ? .watching : .on, right: observing ? "watching, nothing stops" : "on"))
        steps.line()
        steps.begin("Checking your agents' last 7 days")
        let week = await PackWeekCheck.run(home: home, packs: target.packIDs)
        steps.finish { _ in .none }
        steps.begin("Turning on \(name)")
        do {
            try applyTightening(ids: target.packIDs.map(\.rawValue), home: home)
        } catch {
            steps.abandon()
            throw error
        }
        steps.finish { .done("\(name) is on, for every agent", detail: Ink.worthTiming($0)) }
        if tests.isEmpty == false {
            steps.begin("Testing a stop")
            // Every pack of the tool, one test each: AWS is proven when all nine stop.
            switch ProtectProof.waitForRvd(tests, home: home) {
            case .stopped(let command):
                let shown = ink.name(PackStops.shown(command))
                steps.finish {
                    observing ? .watched("It would have stopped a test \(shown), but rv is only watching")
                        : .done("It stopped a test \(shown)", detail: Ink.worthTiming($0))
                }
            case .noAnswer:
                steps.finish { _ in .watched(ProtectProof.unanswered(home)) }
                guard ProtectProof.isElsewhere(home) == false else {
                    steps.detail("\(name) is saved in this HOME. \(ProtectProof.elsewhereNext)")
                    return
                }
                steps.detail("\(name) is saved and starts the moment rvd is back.")
                steps.line()
                steps.line(ProtectRenderer.next("rv doctor", "find out why", ink))
                return
            case .hidden(let command):
                // Stopped, but not by this pack: true to say, not proof of it.
                steps.finish { _ in .watched("Another pack stops \(PackStops.shown(command)) first, so \(name) isn't tested by itself") }
            case .ran where ObservingState.current(home: home).machine:
                // rvd's own answer while the machine observes is that it
                // runs: no proof either way, and not a fault.
                steps.finish { _ in .watched("rv is observing, so a test stop runs") }
                steps.detail("\(name) is saved. rv log lists what it would stop.")
            case .ran(let command):
                steps.finish { _ in .stopped("rvd let a test \(PackStops.shown(command)) through") }
                steps.detail("\(name) is saved, but rvd isn't using it.")
                steps.line()
                steps.line(ProtectRenderer.next("rv doctor", "fix it", ink))
                throw ExitCode(1)
            }
        }
        if let also = PackDisplay.alsoCovers[target.packID.rawValue] { steps.detail(also) }
        let lines = weekLines(week, packs: target.packIDs, ink: ink, width: screen.width)
        if lines.isEmpty == false {
            steps.line()
            for line in lines { steps.row(line) }
        }
        steps.line()
        steps.line(observing
            ? ProtectRenderer.next("rv hooks all on", "start stopping these", ink)
            : ProtectRenderer.next(undo, "undo, with Touch ID", ink))
    }

    /// `Last 7 days it would have stopped 2`, and what: newest first, each
    /// with the agent that ran it and when. Empty when there was nothing to
    /// check, or not enough time to say nothing was found.
    static func weekLines(
        _ week: PackWeekCheck, packs: [PackID], ink: Ink, width: Int, now: Date = Date(), most: Int = 4
    ) -> [String] {
        let finds = week.finds.filter { packs.contains($0.rule.pack) }
        guard finds.isEmpty == false else {
            return week.isComplete && week.asked > 0 ? ["  " + ink.detail("Last 7 days it would have stopped nothing")] : []
        }
        var lines = ["  " + ink.detail("Last 7 days it would have stopped \(week.isComplete ? "" : "at least ")\(week.count(in: packs))")]
        let notes = finds.prefix(most).map { find in
            "\(ProtectView.agent(find.host)), \(ProtectView.day(find.time, now: now))" + (find.times > 1 ? " · \(find.times) times" : "")
        }
        let room = max(20, min(width, 80) - 6 - (notes.map(\.count).max() ?? 0))
        let commands = finds.prefix(most).map { ProtectView.oneLine($0.command, room) }
        let widest = max(30, (commands.map(\.count).max() ?? 0) + 2)
        for (command, note) in zip(commands, notes) {
            lines.append("    \(command)\(String(repeating: " ", count: max(2, min(widest, room + 2) - command.count)))\(ink.detail(note))")
        }
        if finds.count > most { lines.append("    " + ink.detail("+ \(finds.count - most) more")) }
        return lines
    }

    /// Several tools at once (marked in `rv packs`, or named together):
    /// one change, then each tool's own proof on its own line. Fail closed
    /// like one tool: a tool whose test isn't stopped is never ✓, and the
    /// exit is 1. `compact` keeps only the lines that need reading
    /// (`rv protect found` has just listed the tools).
    static func turnOn(
        _ targets: [ProtectTarget], screen: ProtectScreen, command: String = CommandVocabulary.Command.packs.rawValue,
        compact: Bool = false
    ) throws {
        let home = try CommandContext.requireHome(command: command)
        let ids = targets.flatMap(\.packIDs).map(\.rawValue)
        try preflightPackMutation(ids: ids)
        let ink = screen.ink
        let observing = ProtectScreen.observing(home: home)
        var steps = screen.steps()
        if compact == false {
            steps.line(ink.header(command, state: observing ? .watching : .on, width: screen.width))
            steps.line()
        }
        steps.begin("Turning on \(targets.count) tools")
        do {
            try applyTightening(ids: ids, home: home)
        } catch {
            steps.abandon()
            throw error
        }
        steps.finish { compact ? .none : .done("Turned on \(targets.count) tools", detail: Ink.worthTiming($0)) }
        let names = (targets.map { ProtectView.name($0).count }.max() ?? 0) + 2
        var letThrough = false, unanswered = false, proven = 0
        for target in targets {
            let name = ProtectView.name(target)
            let gap = String(repeating: " ", count: names - name.count)
            let tests = ProtectView.packTests(home: home, target: target)
            guard tests.isEmpty == false else {
                if compact == false { steps.row("\(ink.done) \(name)\(gap)\(ink.detail("on"))") }
                continue
            }
            steps.begin("Testing \(name)")
            // rvd loads the new set once; later tools answer at once.
            switch ProtectProof.waitForRvd(tests, home: home) {
            case .stopped(let command):
                proven += 1
                let words = observing ? "would have stopped a test" : "stopped a test"
                let line = "\(name)\(gap)\(ink.detail(words)) \(PackStops.shown(command))"
                steps.finish(minimum: compact ? 0 : InkMotion.minimumStepNs) { _ in compact ? .none : observing ? .watched(line) : .done(line) }
            case .hidden(let command):
                steps.finish { _ in
                    .watched("\(name)\(gap)on; another pack stops \(PackStops.shown(command)) first")
                }
            case .noAnswer:
                unanswered = true
                steps.finish { _ in .watched("\(name)\(gap)saved; \(ProtectProof.unanswered(home))") }
            case .ran(let command):
                letThrough = true
                steps.finish { _ in .stopped("\(name)\(gap)rvd let a test \(PackStops.shown(command)) through") }
            }
        }
        if compact, letThrough == false, unanswered == false {
            let each = proven == targets.count ? ", and each one \(observing ? "would have stopped" : "stopped") a test" : ""
            steps.row("  \(observing ? ink.watched : ink.done) \(targets.count) on\(each)")
        }
        steps.line()
        if unanswered, letThrough == false, ProtectProof.isElsewhere(home) {
            steps.detail(ProtectProof.elsewhereNext)
            return
        }
        if letThrough || unanswered {
            steps.line(ProtectRenderer.next("rv doctor", letThrough ? "fix it" : "find out why", ink))
            if letThrough { throw ExitCode(1) }
            return
        }
        steps.detail(observing
            ? "rv is only watching: your agents can still run these."
            : "On for every agent, from their next command.")
        steps.line()
        steps.line(observing
            ? ProtectRenderer.next("rv hooks all on", "start stopping these", ink)
            : ProtectRenderer.next("rv protect", "everything rv stops", ink))
    }

    /// Whether every one of `packs` is on (`any`: at least one).
    static func isOn(_ packs: [PackID], any: Bool, home: HomeDirectory) throws -> Bool {
        do {
            let on = Set(try PacksFacade.effectiveIDs(home: home))
            return any ? packs.contains(where: on.contains) : packs.allSatisfy(on.contains)
        } catch let error as PacksCommandError {
            try failPackMutation(error, home: home)
        }
    }
}

/// `rv protect found`: every tool rv has a pack for that is on this Mac and
/// off, what each would have stopped in the last seven days, and one yes
/// for all of them (Chris, 22 Dec 2026, choice 4).
enum ProtectFound {
    static func run(screen: ProtectScreen, home: HomeDirectory) async throws {
        let ink = screen.ink
        let observing = ProtectScreen.observing(home: home)
        let list: PackToolList
        do {
            list = try PackToolList.load(home: home, onPath: ProtectScreen.onPath)
        } catch {
            try CommandContext.fail(ink.error("rv can't read its packs", commands: ["rv doctor"]))
        }
        let off = ProtectView.turnedOff(list, home: home, now: Date()).map(\.tool.id)
        let found = ProtectView.found(list, besides: off)
        var steps = screen.steps()
        guard found.isEmpty == false else {
            steps.line(screen.page("found", state: observing ? .watching : .on, right: "nothing left to turn on"))
            steps.line()
            steps.line("  \(ink.good("●")) rv has a pack on for every tool it knows on this Mac")
            steps.line()
            steps.line(ProtectRenderer.next("rv protect", "everything rv stops", ink))
            return
        }
        steps.line(screen.page("found", state: .off, right: "\(found.count) tool\(found.count == 1 ? "" : "s") on this Mac"))
        steps.line()
        steps.begin("Checking your agents' last 7 days")
        let week = await PackWeekCheck.run(home: home, packs: found.flatMap(\.packIDs), limit: 8)
        steps.finish { _ in
            .plain("  " + ink.detail(week.isComplete ? "Checked against your agents' last 7 days" : "Checked against your agents' latest commands"))
        }
        steps.line()
        let names = max(13, (found.map(\.name.count).max() ?? 0) + 2)
        // What an agent already ran comes first.
        let order = found.enumerated().sorted { lhs, rhs in
            (week.count(in: rhs.element.packIDs), lhs.offset) < (week.count(in: lhs.element.packIDs), rhs.offset)
        }.map(\.element)
        for tool in order {
            let count = week.count(in: tool.packIDs)
            let name = "  " + ProtectRenderer.padded(DisplayedText.field(tool.name), names)
            guard count > 0, let first = week.finds.first(where: { tool.packIDs.contains($0.rule.pack) }) else {
                steps.row(name + ink.detail("nothing"))
                continue
            }
            let words = ProtectRenderer.padded("would have stopped \(count)", 24)
            steps.row(name + words + ink.detail(ProtectView.oneLine(first.command, max(16, screen.width - 2 - names - 24))))
        }
        steps.line()
        let all = "rv protect " + found.map(\.typed).joined(separator: " ")
        guard CLIProcess.context == nil, InkPicker.available(environment: CLIProcess.environment()) else {
            steps.line(ProtectRenderer.next(all, found.count == 1 ? "turn it on" : "turn them on", ink))
            return
        }
        let one = found.count == 1
        let question = one ? "Turn it on?" : "Turn on all \(found.count)?"
        let answer = InkChoice(ink: ink, question: question, answers: one ? ["Yes", "no"] : ["Yes", "let me pick", "no"]).ask()
        switch (one, answer) {
        case (_, 0):
            steps.line()
            try ProtectFlow.turnOn(found.map(PacksListRun.target), screen: screen, command: "protect", compact: true)
        case (false, 1):
            try await PacksListRun(ctx: screen.ctx, home: home).pick(found, in: list, screen: screen)
        default:
            steps.line()
            steps.detail("Nothing changed.")
        }
    }
}
