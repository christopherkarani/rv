import RVDomain
import RVPresentation
import RVTheme

/// `rv doctor` in rv ink (Chris, 2026-12-11): one verdict line with its
/// time, four grey rows, then only what is wrong, each with its fix in
/// blue. Every other fact (each agent's row, the IPC version, the launch
/// agent label, the pack list, box leftovers) is `rv doctor --details`
/// (`DoctorRenderer`). Nothing is amber unless it needs the person.
public struct DoctorGlanceRenderer: Sendable {
    /// `this Mac` or `this machine`.
    public var machine: String
    /// The check's own time, shown `[0.4s]` after the verdict.
    public var seconds: Double?
    /// `rv 0.4.0`, grey above the verdict.
    public var version: String?

    public init(machine: String, seconds: Double? = nil, version: String? = nil) {
        self.machine = machine
        self.seconds = seconds
        self.version = version
    }

    /// One thing doctor found that needs the person.
    struct Finding: Equatable {
        var fail: Bool
        var what: String
        var detail: String?
        var fix: String?
        /// Grey lines under `what`, already wrapped.
        var body: [String] = []
        /// A stale box helper: alone, it is the verdict.
        var boxHelper = false
        /// `fix` is a command to copy, even when it isn't an rv command.
        var fixIsCommand = false
    }

    /// Text width of a finding's grey body lines.
    static let bodyWidth = 68

    public func render(_ model: DoctorViewModel, palette: Palette) -> [String] {
        let ink = Ink(palette)
        let findings = Self.findings(model)
        var lines: [String] = []
        if let version { lines.append(ink.detail(version)) }
        let time = seconds.map { " " + ink.detail(Ink.timing($0)) } ?? ""
        lines.append(verdict(model, findings: findings, ink: ink) + time)
        lines.append("")
        lines += rows(model, ink: ink)
        if let week = model.week {
            lines.append("")
            lines.append(Self.weekLine(week, ink: ink))
        }
        for finding in findings {
            lines.append("")
            let glyph = finding.fail ? ink.stopped : ink.watched
            lines.append("  \(glyph) \(finding.what)" + (finding.detail.map { "  " + ink.detail($0) } ?? ""))
            lines += finding.body.map { "    " + ink.detail($0) }
            if let fix = finding.fix {
                lines.append(finding.fixIsCommand || fix.hasPrefix("\(CommandVocabulary.program) ")
                    ? "    " + ink.command(fix)
                    : "    " + ink.detail(fix))
            }
        }
        lines.append("")
        if model.week != nil {
            lines.append(ink.hint("What happened:", command: "\(CommandVocabulary.program) doctor history"))
        }
        lines.append(ink.hint("Everything:", command: "\(CommandVocabulary.program) doctor --details"))
        return lines
    }

    /// `  This week 3 things broke, rv fixed all 3 itself`, the count grey.
    static func weekLine(_ week: DoctorWeekSummary, ink: Ink) -> String {
        "  This week " + ink.detail(week.line)
    }

    // MARK: - The verdict

    func verdict(_ model: DoctorViewModel, findings: [Finding], ink: Ink) -> String {
        switch model.service.state {
        case .notInstalled: return "\(ink.watched) rv isn't set up on \(machine) yet"
        case .down, .skew: return "\(ink.stopped) rv isn't guarding \(machine)"
        case .running: break
        }
        let lost = model.hosts.filter { Self.lostHook($0.state) }.count
            + model.lostHooks.count + model.unprovedHosts.count
        if lost > 0 { return "\(ink.stopped) rv isn't guarding \(lost == 1 ? "1 agent" : "\(lost) agents")" }
        let failing = findings.filter(\.fail)
        let needs = findings.count == 1 ? "1 thing needs" : "\(findings.count) things need"
        if failing.isEmpty == false, failing.allSatisfy(\.boxHelper) {
            // An old helper holds only its own folder: say which, not every box.
            if let held = Self.heldBoxes(model) { return "\(ink.stopped) \(held) can't open · \(needs) you" }
            return "\(ink.stopped) Boxes can't open on \(machine) · \(needs) you"
        }
        if failing.isEmpty == false {
            return "\(ink.stopped) rv is running, but \(needs) you"
        }
        if model.hosts.contains(where: { $0.state == .wired }) == false {
            return "\(ink.watched) rv is running, no agents connected yet"
        }
        if findings.isEmpty == false {
            return "\(ink.watched) rv is guarding \(machine) · \(needs) you"
        }
        return ink.doneLine("rv is guarding \(machine)")
            + (model.allProved ? " " + ink.detail(DoctorProofWords.provedJustNow) : "")
    }

    // MARK: - The four rows

    func rows(_ model: DoctorViewModel, ink: Ink) -> [String] {
        func row(_ label: String, _ value: String) -> String {
            "  " + label + String(repeating: " ", count: max(1, 10 - label.count)) + ink.detail(value)
        }
        var lines: [String] = []
        let service: String = switch model.service.state {
        case .running: "running"
        case .down: "not answering"
        case .skew: "a different version than this rv"
        case .notInstalled: "not installed"
        }
        if model.service.state == .running, let speed = model.speed, let detail = speed.rowDetail {
            lines.append(speed.isSlow
                ? "  rvd" + String(repeating: " ", count: 7) + ink.bad("slow") + ink.detail(", " + detail)
                : row("rvd", Self.noted("running · " + detail, model.checks, .rvd)))
        } else {
            lines.append(row("rvd", Self.noted(service, model.checks, .rvd)))
        }
        if let uptime = model.rvdUptime {
            lines.append(String(repeating: " ", count: 12) + ink.detail(uptime))
        }
        if let health = model.rvdHealth {
            lines.append(String(repeating: " ", count: 12) + ink.detail("last day: " + health))
        }
        let wired = Self.ordered(model.hosts.filter { $0.state == .wired }.map(\.host))
        if let proofs = model.proofs, proofs.isEmpty == false {
            lines.append(row("Agents", Self.provedRow(proofs)))
        } else if wired.isEmpty == false {
            let names = wired.prefix(3).map(\.displayName) + (wired.count > 3 ? ["+\(wired.count - 3)"] : [])
            let list = wired.count > 3
                ? names.dropLast().joined(separator: ", ") + " " + (names.last ?? "")
                : names.joined(separator: ", ")
            lines.append(row("Agents", Self.noted("\(wired.count) covered · \(list)", model.checks, .agents)))
        } else {
            lines.append(row("Agents", Self.noted("none connected", model.checks, .agents)))
        }
        let packs = model.packs.dayOneEnabled.map { Self.packWord($0.rawValue) }
        let extras = model.packs.extrasEnabled.count
        var rules = packs.isEmpty ? "none" : packs.joined(separator: ", ")
        if extras > 0 { rules += " +\(extras)" }
        rules += model.judgeEnabled ? (model.judgeLive ? " · judge on" : " · judge logs only") : " · judge off"
        lines.append(row("Rules", Self.noted(rules, model.checks, .rules)))
        var boxes: [String] = model.checks.filter { $0.row == .boxes }.compactMap(\.rowNote)
        if case .summary(let summary) = model.leftovers, summary.sessions > 0 {
            boxes.append(summary.sessions == 1 ? "1 box run never finished" : "\(summary.sessions) box runs never finished")
        }
        let stale = model.boxHelpers?.stale ?? []
        if stale.isEmpty == false {
            let from = stale.count == 1 ? "1 helper from an older rv" : "\(stale.count) helpers from an older rv"
            let rest = ([from] + boxes).joined(separator: " · ")
            let places = Self.heldPlaces(model).map { " in " + BoxHelperWords.list($0) } ?? ""
            lines.append("  Boxes" + String(repeating: " ", count: 5) + ink.bad("can't open")
                + ink.detail(places + " · " + rest))
        } else if case .unknown = model.boxHelpers {
            lines.append(row("Boxes", (["couldn't check running helpers"] + boxes).joined(separator: " · ")))
        } else if model.checks.contains(where: { $0.row == .boxes && $0.severity == .fail }) {
            let rest = boxes.isEmpty ? "" : " · " + boxes.joined(separator: " · ")
            lines.append("  Boxes" + String(repeating: " ", count: 5) + ink.bad("can't open") + ink.detail(rest))
        } else if boxes.isEmpty == false {
            lines.append(row("Boxes", boxes.joined(separator: " · ")))
        }
        return lines
    }

    /// `10 proved · Claude, Codex, Cursor +7`; `9 of 10 proved · …` when
    /// one didn't stop; the names are the proved agents.
    static func provedRow(_ proofs: [HookProofResult]) -> String {
        let proved = ordered(proofs.filter(\.isProved).map(\.host))
        let count = proved.count == proofs.count ? "\(proved.count) proved" : "\(proved.count) of \(proofs.count) proved"
        guard proved.isEmpty == false else { return count }
        let names = proved.prefix(3).map(\.displayName).joined(separator: ", ")
        return count + " · " + names + (proved.count > 3 ? " +\(proved.count - 3)" : "")
    }

    /// `core.filesystem` → `files`, `core.git` → `git`, `system.disk` → `disk`.
    static func packWord(_ id: String) -> String {
        let last = id.split(separator: ".").last.map(String.init) ?? id
        return last == "filesystem" ? "files" : last
    }

    /// Claude, Codex and Cursor first: the agents most people run.
    static func ordered(_ hosts: [HookHost]) -> [HookHost] {
        let first: [HookHost] = [.claude, .codex, .cursor, .antigravity, .opencode]
        return first.filter(hosts.contains) + hosts.filter { first.contains($0) == false }
    }

    static func lostHook(_ state: DoctorHostState) -> Bool {
        state == .absentFile || state == .broken || state == .occupied
    }

    // MARK: - What needs the person

    static func findings(_ model: DoctorViewModel) -> [Finding] {
        var out: [Finding] = []
        let program = CommandVocabulary.program
        switch model.service.state {
        case .down:
            out.append(Finding(fail: true, what: "rvd isn't answering", detail: "launch agent \(model.service.launchAgent.rawValue)",
                               fix: "\(program) service restart"))
        case .skew:
            out.append(Finding(fail: true, what: "rvd and rv are different versions", detail: model.service.serviceSemver.map { "rvd api \($0)" },
                               fix: "\(program) service restart"))
        case .notInstalled:
            out.append(Finding(fail: false, what: "rv isn't set up", detail: nil, fix: "\(program) setup"))
        case .running: break
        }
        for host in model.hosts {
            switch host.state {
            case .absentFile, .broken:
                out.append(Finding(fail: true, what: "\(host.host.displayName) lost rv's hook", detail: nil, fix: "\(program) setup"))
            case .occupied:
                out.append(Finding(fail: false, what: "\(host.host.displayName)'s hook slot holds another tool's hook",
                                   detail: "replace theirs, backed up first", fix: "\(program) setup --force"))
            case .wired, .missing: break
            }
        }
        for host in model.lostHooks {
            out.append(Finding(fail: true, what: DoctorProofWords.lost(host), detail: DoctorProofWords.lostDetail,
                               fix: "\(program) setup"))
        }
        for proof in model.unprovedHosts {
            out.append(Finding(fail: true, what: DoctorProofWords.didntStop(proof.host),
                               detail: DoctorProofWords.detail(proof.outcome), fix: "\(program) setup"))
        }
        switch model.packs.registry {
        case .broken:
            out.append(Finding(fail: true, what: "rv's rules didn't load", detail: nil, fix: "reinstall rv"))
        case .ready where model.packs.missingDayOne.isEmpty == false:
            let ids = model.packs.missingDayOne.map(\.rawValue).sorted()
            out.append(Finding(fail: true, what: "\(ids.map(packWord).joined(separator: ", ")) rules are off", detail: nil,
                               fix: "\(program) packs enable \(ids.joined(separator: " "))"))
        case .ready: break
        }
        if model.config == .unreadable {
            out.append(Finding(fail: true, what: "rv can't read its settings", detail: "~/.config/rv", fix: "chmod u+rwx ~/.config/rv"))
        }
        for problem in model.problems {
            out.append(Finding(fail: problem.severity == .fail, what: problem.summary, detail: nil, fix: problem.fix))
        }
        out += boxHelperFindings(model.boxHelpers)
        out += speedFindings(model.speed)
        out += checkFindings(model.checks)
        if case .summary(let summary) = model.leftovers {
            for folder in summary.hiddenFolders {
                out.append(Finding(fail: true, what: "\(folder) is hidden under an old box", detail: nil, fix: "\(program) workspace leftovers"))
            }
            out += unfinishedFindings(summary.unfinished)
        }
        return out
    }

    /// Each box run that never finished, by its folder, with what to do.
    static func unfinishedFindings(_ runs: [DoctorUnfinishedRun]) -> [Finding] {
        let program = CommandVocabulary.program
        return runs.map { run in
            let body = run.blocked
                ? "Its changes were never kept or dropped, and rv can't tell which box they belong to, so it left them alone. See what rv knows:"
                : "Its changes were never kept or dropped. See them, then keep or drop:"
            return Finding(
                fail: false, what: "A box run in \(run.place) never finished",
                detail: run.since.map { "from \($0)" },
                fix: run.blocked ? "\(program) workspace leftovers" : "\(program) box done \(run.path)",
                body: BoxHelperWords.wrap(body, width: bodyWidth))
        }
    }

    /// Every stale helper's folder, when doctor knows them all and no other
    /// box check fails: an old helper holds only its own folder.
    static func heldPlaces(_ model: DoctorViewModel) -> [String]? {
        let stale = model.boxHelpers?.stale ?? []
        let places = stale.compactMap(\.place)
        guard stale.isEmpty == false, places.count == stale.count,
              model.checks.contains(where: { $0.row == .boxes && $0.severity == .fail }) == false
        else { return nil }
        var seen: [String] = []
        for place in places where seen.contains(place) == false { seen.append(place) }
        return seen
    }

    /// `rv_test's box`, `The boxes in rv_test and site`, for the verdict.
    static func heldBoxes(_ model: DoctorViewModel) -> String? {
        guard let places = heldPlaces(model) else { return nil }
        return places.count == 1 ? "\(places[0])'s box" : "The boxes in \(BoxHelperWords.list(places))"
    }

    /// rvd's speed: two rvds or a stale socket, slow now, and the hook
    /// stops it caused today. One yes restarts it, so no fix line.
    static func speedFindings(_ view: DoctorSpeedView?) -> [Finding] {
        (view?.findings ?? []).map { finding in
            Finding(fail: finding.fail, what: finding.what, detail: nil, fix: nil,
                    body: finding.body.flatMap { BoxHelperWords.wrap($0, width: bodyWidth) })
        }
    }

    /// `value · note · note`: the row's own value, then what its checks say.
    static func noted(_ value: String, _ checks: [DoctorMoreCheck], _ row: DoctorRow) -> String {
        ([value] + checks.filter { $0.row == row }.compactMap(\.rowNote)).joined(separator: " · ")
    }

    /// The rest of doctor's checks, each with its fix. A failing Boxes
    /// check reads like a stale helper: alone, it is the verdict.
    static func checkFindings(_ checks: [DoctorMoreCheck]) -> [Finding] {
        checks.map { check in
            Finding(
                fail: check.severity == .fail, what: check.what, detail: nil, fix: check.fix,
                body: check.body.flatMap { BoxHelperWords.wrap($0, width: bodyWidth) },
                boxHelper: check.row == .boxes && check.severity == .fail, fixIsCommand: check.fixIsCommand)
        }
    }

    /// Stale helpers one yes can stop, then each one the person closes.
    static func boxHelperFindings(_ view: DoctorBoxHelpersView?) -> [Finding] {
        guard let view else { return [] }
        var out: [Finding] = []
        let stoppable = view.stoppable
        if stoppable.isEmpty == false {
            out.append(Finding(
                fail: true, what: BoxHelperWords.stillRunning(stoppable.count), detail: nil, fix: nil,
                body: BoxHelperWords.wrap(BoxHelperWords.why(stoppable), width: bodyWidth), boxHelper: true))
        }
        // The approved mockup: say which box it holds; the question that
        // follows at a terminal closes it, files kept. No raw pid to kill.
        for helper in view.needPerson {
            let box = helper.place ?? "a box"
            let known = helper.facts.attached == true
            let what = "A box helper from an older rv \(known ? "still has" : "may still have") \(box) open"
            let since = helper.since.map { ", from \($0)" } ?? ""
            let agent = known ? "with an agent running in it" : "and an agent may be running in it"
            let blocked = helper.place.map { "Until it stops, \($0)'s box can't open." } ?? "Until it stops, that box can't open."
            out.append(Finding(
                fail: true, what: what, detail: nil, fix: nil,
                body: BoxHelperWords.wrap("pid \(helper.pid)\(since), \(agent). \(blocked)", width: bodyWidth),
                boxHelper: true))
        }
        return out
    }
}
