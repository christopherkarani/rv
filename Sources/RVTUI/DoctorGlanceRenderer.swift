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
    }

    public func render(_ model: DoctorViewModel, palette: Palette) -> [String] {
        let ink = Ink(palette)
        let findings = Self.findings(model)
        var lines: [String] = []
        if let version { lines.append(ink.detail(version)) }
        let time = seconds.map { " " + ink.detail(Ink.timing($0)) } ?? ""
        lines.append(verdict(model, findings: findings, ink: ink) + time)
        lines.append("")
        lines += rows(model, ink: ink)
        for finding in findings {
            lines.append("")
            let glyph = finding.fail ? ink.stopped : ink.watched
            lines.append("  \(glyph) \(finding.what)" + (finding.detail.map { "  " + ink.detail($0) } ?? ""))
            if let fix = finding.fix {
                lines.append(fix.hasPrefix("\(CommandVocabulary.program) ")
                    ? "    " + ink.command(fix)
                    : "    " + ink.detail(fix))
            }
        }
        lines.append("")
        lines.append(ink.hint("Everything:", command: "\(CommandVocabulary.program) doctor --details"))
        return lines
    }

    // MARK: - The verdict

    func verdict(_ model: DoctorViewModel, findings: [Finding], ink: Ink) -> String {
        switch model.service.state {
        case .notInstalled: return "\(ink.watched) rv isn't set up on \(machine) yet"
        case .down, .skew: return "\(ink.stopped) rv isn't guarding \(machine)"
        case .running: break
        }
        let lost = model.hosts.filter { Self.lostHook($0.state) }.count
        if lost > 0 { return "\(ink.stopped) rv isn't guarding \(lost == 1 ? "1 agent" : "\(lost) agents")" }
        if findings.contains(where: \.fail) {
            return "\(ink.stopped) rv is running, but \(findings.count == 1 ? "1 thing needs" : "\(findings.count) things need") you"
        }
        if model.hosts.contains(where: { $0.state == .wired }) == false {
            return "\(ink.watched) rv is running, no agents connected yet"
        }
        if findings.isEmpty == false {
            return "\(ink.watched) rv is guarding \(machine) · \(findings.count == 1 ? "1 thing needs" : "\(findings.count) things need") you"
        }
        return ink.doneLine("rv is guarding \(machine)")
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
        lines.append(row("rvd", service))
        let wired = Self.ordered(model.hosts.filter { $0.state == .wired }.map(\.host))
        if wired.isEmpty == false {
            let names = wired.prefix(3).map(\.displayName) + (wired.count > 3 ? ["+\(wired.count - 3)"] : [])
            let list = wired.count > 3
                ? names.dropLast().joined(separator: ", ") + " " + (names.last ?? "")
                : names.joined(separator: ", ")
            lines.append(row("Agents", "\(wired.count) covered · \(list)"))
        } else {
            lines.append(row("Agents", "none connected"))
        }
        let packs = model.packs.dayOneEnabled.map { Self.packWord($0.rawValue) }
        let extras = model.packs.extrasEnabled.count
        var rules = packs.isEmpty ? "none" : packs.joined(separator: ", ")
        if extras > 0 { rules += " +\(extras)" }
        rules += model.judgeEnabled ? (model.judgeLive ? " · judge on" : " · judge logs only") : " · judge off"
        lines.append(row("Rules", rules))
        if case .summary(let summary) = model.leftovers, summary.sessions > 0 {
            lines.append(row("Boxes", summary.sessions == 1 ? "1 run never came home" : "\(summary.sessions) runs never came home"))
        }
        return lines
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
        if case .summary(let summary) = model.leftovers {
            for folder in summary.hiddenFolders {
                out.append(Finding(fail: true, what: "\(folder) is hidden under an old box", detail: nil, fix: "\(program) workspace leftovers"))
            }
        }
        return out
    }
}
