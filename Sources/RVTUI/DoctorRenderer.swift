import RVDomain
import RVPresentation
import RVTheme

/// Vercel-quiet doctor: silver sections, status ink, copy-pasteable Next.
public struct DoctorRenderer: FrameRenderer {
    public static let leadingPad = "  "

    public init() {}

    public func render(_ model: DoctorViewModel, palette: Palette) -> [String] {
        var lines: [String] = []
        lines.append(contentsOf: serviceSection(model.service, palette: palette))
        let indent = String(repeating: " ", count: serviceMark(model.service.state).count
            + Self.serviceGap.count * 2 + Self.serviceStateWidth)
        if let uptime = model.rvdUptime {
            lines.append(indent + paint(uptime, slot: palette.silver, reset: palette.reset))
        }
        if let health = model.rvdHealth {
            lines.append(indent + paint("last day: " + health, slot: palette.silver, reset: palette.reset))
        }
        lines.append("")
        lines.append(contentsOf: hostsSection(model.hosts, palette: palette))
        lines.append("")
        if let proofs = proofsSection(model, palette: palette) {
            lines.append(contentsOf: proofs)
            lines.append("")
        }
        lines.append(contentsOf: packsSection(model.packs, palette: palette))
        lines.append("")
        lines.append(contentsOf: configSection(model, palette: palette))
        if model.problems.isEmpty == false {
            lines.append("")
            lines.append(contentsOf: problemsSection(model.problems, palette: palette))
        }
        if model.checks.isEmpty == false {
            lines.append("")
            lines.append(contentsOf: checksSection(model.checks, palette: palette))
        }
        if let leftovers = model.leftovers {
            lines.append("")
            lines.append(contentsOf: leftoversSection(leftovers, palette: palette))
        }
        if let helpers = model.boxHelpers, var section = boxHelpersSection(helpers, palette: palette) {
            section += boxVMLines(model, palette: palette)
            lines.append("")
            lines.append(contentsOf: section)
        }
        if let box = model.box {
            lines.append("")
            let ink = box.wall == "none" ? palette.mark : palette.fact
            lines.append(contentsOf: [heading("Box", palette: palette), "  \(paint(box.line, slot: ink, reset: palette.reset))"])
        }
        if let next = nextSection(model, palette: palette) {
            lines.append("")
            lines.append(contentsOf: next)
        }
        return lines.map { $0.isEmpty ? $0 : Self.leadingPad + $0 }
    }

    /// Each proof call (`rm -rf ~` through the agent's own hook) and each
    /// lost hook; nil when doctor ran no proof and lost nothing.
    private func proofsSection(_ model: DoctorViewModel, palette: Palette) -> [String]? {
        let proofs = model.proofs ?? []
        guard proofs.isEmpty == false || model.lostHooks.isEmpty == false else { return nil }
        let names = proofs.map(\.host) + model.lostHooks
        let nameWidth = names.map(\.displayName.count).max() ?? 0
        var lines = [heading("Proofs  \(HookProof.command) through each agent's hook", palette: palette)]
        let watched = model.watchedHosts
        for proof in proofs {
            if watched.contains(proof) {
                // `rv observe on`: rvd let it run, as observe does.
                lines.append("\(paint("•", slot: palette.allow, reset: palette.reset))  "
                    + "\(padRight(proof.host.displayName, to: nameWidth))  "
                    + paint("watching · observe is on · \(proof.milliseconds) ms", slot: palette.fact, reset: palette.reset))
                continue
            }
            let ink = proof.isProved ? palette.allow : palette.deny
            let text = proof.isProved ? "stopped · \(proof.milliseconds) ms" : DoctorProofWords.detail(proof.outcome)
            lines.append("\(paint(proof.isProved ? "•" : "◦", slot: ink, reset: palette.reset))  "
                + "\(padRight(proof.host.displayName, to: nameWidth))  \(paint(text, slot: proof.isProved ? palette.fact : ink, reset: palette.reset))")
            if proof.isProved == false {
                lines.append("   \(String(repeating: " ", count: nameWidth + 2))\(fixLine("rv setup", palette: palette))")
            }
        }
        for host in model.lostHooks {
            lines.append("\(paint("◦", slot: palette.deny, reset: palette.reset))  "
                + "\(padRight(host.displayName, to: nameWidth))  \(paint("lost rv's hook", slot: palette.deny, reset: palette.reset))")
            lines.append("   \(String(repeating: " ", count: nameWidth + 2))\(fixLine("rv setup", palette: palette))")
        }
        return lines
    }

    private func heading(_ text: String, palette: Palette) -> String {
        paint(text, slot: palette.silver, reset: palette.reset)
    }

    /// Wide enough for `not installed`; keeps meta + detail on one column.
    private static let serviceStateWidth = 13
    private static let serviceGap = "  "

    private func serviceSection(_ service: DoctorServiceView, palette: Palette) -> [String] {
        let mark = serviceMark(service.state)
        let state = padRight(serviceStateText(service.state), to: Self.serviceStateWidth)
        let ink = serviceInk(service.state, palette: palette)
        let gap = Self.serviceGap
        let factIndent = String(
            repeating: " ",
            count: mark.count + gap.count + state.count + gap.count
        )

        var lines = [
            heading("Service", palette: palette),
            "\(paint(mark, slot: ink, reset: palette.reset))\(gap)\(paint(state, slot: palette.fact, reset: palette.reset))\(gap)\(paint(serviceMeta(service), slot: palette.silver, reset: palette.reset))",
            "\(factIndent)\(paint(serviceDetail(service), slot: palette.silver, reset: palette.reset))",
        ]
        if let warning = service.warning, warning.isEmpty == false {
            lines.append("\(factIndent)\(paint(warning, slot: palette.deny, reset: palette.reset))")
        }
        if let fix = service.fix {
            lines.append("\(factIndent)\(fixLine(fix, palette: palette))")
        }
        return lines
    }

    /// Every warn/fail row ends with one copy-pasteable repair line.
    private func fixLine(_ fix: String, palette: Palette) -> String {
        paint("fix: \(fix)", slot: palette.silver, reset: palette.reset)
    }

    private func problemsSection(_ problems: [DoctorProblem], palette: Palette) -> [String] {
        var lines = [heading("Problems", palette: palette)]
        for problem in problems {
            let ink = problem.severity == .fail ? palette.deny : palette.mark
            lines.append("\(paint("◦", slot: ink, reset: palette.reset))  \(paint(problem.summary, slot: ink, reset: palette.reset))")
            lines.append("   \(fixLine(problem.fix, palette: palette))")
        }
        return lines
    }

    /// One line per check: `◦ [boxes] what · what doctor looked at`, then its fix.
    private func checksSection(_ checks: [DoctorMoreCheck], palette: Palette) -> [String] {
        var lines = [heading("Checks", palette: palette)]
        for check in checks {
            let ink = check.severity == .fail ? palette.deny : palette.mark
            lines.append("\(paint("◦", slot: ink, reset: palette.reset))  [\(check.row.rawValue)] "
                + "\(paint(check.what, slot: ink, reset: palette.reset)) · \(check.detail)")
            if let fix = check.fix { lines.append("   \(fixLine(fix, palette: palette))") }
        }
        return lines
    }

    private func hostsSection(_ hosts: [DoctorHostView], palette: Palette) -> [String] {
        let nameWidth = hosts.map(\.host.displayName.count).max() ?? 0
        var lines = [heading("Hosts", palette: palette)]
        for host in hosts {
            lines.append(hostRow(host, nameWidth: nameWidth, palette: palette))
            if let fix = hostFix(host.state) {
                lines.append("   \(String(repeating: " ", count: nameWidth + 2))\(fixLine(fix, palette: palette))")
            }
        }
        return lines
    }

    /// Undetected hosts (`missing`) are informational, not a problem.
    private func hostFix(_ state: DoctorHostState) -> String? {
        switch state {
        case .absentFile, .broken:
            "rv setup"
        case .occupied:
            "rv setup --force"
        case .wired, .missing:
            nil
        }
    }

    private func hostRow(_ host: DoctorHostView, nameWidth: Int, palette: Palette) -> String {
        let good = host.state == .wired
        let mark = good ? "•" : "◦"
        let ink = hostInk(host.state, palette: palette)
        let paintedMark = paint(mark, slot: ink, reset: palette.reset)
        let name = padRight(host.host.displayName, to: nameWidth)
        let statusText: String
        if host.state == .wired {
            switch host.fileTools {
            case .wired:
                statusText = "wired · file-tool"
            case .shellOnly:
                statusText = "wired · shell-only"
            case .notApplicable:
                statusText = host.state.rawValue
            }
        } else {
            statusText = host.state.rawValue
        }
        let status = paint(statusText, slot: good ? palette.fact : ink, reset: palette.reset)
        return "\(paintedMark)  \(name)  \(status)"
    }

    private func packsSection(_ packs: DoctorPacksView, palette: Palette) -> [String] {
        var lines = [heading("Packs", palette: palette)]
        switch packs.registry {
        case .broken:
            lines.append("  \(paint("broken", slot: palette.deny, reset: palette.reset))")
            lines.append("  \(fixLine("run rv packs for the error; reinstall rv if core packs fail to load", palette: palette))")
        case .ready where packs.areDayOnePacksReady == false:
            let disabled = joinedList(packs.missingDayOne.map(\.rawValue).sorted())
            lines.append("  \(paint("disabled \(disabled)", slot: palette.deny, reset: palette.reset))")
            let ids = packs.missingDayOne.map(\.rawValue).sorted().joined(separator: " ")
            lines.append("  \(fixLine("rv packs enable \(ids)", palette: palette))")
        case .ready:
            // Day-one IDs only — extras scale via count, not a runaway · list.
            let dayOne = packs.dayOneEnabled.map(\.rawValue).joined(separator: " · ")
            lines.append("  \(paint(dayOne, slot: palette.fact, reset: palette.reset))")
            lines.append("  \(paint(extrasLine(packs.extrasEnabled.count), slot: palette.silver, reset: palette.reset))")
        }
        return lines
    }

    private func extrasLine(_ count: Int) -> String {
        switch count {
        case 0:
            "extras off"
        case 1:
            "+1 extra"
        default:
            "+\(count) extras"
        }
    }

    private func configSection(_ model: DoctorViewModel, palette: Palette) -> [String] {
        let configInk = model.config == .readable ? palette.fact : palette.deny
        let ledger = model.blocksEnabled ? "on" : "off"
        let body = paint(
            (model.modeWord.map { "\($0) · " } ?? "")
                + "\(model.config.rawValue) · grade \(model.grade.rawValue) · safety \(model.safety.rawValue) · block ledger \(ledger)",
            slot: configInk,
            reset: palette.reset
        )
        let judge = !model.judgeEnabled
            ? "judge  off · opt in with judge.mode"
            : (model.judgeLive ? "judge  live" : "judge  shadow · logs only")
        var lines = [
            heading("Config", palette: palette),
            "  \(body)",
            "  \(paint(judge, slot: palette.fact, reset: palette.reset))",
        ]
        if model.config == .unreadable {
            lines.append("  \(fixLine("chmod u+rwx ~/.config/rv", palette: palette))")
        }
        return lines
    }

    private func leftoversSection(_ leftovers: DoctorLeftoversView, palette: Palette) -> [String] {
        let body: String
        switch leftovers {
        case .notApplicable:
            body = paint("not applicable (macOS workspaces only)", slot: palette.silver, reset: palette.reset)
        case .summary(let summary) where summary.isEmpty:
            body = paint("no leftovers", slot: palette.fact, reset: palette.reset)
        case .summary(let summary):
            let stranded = summary.strandedImages.map { counted($0, "stranded image") } ?? "stranded images unknown"
            let parts = [
                counted(summary.sessions, "unfinished session"),
                stranded,
                counted(summary.unattachedImageFiles, "unattached image file"),
            ] + (summary.parked.isEmpty ? [] : ["\(summary.parked.count) \(summary.parked.count == 1 ? "folder" : "folders") set aside"])
            let text = parts.joined(separator: " · ")
            body = paint(text, slot: palette.mark, reset: palette.reset)
        }
        var lines = [heading("Workspaces", palette: palette), "  \(body)"]
        if case .summary(let summary) = leftovers {
            lines += summary.hiddenFolders.map { folder in
                "  " + paint("✕ \(folder) is hidden under a stranded rv image", slot: palette.deny, reset: palette.reset)
            }
            lines += summary.parked.map { folder in
                "  " + paint("◐ \(folder.path) was set aside for a box that is gone", slot: palette.mark, reset: palette.reset)
                    + (folder.since.map { "  " + paint("from \($0)", slot: palette.silver, reset: palette.reset) } ?? "")
                    + (Self.parkedWas(folder).map { " " + paint("· \($0)", slot: palette.silver, reset: palette.reset) } ?? "")
            }
        }
        return lines
    }

    /// Every running box helper, trusted or not; nil off macOS.
    private func boxHelpersSection(_ view: DoctorBoxHelpersView, palette: Palette) -> [String]? {
        var lines = [heading("Box helpers", palette: palette)]
        switch view {
        case .notApplicable:
            return nil
        case .unknown(let why):
            lines.append("  " + paint("unknown: \(why)", slot: palette.mark, reset: palette.reset))
            return lines
        case .checked(let helpers, let unreadable):
            if helpers.isEmpty { lines.append("  " + paint("none running", slot: palette.fact, reset: palette.reset)) }
            for helper in helpers {
                let (mark, text, ink) = Self.helperState(helper, palette: palette)
                lines.append("\(paint(mark, slot: ink, reset: palette.reset))  \(paint(helper.label, slot: palette.fact, reset: palette.reset))  \(paint(text, slot: ink, reset: palette.reset))")
                if let path = helper.facts.executablePath {
                    lines.append("   " + paint(path, slot: palette.silver, reset: palette.reset))
                }
                if helper.facts.verdict.isStale {
                    let fix = helper.needsPerson ? "quit the agent in that box, then: kill \(helper.pid)" : "rv doctor stops it"
                    lines.append("   " + fixLine(fix, palette: palette))
                }
            }
            if unreadable > 0 {
                lines.append("  " + paint(
                    "\(unreadable == 1 ? "1 process" : "\(unreadable) processes") could not be read; a helper among them would not show here",
                    slot: palette.mark, reset: palette.reset))
            }
            return lines
        }
    }

    /// Each box micro-VM still on: folder, memory, since when, and what
    /// doctor makes of it (19 Dec: details said "none running" while four
    /// VMs were on).
    private func boxVMLines(_ model: DoctorViewModel, palette: Palette) -> [String] {
        guard model.vmsOn.isEmpty == false else { return [] }
        let leftOn = Set(model.vmsLeftOn.map(\.pid))
        let unsure = Set(model.vmsUnsure.map(\.pid))
        let unchecked = Set(model.vmsUnchecked.map(\.pid))
        let withRuns = Set(model.vmsWithUnfinishedRuns.map(\.pid))
        var lines = ["", heading("Box VMs", palette: palette)]
        for vm in model.vmsOn {
            let facts = [vm.memoryMiB.map { "up to " + DoctorMemoryWords.memory($0) }, vm.since.map { "on since \($0)" },
                         vm.olderRv ? "an earlier rv's" : nil].compactMap { $0 }
            let state: String
            if leftOn.contains(vm.pid) { state = "nobody in it · rv turns it off" }
            else if withRuns.contains(vm.pid) { state = "its run never finished · left to that run" }
            else if unsure.contains(vm.pid) { state = "no box open · rv can't tell if anyone is in it" }
            else if unchecked.contains(vm.pid) { state = "rv couldn't check it fully · left alone" }
            else { state = "its box is open" }
            lines.append("•  \(paint(vm.path, slot: palette.fact, reset: palette.reset))  \(paint(state, slot: palette.silver, reset: palette.reset))")
            if facts.isEmpty == false {
                lines.append("   " + paint(facts.joined(separator: " · ") + " · pid \(vm.pid)", slot: palette.silver, reset: palette.reset))
            }
        }
        return lines
    }

    static func helperState(_ helper: DoctorBoxHelper, palette: Palette) -> (String, String, String) {
        let attached: String = switch helper.facts.attached {
        case true?: " · agent attached"
        case false?: ""
        case nil: " · attachment unknown"
        }
        switch helper.facts.verdict {
        case .current:
            return ("•", "trusted" + attached, palette.fact)
        case .unknown:
            return ("◦", "unknown: a check could not answer" + attached, palette.mark)
        case .stale(let reasons):
            let why = reasons.map { reason in
                switch reason {
                case .replaced: "its file was replaced since it started"
                case .signatureInvalid: "code signing refuses it"
                case .otherInstall: "not this rv's helper"
                }
            }.joined(separator: "; ")
            return ("◦", "not trusted: \(why)" + attached, palette.deny)
        }
    }

    private func counted(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    private func nextSection(_ model: DoctorViewModel, palette: Palette) -> [String]? {
        let actions = nextActions(for: model)
        guard actions.isEmpty == false else { return nil }
        let arrow = paint("→  ", slot: palette.silver, reset: palette.reset)
        return [heading("Next", palette: palette)] + actions.map { "\(arrow)\($0)" }
    }

    /// Occupied is not fixable by plain `rv setup`; `--force` is the one-stop repair.
    /// Disabled day-one packs are a config flip, not a setup rewrite.
    private func nextActions(for model: DoctorViewModel) -> [String] {
        var actions: [String] = []
        // Most severe first: without rvd every agent command is refused,
        // so its repair leads, before housekeeping.
        if model.service.state != .running {
            // A bare command, pasteable as is; the full fix is under Service.
            let command = model.service.state == .down ? "rv service restart" : "rv setup"
            actions.append("\(command)    rvd is \(serviceStateText(model.service.state))")
        }
        if model.packs.registry == .ready, model.packs.missingDayOne.isEmpty == false {
            let ids = model.packs.missingDayOne.map(\.rawValue).sorted().joined(separator: " ")
            actions.append("rv packs enable \(ids)")
        }

        let fixable = model.hosts.filter { hostNeedsSetup($0.state) }
        let occupied = model.hosts.filter { $0.state == .occupied }
        let fixNames = joinedList(fixable.map(\.host.displayName))
        let occupiedNames = joinedList(occupied.map(\.host.displayName))

        switch (fixable.isEmpty, occupied.isEmpty) {
        case (true, true):
            break
        case (false, true):
            actions.append("rv setup    Wire \(fixNames)")
        case (true, false):
            actions.append("rv setup --force    Replace occupied \(occupiedNames)")
        case (false, false):
            actions.append("rv setup --force    Wire \(fixNames); replace occupied \(occupiedNames)")
        }
        if case .summary(let summary) = model.leftovers, let folder = summary.hiddenFolders.first {
            let more = summary.hiddenFolders.count > 1 ? " and \(summary.hiddenFolders.count - 1) more" : ""
            actions.append("rv workspace leftovers    Detach the rv image hiding \(folder)\(more)")
        } else if case .summary(let summary) = model.leftovers, summary.isEmpty == false {
            actions.append("rv workspace leftovers    Review unfinished sessions and stranded images")
        }
        return actions
    }

    private func hostNeedsSetup(_ state: DoctorHostState) -> Bool {
        switch state {
        case .missing, .absentFile, .broken:
            true
        case .wired, .occupied:
            false
        }
    }

    private func serviceStateText(_ state: DoctorServiceState) -> String {
        switch state {
        case .running:
            "running"
        case .down:
            "down"
        case .skew:
            "skew"
        case .notInstalled:
            "not installed"
        }
    }

    private func serviceMark(_ state: DoctorServiceState) -> String {
        state == .running ? "•" : "◦"
    }

    private func serviceInk(_ state: DoctorServiceState, palette: Palette) -> String {
        switch state {
        case .running:
            palette.allow.isEmpty ? palette.heading : palette.allow
        case .down, .skew:
            palette.deny
        case .notInstalled:
            palette.mark
        }
    }

    private func hostInk(_ state: DoctorHostState, palette: Palette) -> String {
        switch state {
        case .wired:
            palette.allow.isEmpty ? palette.heading : palette.allow
        case .occupied, .missing, .absentFile:
            palette.mark
        case .broken:
            palette.deny
        }
    }

    private func serviceMeta(_ service: DoctorServiceView) -> String {
        switch service.state {
        // `serviceSemver` is the IPC service API version, not rv's release
        // version: label it so 1.0.0 is not read as the rvd build.
        case .running:
            "\(service.protocolName) · api \(service.serviceSemver ?? "unknown")"
        case .skew:
            service.serviceSemver.map { "\(service.protocolName) · api \($0)" } ?? service.protocolName
        case .down, .notInstalled:
            service.serviceSemver.map { "api \($0) · unavailable" } ?? "unavailable"
        }
    }

    private func serviceDetail(_ service: DoctorServiceView) -> String {
        "\(service.label) · launch-agent \(service.launchAgent.rawValue) · local packs \(service.fallback.rawValue)"
    }

    private func joinedList(_ names: [String]) -> String {
        switch names.count {
        case 0:
            return ""
        case 1:
            return names[0]
        case 2:
            return names.joined(separator: " and ")
        default:
            let head = names.dropLast().joined(separator: ", ")
            return "\(head), and \(names[names.count - 1])"
        }
    }

    /// `rv can put it back at ~/Hive (named from its contents)`, `~/Clank is taken`.
    static func parkedWas(_ folder: DoctorParkedFolder) -> String? {
        guard let was = folder.was else { return "rv doesn't know which project it was" }
        let how = folder.guessed ? " (named from its contents)" : ""
        return folder.putBack != nil ? "rv can put it back at \(was)\(how)" : "\(was)\(how) is taken"
    }
}
