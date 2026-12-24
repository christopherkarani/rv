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

    /// The header's right edge.
    public var width = 80
    /// The terminal's columns the report fits in (at most
    /// `DoctorGlanceFit.widest`).
    public var columns = 80

    public init(machine: String, seconds: Double? = nil, version: String? = nil, width: Int = 80) {
        self.columns = min(max(width, 40), DoctorGlanceFit.widest)
        // The header's right edge is the report's (22 Dec: at 110 columns
        // it stopped at 80 while rows ran to 100).
        self.width = columns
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
        /// More commands after `fix`, one a line, each with a grey note.
        var commands: [FixLine] = []
    }

    /// `open ~/.rv-saved-2E52…  from 14 Jul`: a command, then a grey note.
    struct FixLine: Equatable {
        var command: String
        var note: String?
    }

    /// Text width of a finding's grey body lines.
    static let bodyWidth = 68

    public func render(_ model: DoctorViewModel, palette: Palette) -> [String] {
        let ink = Ink(palette)
        let findings = Self.findings(model)
        // `◆ rv doctor  ON                 rv 0.4.0 · this Mac`: the pill only
        // when it truly fits (healthy, or every agent observed).
        let pill: Verdict? = model.isHealthy ? (model.observingAll ? .watching : .on) : nil
        let right = ([version, machine].compactMap { $0 }).joined(separator: " · ")
        var lines = [ink.header(CommandVocabulary.Command.doctor.rawValue, pill: pill, right: right, width: width), ""]
        let time = ink.timingIfWorthIt(seconds).map { " " + $0 } ?? ""
        lines += fit(verdict(model, findings: findings, ink: ink) + time, hang: 2)
        lines.append("")
        lines += rows(model, ink: ink).flatMap { fit($0, hang: 12) }
        if let week = model.week {
            lines.append("")
            lines += fit(Self.weekLine(week, ink: ink), hang: 12)
        }
        lines += Self.findingLines(findings, ink: ink, width: columns)
        lines.append("")
        if model.week != nil {
            lines += fit(ink.hint("What happened:", command: "\(CommandVocabulary.program) doctor history"), hang: 2)
        }
        if model.observingAll {
            lines += fit(ink.hint("Guard again:", command: "\(CommandVocabulary.program) observe off"), hang: 2)
        }
        lines += fit(ink.hint("Everything:", command: "\(CommandVocabulary.program) doctor --details"), hang: 2)
        return lines
    }

    /// Each finding after a blank line: glyph and what, grey body, fixes.
    static func findingLines(_ findings: [Finding], ink: Ink, width: Int = 80) -> [String] {
        func fit(_ line: String, hang: Int) -> [String] { DoctorGlanceFit.fit(line, width: width, hang: hang) }
        var lines: [String] = []
        for finding in findings {
            lines.append("")
            let glyph = finding.fail ? ink.stopped : ink.watched
            lines += fit("  \(glyph) \(finding.what)" + (finding.detail.map { "  " + ink.detail($0) } ?? ""), hang: 4)
            for body in finding.body {
                // A list line (`  rv_test and site`) keeps its own indent.
                let inner = body.prefix { $0 == " " }.count
                lines += fit("    " + String(repeating: " ", count: inner) + ink.detail(String(body.dropFirst(inner))), hang: 4 + inner)
            }
            if let fix = finding.fix {
                lines += fit(finding.fixIsCommand || fix.hasPrefix("\(CommandVocabulary.program) ")
                    ? "    " + ink.command(fix)
                    : "    " + ink.detail(fix), hang: 6)
            }
            for line in finding.commands {
                // A command too long for its note goes alone; the note
                // follows on its own line, under it.
                let whole = "    " + ink.command(line.command) + (line.note.map { "  " + ink.detail($0) } ?? "")
                if Ink.visibleWidth(whole) <= width || line.note == nil {
                    lines.append(whole)
                } else {
                    lines.append("    " + ink.command(line.command))
                    lines += fit("      " + ink.detail(line.note ?? ""), hang: 6)
                }
            }
        }
        return lines
    }

    /// After a yes and the second pass (the doctor mockup's "Problems
    /// doctor finds"): not the whole report again. The verdict, unless
    /// `verdictShown` (`✓ Boxes open again` already said it), then only
    /// what is left: `One is yours:` and each finding.
    public func afterFix(
        _ model: DoctorViewModel, before: DoctorViewModel? = nil, palette: Palette, verdictShown: Bool
    ) -> [String] {
        let ink = Ink(palette)
        let findings = Self.findings(model)
        var lines: [String] = []
        if verdictShown == false {
            let time = ink.timingIfWorthIt(seconds).map { " " + $0 } ?? ""
            lines += fit(verdict(model, findings: findings, ink: ink) + time, hang: 2)
        }
        // Only what the fix changed prints in full; what was already on
        // screen above is one line (18 Dec: 25 lines of repeats).
        let shown = Set((before.map(Self.findings) ?? []).map(\.what))
        // A group's words change when one of its items does (4 folders →
        // 2), so box runs and set-aside folders are split by item: those
        // that were on screen are still open; only new ones print.
        let (fresh, kept) = before.map { Self.split(model, before: $0) } ?? (model, nil)
        let new = Self.findings(fresh).filter { shown.contains($0.what) == false }
        let left = (kept.map(Self.findings) ?? findings).filter { finding in
            new.contains { $0.what == finding.what } == false
        }
        guard findings.isEmpty == false else { return lines }
        if lines.isEmpty == false { lines.append("") }
        if new.isEmpty == false {
            lines.append(new.count == 1 ? "One is yours:" : "\(new.count) are yours:")
            // The heading stands in for the first blank line.
            lines += Self.findingLines(new, ink: ink, width: columns).dropFirst()
        }
        if left.isEmpty == false {
            if new.isEmpty == false { lines.append("") }
            let what = left.count == 1 ? (left.first?.what ?? "") : "\(left.count) things from above"
            lines += fit(ink.detail("Still open: \(what)"), hang: 2)
        }
        return lines
    }

    /// `model` as two: its box runs and set-aside folders that `before`
    /// did not have, and those it did. Everything else is in both.
    static func split(_ model: DoctorViewModel, before: DoctorViewModel) -> (fresh: DoctorViewModel, kept: DoctorViewModel) {
        guard case .summary(let now) = model.leftovers else { return (model, model) }
        var was = DoctorLeftoversSummary(sessions: 0, strandedImages: 0, unattachedImageFiles: 0)
        if case .summary(let summary) = before.leftovers { was = summary }
        let oldRuns = Set(was.unfinished.map(\.place))
        let oldParked = Set(was.parked.map(\.path))
        var fresh = now
        fresh.unfinished = now.unfinished.filter { oldRuns.contains($0.place) == false }
        fresh.parked = now.parked.filter { oldParked.contains($0.path) == false }
        var kept = now
        kept.unfinished = now.unfinished.filter { oldRuns.contains($0.place) }
        kept.parked = now.parked.filter { oldParked.contains($0.path) }
        var freshModel = model
        freshModel.leftovers = .summary(fresh)
        var keptModel = model
        keptModel.leftovers = .summary(kept)
        return (freshModel, keptModel)
    }

    /// `  This week 3 things broke, rv fixed all 3 itself`, the count grey.
    /// The verdict already counts what needs the person now, so the week
    /// line leaves out its "wait on you" (18 Dec: "2 things need you" over
    /// "11 wait on you", counting problems that had gone away).
    static func weekLine(_ week: DoctorWeekSummary, ink: Ink) -> String {
        var past = week
        past.waiting = 0
        return "  This week " + ink.detail(past.line)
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
        if lost > 0, model.observingAll {
            return "\(ink.stopped) rv is observing \(machine), but can't see \(lost == 1 ? "1 agent" : "\(lost) agents")"
        }
        if lost > 0 { return "\(ink.stopped) rv isn't guarding \(lost == 1 ? "1 agent" : "\(lost) agents")" }
        let failing = findings.filter(\.fail)
        let needs = findings.count == 1 ? "1 thing needs" : "\(findings.count) things need"
        if model.observingAll {
            // `rv observe on`: the owner chose that nothing stops. A calm
            // mark: each finding keeps its own (18 Dec: a red headline
            // read as broken on a working Mac).
            let mark = ink.watched
            return "\(mark) rv is observing \(machine) · nothing stops"
                + (findings.isEmpty ? "" : " · \(needs) you")
        }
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
        // A perfect week is not news: the mockup's rvd row is one line.
        // The last day's health line says the same exits more recently, so
        // the week line stays in --details then (19 Dec: "17 unexpected
        // exits" printed twice).
        if let uptime = model.rvdUptime, model.rvdUptimePerfect == false, model.rvdHealth == nil {
            lines.append(String(repeating: " ", count: 12) + ink.detail(uptime))
        }
        if let speed = model.speed, speed.recentMiss == false, speed.missesToday.isEmpty == false {
            lines.append(String(repeating: " ", count: 12) + ink.detail(DoctorSpeedWords.earlierLine(speed.missesToday)))
        }
        if let health = model.rvdHealth {
            lines.append(String(repeating: " ", count: 12) + ink.detail("last day: " + health))
        }
        let wired = Self.ordered(model.hosts.filter { $0.state == .wired }.map(\.host))
        // One line here; `rv hooks` has the row per agent.
        let hooks = "  " + ink.detail(CommandVocabulary.Command.hooks.invocation)
        if let proofs = model.proofs, proofs.isEmpty == false, model.watchedHosts.isEmpty == false {
            lines.append(row("Agents", Self.watchingRow(proofs, watched: model.watchedHosts) + hooks))
        } else if let proofs = model.proofs, proofs.isEmpty == false {
            lines.append(row("Agents", Self.provedRow(proofs) + hooks))
        } else if model.observingAll, wired.isEmpty == false {
            // Observing skips the live proof: the wired hooks are watching.
            let names = wired.prefix(3).map(\.displayName).joined(separator: ", ")
            lines.append(row("Agents", "\(wired.count) watching · " + names + (wired.count > 3 ? " +\(wired.count - 3)" : "")))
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
        // 19 Dec: boxes still on are named, so none is forgotten running.
        // A box is on when a trusted helper or its micro-VM runs; the
        // micro-VMs' memory is said, so none is forgotten running.
        let open = (model.boxHelpers?.helpers ?? []).filter { $0.facts.verdict.isStale == false }
        var places: [String] = []
        for place in open.compactMap(\.place) + model.vmsOn.map(\.place) where places.contains(place) == false {
            places.append(place)
        }
        let unnamed = open.filter { $0.place == nil }.count
        let count = places.count + unnamed
        if count > 0 {
            let named = places.prefix(2).joined(separator: ", ") + (places.count > 2 ? " +\(places.count - 2)" : "")
            let mib = model.vmsOn.compactMap(\.memoryMiB).reduce(0, +)
            boxes.append((count == 1 ? "1 box on" : "\(count) boxes on") + (mib > 0 ? ", up to \(DoctorMemoryWords.memory(mib))" : "")
                + (named.isEmpty ? "" : ": " + named))
        }
        if case .summary(let summary) = model.leftovers, summary.sessions > 0 {
            boxes.append(summary.sessions == 1 ? "1 box run never finished" : "\(summary.sessions) box runs never finished")
        }
        if case .summary(let summary) = model.leftovers, summary.parked.isEmpty == false {
            boxes.append(summary.parked.count == 1 ? "1 folder set aside" : "\(summary.parked.count) folders set aside")
        }
        // Old disk images aren't a problem (the Vercel mockup's seams), so
        // they are a grey count, never amber; low disk offers to clear them.
        if case .summary(let summary) = model.leftovers, summary.unattachedImageFiles > 0 {
            let count = summary.unattachedImageFiles
            boxes.append(count == 1 ? "1 old disk image" : "\(count) old disk images")
        }
        let stale = model.boxHelpers?.stale ?? []
        if stale.isEmpty == false {
            let from = stale.count == 1 ? "1 helper from an older rv" : "\(stale.count) helpers from an older rv"
            let rest = ([from] + boxes).joined(separator: " · ")
            if let places = Self.heldPlaces(model) {
                // 19 Dec (B3 again): an old helper holds only its own
                // folders, so the row is amber and says every other folder
                // still opens; red is for when no box can open.
                let held = places.count == 1 ? "\(places[0])'s box can't open" : "\(BoxHelperWords.list(places)) can't open"
                lines.append("  Boxes" + String(repeating: " ", count: 5) + ink.warn(held)
                    + ink.detail(" · other folders can · " + rest))
            } else {
                lines.append("  Boxes" + String(repeating: " ", count: 5) + ink.bad("can't open") + ink.detail(" · " + rest))
            }
        } else if case .unknown = model.boxHelpers {
            lines.append(row("Boxes", (["couldn't check running helpers"] + boxes).joined(separator: " · ")))
        } else if model.checks.contains(where: { $0.row == .boxes && $0.severity == .fail }) {
            let rest = boxes.isEmpty ? "" : " · " + boxes.joined(separator: " · ")
            lines.append("  Boxes" + String(repeating: " ", count: 5) + ink.bad("can't open") + ink.detail(rest))
        } else if boxes.isEmpty == false || model.agentImageReady != nil {
            // `ready` only when no Boxes check has something to say.
            let quiet = model.checks.contains { $0.row == .boxes } == false
            let ready = model.agentImageReady.flatMap { quiet ? ["ready", $0] : nil } ?? []
            lines.append(row("Boxes", (ready + boxes).joined(separator: " · ")))
        }
        return lines
    }

    /// `10 proved · Claude, Codex, Cursor +7`; `9 of 10 proved · …` when
    /// one didn't stop; the names are the proved agents.
    /// Under `rv observe on`: `10 watching · Claude, Codex, Cursor +7`.
    /// An agent whose proof still stopped counts too: rv sees it.
    static func watchingRow(_ proofs: [HookProofResult], watched: [HookProofResult]) -> String {
        let seen = ordered(proofs.filter { $0.isProved || watched.contains($0) }.map(\.host))
        let count = seen.count == proofs.count ? "\(seen.count) watching" : "\(seen.count) of \(proofs.count) watching"
        guard seen.isEmpty == false else { return count }
        let names = seen.prefix(3).map(\.displayName).joined(separator: ", ")
        return count + " · " + names + (seen.count > 3 ? " +\(seen.count - 3)" : "")
    }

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
        // Not set up (or just uninstalled): one finding says it. Every
        // agent's missing hook and the missing rvd are that same fact, and
        // `rv setup` fixes all of them (18 Dec: 11 more lines said so).
        if model.service.state == .notInstalled { return out + leftoverFindings(model) }
        let unhooked = model.hosts.filter { $0.state == .absentFile || $0.state == .broken }.map(\.host)
        if unhooked.count > 1 {
            out.append(Finding(fail: true, what: DoctorProofWords.lost(count: unhooked.count), detail: nil,
                               fix: "\(program) setup", body: Self.agentList(unhooked, lead: nil)))
        }
        for host in model.hosts {
            switch host.state {
            case .absentFile, .broken:
                guard unhooked.count == 1 else { break }
                out.append(Finding(fail: true, what: "\(host.host.displayName) lost rv's hook", detail: nil, fix: "\(program) setup"))
            case .occupied:
                guard model.occupiedHosts.contains(host.host) else { break }
                out.append(Finding(fail: true, what: "\(host.host.displayName)'s hook slot holds another tool's hook",
                                   detail: "replace theirs, backed up first", fix: "\(program) setup --force"))
            case .wired, .missing: break
            }
        }
        // The same problem in many agents is one finding with one fix
        // (18 Dec: ten identical findings were hard to read).
        if model.lostHooks.count == 1, let host = model.lostHooks.first {
            out.append(Finding(fail: true, what: DoctorProofWords.lost(host), detail: DoctorProofWords.lostDetail,
                               fix: "\(program) setup"))
        } else if model.lostHooks.isEmpty == false {
            out.append(Finding(fail: true, what: DoctorProofWords.lost(count: model.lostHooks.count),
                               detail: nil, fix: "\(program) setup",
                               body: Self.agentList(model.lostHooks, lead: DoctorProofWords.lostDetail)))
        }
        var outcomes: [HookProofOutcome] = []
        for proof in model.failedProofs where outcomes.contains(proof.outcome) == false { outcomes.append(proof.outcome) }
        for outcome in outcomes {
            let hosts = model.failedProofs.filter { $0.outcome == outcome }.map(\.host)
            if hosts.count == 1, let host = hosts.first {
                out.append(Finding(fail: true, what: DoctorProofWords.didntStop(host),
                                   detail: DoctorProofWords.detail(outcome), fix: "\(program) setup"))
            } else {
                out.append(Finding(fail: true, what: DoctorProofWords.didntStop(count: hosts.count),
                                   detail: DoctorProofWords.detail(outcome), fix: "\(program) setup",
                                   body: Self.agentList(hosts, lead: nil)))
            }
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
        out += windowlessFindings(model.windowless)
        out += speedFindings(model.speed)
        out += checkFindings(model.checks)
        return out + leftoverFindings(model)
    }

    /// 22 Dec, Pantaa_Website: a box still runs an agent whose window is
    /// gone, so `rv claude` there gave up after 45 s. One finding a box;
    /// rv box done in that folder ends it and its work lands.
    static func windowlessFindings(_ boxes: [DoctorWindowlessBox]) -> [Finding] {
        boxes.map { box in
            var agents: [String] = []
            for agent in box.agents where agents.contains(agent) == false { agents.append(agent) }
            let names = BoxHelperWords.list(agents.map(DisplayedText.field))
            let start = agents.count == 1 ? "a new \(CommandVocabulary.program) \(DisplayedText.field(agents[0]))" : "a new start"
            return Finding(
                fail: false, what: "\(box.place)'s box still runs \(names) with no window", detail: nil, fix: nil,
                body: BoxHelperWords.wrap(
                    "Its window is gone, so \(start) there can't get in. End it from that folder; its work lands:",
                    width: bodyWidth),
                commands: [FixLine(command: "cd \(shellPath(box.path)) && \(CommandVocabulary.program) box done", note: nil)])
        }
    }

    /// `~/CodingProjects/Pantaa_Website` as is; a path with a space or a
    /// quote is single-quoted after its `~/`, so the command pastes whole.
    static func shellPath(_ path: String) -> String {
        let plain = path.unicodeScalars.allSatisfy { scalar in
            scalar.properties.isAlphabetic || ("0"..."9").contains(scalar) || "._-/~+@,:".unicodeScalars.contains(scalar)
        }
        guard plain == false else { return path }
        func quoted(_ text: Substring) -> String {
            "'" + text.map { $0 == "'" ? "'\\''" : String($0) }.joined() + "'"
        }
        return path.hasPrefix("~/") ? "~/" + quoted(path.dropFirst(2)) : quoted(Substring(path))
    }

    /// Each box run that never finished, by its folder, with what to do.
    static func unfinishedFindings(_ runs: [DoctorUnfinishedRun]) -> [Finding] {
        let program = CommandVocabulary.program
        let open = runs.filter { $0.blocked == false }
        var out: [Finding] = []
        if open.count > 1 {
            // 19 Dec: closing three boxes made three blocks of the same
            // words. Several runs are one finding, one command each.
            out.append(Finding(
                fail: false, what: "\(open.count) box runs never finished", detail: nil, fix: nil,
                body: BoxHelperWords.wrap("Their changes were never kept or dropped. Bring each back as it was, then keep or drop them with rv box done in that folder:", width: bodyWidth),
                commands: open.map { FixLine(command: boxDone($0.path), note: $0.since.map { "from \($0)" }) }))
        }
        for run in runs where run.blocked || open.count == 1 {
            out.append(Finding(
                fail: false, what: "A box run in \(run.place) never finished",
                detail: run.since.map { "from \($0)" },
                fix: run.blocked ? "\(program) workspace leftovers" : boxDone(run.path),
                body: BoxHelperWords.wrap(run.blocked
                    ? "Its changes were never kept or dropped, and rv can't tell which box they belong to, so it left them alone. See what rv knows:"
                    : "Its changes were never kept or dropped. Bring it back as it was, then keep or drop them with rv box done in that folder:", width: bodyWidth)))
        }
        return out
    }

    /// `rv workspace start --workspace ~/rv_test`: a run whose helper is
    /// gone comes back as it was, then is kept or dropped (rv box done
    /// needs a live helper; rv box list prints the same command).
    static func boxDone(_ path: String) -> String {
        "\(CommandVocabulary.program) workspace start --workspace \(path)"
    }

    /// Box leftovers: said even when rv isn't set up, which rv setup
    /// doesn't touch.
    static func leftoverFindings(_ model: DoctorViewModel) -> [Finding] {
        let program = CommandVocabulary.program
        let vms = vmFindings(model.vmsLeftOn) + unsureVMFindings(model.vmsUnsure, unchecked: model.vmsUnchecked)
        guard case .summary(let summary) = model.leftovers else { return vms }
        let hidden = summary.hiddenFolders.map { folder in
            Finding(fail: true, what: "\(folder) is hidden under an old box", detail: nil, fix: "\(program) workspace leftovers")
        }
        var runs = unfinishedFindings(summary.unfinished)
        // A VM beside an unfinished run is left to that run: said, never
        // turned off here.
        let withRuns = model.vmsWithUnfinishedRuns
        if withRuns.isEmpty == false, runs.isEmpty == false {
            let mib = withRuns.compactMap(\.memoryMiB).reduce(0, +)
            let places = BoxHelperWords.list(withRuns.map(\.place))
            let verb = withRuns.count == 1 ? "still has its box VM" : "still have their box VMs"
            runs[0].body = BoxHelperWords.wrap(
                "\(places) \(verb) on" + (mib > 0 ? ", up to \(DoctorMemoryWords.memory(mib))." : "."), width: bodyWidth)
                + runs[0].body
        }
        return hidden + runs + vms + parkedFindings(summary.parked)
    }

    /// 19 Dec: box VMs an earlier rv left on with no helper (pid 30892,
    /// 7 h). One finding; the one yes turns them off, their files stay.
    static func vmFindings(_ vms: [DoctorVMOn]) -> [Finding] {
        guard vms.isEmpty == false else { return [] }
        let one = vms.count == 1
        let mib = vms.compactMap(\.memoryMiB).reduce(0, +)
        let size = mib > 0 ? ", using up to \(DoctorMemoryWords.memory(mib))" : ""
        let what = one ? "\(vms[0].place)'s box VM is still on with nobody in it" : "\(vms.count) box VMs are still on with nobody in them"
        var body = BoxHelperWords.wrap(
            (one ? "An earlier rv left it on\(size). rv can turn it off; its files stay."
                : "An earlier rv left them on\(size). rv can turn them off; their files stay:"), width: bodyWidth)
        if one == false { body.append("  " + BoxHelperWords.list(vms.map(\.place))) }
        return [Finding(fail: false, what: what, detail: nil, fix: nil, body: body)]
    }

    /// 19 Dec: a box VM with no helper whose own seat list is gone, so rv
    /// can't tell if anyone is in it. Said plainly, never turned off.
    static func unsureVMFindings(_ vms: [DoctorVMOn], unchecked: [DoctorVMOn] = []) -> [Finding] {
        var out: [Finding] = []
        func size(_ vms: [DoctorVMOn]) -> String? {
            let mib = vms.compactMap(\.memoryMiB).reduce(0, +)
            return mib > 0 ? DoctorMemoryWords.memory(mib) : nil
        }
        func what(_ vms: [DoctorVMOn]) -> String {
            vms.count == 1 ? "\(vms[0].place)'s box VM is still on" : "\(vms.count) box VMs are still on"
        }
        if vms.isEmpty == false {
            let one = vms.count == 1
            let using = size(vms).map { ", but \(one ? "it's" : "they're") still using up to \($0)" } ?? ""
            let lead = "No box is open there\(using). "
                + (one ? "rv can't tell if anyone is in it, so it asks before turning it off; its files stay."
                    : "rv can't tell if anyone is in them, so it asks about each before turning it off; their files stay:")
            var body = BoxHelperWords.wrap(lead, width: bodyWidth)
            if one == false { body.append("  " + BoxHelperWords.list(vms.map(\.place))) }
            out.append(Finding(fail: false, what: what(vms), detail: nil, fix: nil, body: body))
        }
        if unchecked.isEmpty == false {
            let one = unchecked.count == 1
            let using = size(unchecked).map { " \(one ? "It's" : "They're") using up to \($0)." } ?? ""
            let lead = "rv couldn't read everything it needs to check \(one ? "it" : "them"), so it leaves \(one ? "it" : "them") alone.\(using)"
                + (one ? "" : ":")
            var body = BoxHelperWords.wrap(lead, width: bodyWidth)
            if one == false { body.append("  " + BoxHelperWords.list(unchecked.map(\.place))) }
            body += BoxHelperWords.wrap("See what rv could read:", width: bodyWidth)
            out.append(Finding(fail: false, what: what(unchecked), detail: nil, fix: "\(CommandVocabulary.program) doctor --details", body: body))
        }
        return out
    }

    /// Folders rv set aside for a box that is gone (N20): said once. Those
    /// whose old name rv knows and is free go back with the one yes (19
    /// Dec); the rest keep the command that opens them. Nothing is deleted.
    static func parkedFindings(_ folders: [DoctorParkedFolder]) -> [Finding] {
        guard folders.isEmpty == false else { return [] }
        let one = folders.count == 1
        let what = one ? "A folder rv set aside was never put back" : "\(folders.count) folders rv set aside were never put back"
        let back = folders.filter { $0.putBack != nil }
        let stay = folders.filter { $0.putBack == nil }
        var lead = "rv hides a project folder while its box is open. "
            + (one ? "That box is gone, so the files are still here under a hidden name."
                : "Those boxes are gone, so the files are still here under hidden names.")
        if back.isEmpty == false {
            lead += back.count == folders.count
                ? (one ? " rv can put it back where it was; nothing is deleted:" : " rv can put them back where they were; nothing is deleted:")
                : " rv can put \(back.count == 1 ? "this one" : "these") back; nothing is deleted:"
        } else {
            lead += one ? " Look inside, then move it back where it belongs:" : " Look inside, then move each back where it belongs:"
        }
        var body = BoxHelperWords.wrap(lead, width: bodyWidth)
        body += back.map { folder in
            let notes = [folder.guessed ? "named from its contents" : nil, folder.since.map { "set aside \($0)" }]
            return "  " + ([folder.was ?? folder.path] + notes.compactMap { $0 }).joined(separator: " · ")
        }
        if back.isEmpty == false, stay.isEmpty == false {
            body += BoxHelperWords.wrap(
                stay.count == 1 ? "This one needs you: look inside, then move it back:" : "These need you: look inside, then move each back:",
                width: bodyWidth)
        }
        let commands = stay.map { folder in
            let taken = folder.was.map { was in
                folder.guessed ? "looks like \(String(was.split(separator: "/").last ?? Substring(was))), \(was) is taken" : "\(was) is taken"
            }
            let unknown = folder.was == nil ? "rv doesn't know its project" : nil
            let notes = [taken, unknown, folder.since.map { "from \($0)" }].compactMap { $0 }
            return FixLine(command: "open \(folder.path)", note: notes.isEmpty ? nil : notes.joined(separator: " · "))
        }
        return [Finding(fail: false, what: what, detail: nil, fix: nil, body: body, commands: commands)]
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

    /// `Grok, Pi, OpenCode, Claude Code, …` under a grouped finding,
    /// wrapped to the body width, after an optional lead sentence.
    static func agentList(_ hosts: [HookHost], lead: String?) -> [String] {
        let names = hosts.map(\.agentName).joined(separator: ", ") + "."
        return BoxHelperWords.wrap((lead.map { $0 + ": " } ?? "") + names, width: bodyWidth)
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
            let agent = known ? "with an agent still in it" : "maybe with an agent in it"
            let held = helper.place.map { "Only \($0)'s box is held up." } ?? "Only that box is held up."
            out.append(Finding(
                fail: true, what: what, detail: nil, fix: nil,
                body: BoxHelperWords.wrap("pid \(helper.pid)\(since), \(agent). \(held)", width: bodyWidth),
                boxHelper: true))
        }
        return out
    }
}
