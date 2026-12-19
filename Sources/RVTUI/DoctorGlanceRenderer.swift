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
        lines += Self.findingLines(findings, ink: ink)
        lines.append("")
        if model.week != nil {
            lines.append(ink.hint("What happened:", command: "\(CommandVocabulary.program) doctor history"))
        }
        if model.observingAll {
            lines.append(ink.hint("Guard again:", command: "\(CommandVocabulary.program) observe off"))
        }
        lines.append(ink.hint("Everything:", command: "\(CommandVocabulary.program) doctor --details"))
        return lines
    }

    /// Each finding after a blank line: glyph and what, grey body, fixes.
    static func findingLines(_ findings: [Finding], ink: Ink) -> [String] {
        var lines: [String] = []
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
            for line in finding.commands {
                lines.append("    " + ink.command(line.command) + (line.note.map { "  " + ink.detail($0) } ?? ""))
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
            let time = seconds.map { " " + ink.detail(Ink.timing($0)) } ?? ""
            lines.append(verdict(model, findings: findings, ink: ink) + time)
        }
        // Only what the fix changed prints in full; what was already on
        // screen above is one line (18 Dec: 25 lines of repeats).
        let shown = Set((before.map(Self.findings) ?? []).map(\.what))
        let new = findings.filter { shown.contains($0.what) == false }
        let left = findings.filter { shown.contains($0.what) }
        guard findings.isEmpty == false else { return lines }
        if lines.isEmpty == false { lines.append("") }
        if new.isEmpty == false {
            lines.append(new.count == 1 ? "One is yours:" : "\(new.count) are yours:")
            // The heading stands in for the first blank line.
            lines += Self.findingLines(new, ink: ink).dropFirst()
        }
        if left.isEmpty == false {
            if new.isEmpty == false { lines.append("") }
            let what = left.count == 1 ? (left.first?.what ?? "") : "\(left.count) things from above"
            lines.append(ink.detail("Still open: \(what)"))
        }
        return lines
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
        if let proofs = model.proofs, proofs.isEmpty == false, model.watchedHosts.isEmpty == false {
            lines.append(row("Agents", Self.watchingRow(proofs, watched: model.watchedHosts)))
        } else if let proofs = model.proofs, proofs.isEmpty == false {
            lines.append(row("Agents", Self.provedRow(proofs)))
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
            boxes.append((count == 1 ? "1 box on" : "\(count) boxes on") + (mib > 0 ? ", \(Self.memory(mib))" : "")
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
        for proof in model.unprovedHosts where outcomes.contains(proof.outcome) == false { outcomes.append(proof.outcome) }
        for outcome in outcomes {
            let hosts = model.unprovedHosts.filter { $0.outcome == outcome }.map(\.host)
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
        out += speedFindings(model.speed)
        out += checkFindings(model.checks)
        return out + leftoverFindings(model)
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

    /// Box leftovers: said even when rv isn't set up, which rv setup
    /// doesn't touch.
    static func leftoverFindings(_ model: DoctorViewModel) -> [Finding] {
        let program = CommandVocabulary.program
        guard case .summary(let summary) = model.leftovers else {
            return vmsAlone(model).map { vmAloneFinding($0) }
        }
        let hidden = summary.hiddenFolders.map { folder in
            Finding(fail: true, what: "\(folder) is hidden under an old box", detail: nil, fix: "\(program) workspace leftovers")
        }
        var unfinished = unfinishedFindings(summary.unfinished)
        var vmFindings: [Finding] = []
        // 19 Dec: a micro-VM left on with no helper (pid 30892, 7 h, an
        // older rv's). Said under its folder's unfinished run when there is
        // one, else on its own; rv box done ends it.
        for vm in vmsAlone(model) {
            let size = vm.memoryMiB.map { ", using up to \(Self.memory($0))," } ?? ""
            let line = "Its micro-VM is still on\(size) with nobody in it."
            if let index = summary.unfinished.firstIndex(where: { $0.place == vm.place && $0.blocked == false }) {
                unfinished[index].body += BoxHelperWords.wrap(line + " Ending the run turns it off.", width: bodyWidth)
            } else {
                vmFindings.append(vmAloneFinding(vm))
            }
        }
        return hidden + unfinished + vmFindings + parkedFindings(summary.parked)
    }

    /// `rv-qa-box-pi's box is still on with nobody in it`, and how to end it.
    static func vmAloneFinding(_ vm: DoctorVMOn) -> Finding {
        let size = vm.memoryMiB.map { ", using up to \(Self.memory($0))," } ?? ""
        return Finding(
            fail: false, what: "\(vm.place)'s box is still on with nobody in it", detail: nil,
            fix: "\(CommandVocabulary.program) box done \(vm.path)",
            body: BoxHelperWords.wrap("Its micro-VM is still on\(size) with nobody in it. Turn it off; its files stay:", width: bodyWidth))
    }

    /// Micro-VMs on whose folder no box helper holds: left on.
    static func vmsAlone(_ model: DoctorViewModel) -> [DoctorVMOn] {
        let held = Set((model.boxHelpers?.helpers ?? []).compactMap(\.place))
        return model.vmsOn.filter { held.contains($0.place) == false }
    }

    /// `2 GB`, `1.5 GB`, `512 MB`.
    static func memory(_ mib: Int) -> String {
        guard mib >= 1024 else { return "\(mib) MB" }
        let tenths = (mib * 10 + 512) / 1024
        return tenths % 10 == 0 ? "\(tenths / 10) GB" : "\(tenths / 10).\(tenths % 10) GB"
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
            let notes = [taken, folder.since.map { "from \($0)" }].compactMap { $0 }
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
