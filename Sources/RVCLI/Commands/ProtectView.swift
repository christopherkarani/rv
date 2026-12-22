import Foundation
import RVDomain
import RVHistory
import RVPacks
import RVPolicy
import RVPresentation
import RVService

/// Fills `rv protect`'s view models from the owner's files: `[packs]`,
/// the packs folder, machine policy and guard mode. Reads only; the one
/// look outside rv's files is `onPath`, whether a tool's command is on
/// PATH (never run).
enum ProtectView {
    /// Bare `rv protect`. `onPath` answers whether a command is on PATH.
    static func overview(
        home: HomeDirectory, now: Date = Date(), observing: Bool? = nil, onPath: (String) -> Bool
    ) throws -> ProtectOverview {
        // One answer for every screen: left out, it is read from this HOME.
        let observing = observing ?? ObservingState.current(home: home).isMachineWide
        let snapshot = try PacksFacade.list(home: home)
        let list = try PackToolList.load(home: home, onPath: onPath)
        // Nothing is counted from a log that is off: "quiet" would be a guess.
        let week = DecisionLog.isEnabled(inConfigDirectory: RVPolicyPaths.configDirectory(home: home))
            ? PackWeek.load(home: home, now: now, watching: observing) : nil
        func tool(_ tool: PackTool) -> ProtectOverview.Tool {
            var part: String?
            if case .part(let on, let total) = tool.state { part = "\(on) of \(total) packs on" }
            return ProtectOverview.Tool(
                name: DisplayedText.field(tool.name),
                stops: PackDisplay.stops[tool.id.rawValue] ?? DisplayedText.field(tool.line),
                stopped: week?.count(in: tool.packIDs), requiredByTeam: tool.isRequiredByTeam, part: part)
        }
        let offs = turnedOff(list, home: home, now: now)
        let on = list.tools.filter { $0.state != .off }
        let start = dayOnePackIDs.compactMap { id in on.first { $0.id == id } }
        let added = on.filter { dayOnePackIDs.contains($0.id) == false }

        let rules = ((try? PolicyWorkspace(home: home).loadMachineDocument().rules) ?? [])
            .filter { $0.verdict != .allow && $0.isLive(at: now) }
            .map { rule in
                ProtectOverview.Rule(
                    words: DisplayedText.field(rule.english ?? RuleExamples.covers(rule.predicate)),
                    minutesLeft: rule.expiresAt.map { max(1, Int(($0.timeIntervalSince(now) / 60).rounded(.up))) },
                    stopped: week.map { $0.count(of: rule.id) })
            }

        let broken = snapshot.refusedCustomPacks.map { problem in
            ProtectOverview.Broken(
                name: DisplayedText.field(problem.label.hasPrefix("custom.") ? String(problem.label.dropFirst(7)) : problem.label),
                why: DisplayedText.field(problem.why),
                command: "rv packs test \(DisplayedText.field(problem.label))")
        }

        let file = PacksConfigStore.configURL(home: home).path
        // A config rv can't read is said, never read as "nothing skipped"
        // (every bundled pack is enforced then: PacksConfigStore fails closed).
        let unreadable = (try? PacksConfigStore.load(home: home)) == nil
        let problems = unreadable ? [] : ((try? PacksFacade.configProblems(home: home)) ?? [])
        let skipped = problems.flatMap { $0.lines(file: DisplayedText.field(file)) }
        return ProtectOverview(
            tools: (start + added).map(tool), rules: rules,
            off: offs.map { off in
                ProtectOverview.Off(
                    name: DisplayedText.field(off.tool.name), until: off.until.map { time($0, now: now) },
                    command: "rv protect \(off.tool.typed) on")
            },
            broken: broken, found: found(list, besides: offs.map(\.tool.id)).count,
            observing: observing,
            skippedLines: skipped, skippedCount: problems.count, configUnreadable: unreadable, configFile: tilde(file, home: home),
            known: list.tools.count)
    }

    /// Tools found on this Mac that are off, the ones people know best
    /// first. Not the ones the owner turned off themselves.
    static func found(_ list: PackToolList, besides off: [PackID]) -> [PackTool] {
        PackDisplay.commands.compactMap { entry in
            list.tools.first { $0.id.rawValue == entry.pack && $0.isHere && $0.state == .off && off.contains($0.id) == false }
        }
    }

    /// Tools the owner turned off: for a while, or one of the packs that
    /// are on from the start. A page that left them out would read as if
    /// they were never there.
    static func turnedOff(_ list: PackToolList, home: HomeDirectory, now: Date) -> [(tool: PackTool, until: Date?)] {
        let windows = GuardConfig.read(home: home).packsOff(at: now)
        let configured = Set((try? PacksFacade.configuredIDs(home: home)) ?? [])
        return list.tools.compactMap { tool in
            // A pack its team requires stays on whatever the window says.
            guard tool.state != .on else { return nil }
            let until = tool.packIDs.filter(configured.contains).compactMap { windows[$0]?.until }.max()
            if let until { return (tool, until) }
            return tool.state == .off && dayOnePackIDs.contains(tool.id) ? (tool, nil) : nil
        }
    }

    /// `15:40`, or `Wed 09:00` on another day.
    static func time(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = calendar.timeZone
        // Midnight ending today reads as the end of today, not tomorrow.
        if calendar.startOfDay(for: date) == date, date.timeIntervalSince(now) <= 24 * 60 * 60 { return "midnight" }
        format.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "EEE HH:mm"
        return format.string(from: date)
    }

    /// What `target`'s packs stop, what stopped most this week first, then
    /// worst first: only checks that really stop a command on this Mac
    /// (`PackStops`); the ones that run with a way back stand apart.
    static func details(
        home: HomeDirectory, target: ProtectTarget, observing: Bool? = nil, now: Date = Date()
    ) throws -> ProtectDetails {
        let observing = observing ?? ObservingState.current(home: home).isMachineWide
        let on = Set(try PacksFacade.list(home: home).packs.filter(\.enabled).map(\.id))
        let stops = try PackStops.of(documents(home: home, target: target))
        let week = PackWeek.load(home: home, now: now, watching: observing)
        // Files' own examples open with a contrived one: a plain one leads.
        let first = (PackListText.first[target.packID.rawValue] ?? []).enumerated().map { index, command in
            ProtectDetails.Check(
                command: command, harm: "deletes it and everything in it", stopped: index == 0 ? week.count(of: rootDelete) : 0)
        }
        let shown = Set(first.map(\.command))
        let checks = first + stops.compactMap { stop -> ProtectDetails.Check? in
            let command = DisplayedText.field(stop.shown)
            guard shown.contains(command) == false,
                  first.isEmpty || command.hasSuffix(" /") == false || command.hasPrefix("rm ") == false else { return nil }
            let rule = stop.id
            return ProtectDetails.Check(
                command: command,
                harm: DisplayedText.field(stop.guidance.harm ?? plainHarm(stop.rule.reason, command: stop.command)),
                stopped: rule == rootDelete && first.isEmpty == false ? 0 : week.count(of: rule))
        }
        let windows = GuardConfig.read(home: home).packsOff(at: now)
        let state: ProtectDetails.State = if target.packIDs.allSatisfy(on.contains) {
            .on
        } else if let until = target.packIDs.compactMap({ windows[$0]?.until }).max() {
            .offUntil(time(until, now: now))
        } else {
            .off
        }
        return ProtectDetails(
            name: name(target), tool: target.tool, state: state, observing: observing,
            checks: checks.enumerated().sorted { ($1.element.stopped, $0.offset) < ($0.element.stopped, $1.offset) }.map(\.element),
            undoable: target.packIDs.flatMap { PackStops.undoable[$0] ?? [] },
            allowed: ProtectAllow.list(home: home, target: target, now: now),
            allowExample: ProtectAllow.example(target, checks: checks))
    }

    /// The rule Files' plain example (`rm -rf ~/Documents`) stands for.
    private static let rootDelete = RuleID(pack: .coreFilesystem, pattern: "rm-rf-root-home")

    /// What `rv protect` can send rvd to prove a tool is in force, pack by
    /// pack, the lead pack's first. Each pack brings several commands: with
    /// PostgreSQL on, its rule stops `sqlite3 app.db "DROP TABLE users"`
    /// first, and only a later one shows the SQLite pack itself at work. A
    /// pack with none adds none; empty skips the proof step.
    static func packTests(home: HomeDirectory?, target: ProtectTarget) -> [ProtectProof.PackTest] {
        guard let documents = try? documents(home: home, target: target) else { return [] }
        return documents.compactMap { document in
            // The stop the tool is known by comes first: a test `docker
            // volume rm` says more than its first rule's.
            let known = PackDisplay.stops[document.id.rawValue]?.split(separator: ",").first.map(String.init) ?? ""
            let stops = PackStops.of(document).map(\.command)
            let lead = known.isEmpty ? [] : stops.filter { $0.contains(known) }.prefix(1)
            let commands = (lead + stops.filter { lead.contains($0) == false }).prefix(ProtectProof.triesPerPack)
            return commands.isEmpty ? nil : ProtectProof.PackTest(pack: document.id, commands: Array(commands))
        }
    }

    /// `claude`, `codex`; a command run by hand is `you`.
    static func agent(_ host: LedgerHost) -> String {
        switch host {
        case .tty: "you"
        case .hook(let host): host.rawValue
        }
    }

    /// `today`, `yesterday`, `Friday`.
    static func day(_ time: Date, now: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(time, inSameDayAs: now) { return "today" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(time, inSameDayAs: yesterday) {
            return "yesterday"
        }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = calendar.timeZone
        format.dateFormat = "EEEE"
        return format.string(from: time)
    }

    /// A logged command on one line of `width`, safe to show.
    static func oneLine(_ command: String, _ width: Int) -> String {
        let flat = DisplayedText.field(command.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        return flat.count <= width ? flat : String(flat.prefix(max(1, width - 1))) + "…"
    }

    /// The display name `rv protect` uses for `target`.
    static func name(_ target: ProtectTarget) -> String {
        DisplayedText.field(PackDisplay.name(target.packID, fallback: target.name))
    }

    // MARK: Helpers

    private static func documents(home: HomeDirectory?, target: ProtectTarget) throws -> [PackDocument] {
        let all = try PackLibraries.current(home: home).allDocuments(builtIn: PackRegistry.loadAllDocuments())
        return target.packIDs.compactMap { id in all.first { $0.id == id } }
    }

    /// The rule's reason as a short grey note: its first sentence, without
    /// leading words the command already shows (`FLUSHALL permanently
    /// deletes…` beside `redis-cli FLUSHALL` reads `permanently deletes…`),
    /// cut at a word near 46 characters.
    static func plainHarm(_ reason: String, command: String) -> String {
        // A pack's placeholder (`<sensitive-path>`) is no word for a person.
        if reason.contains("<sensitive-path>") { return "deletes files outside this project" }
        let shown = Set(command.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "/" }).map(String.init))
        var words = firstSentence(reason).split(separator: " ").map(String.init)
        while let first = words.first, words.count > 2,
              shown.contains(first.lowercased()) || first.contains("/") || first.uppercased() == first {
            words.removeFirst()
        }
        var out = ""
        for word in words {
            if out.count + word.count + 1 > 46 { return out + "…" }
            out += out.isEmpty ? word : " " + word
        }
        return out
    }

    static func firstSentence(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let end = flat.range(of: ". ") else { return flat.hasSuffix(".") ? String(flat.dropLast()) : flat }
        return String(flat[..<end.lowerBound])
    }

    static func tilde(_ path: String, home: HomeDirectory) -> String {
        path.hasPrefix(home.rawValue + "/") ? "~" + path.dropFirst(home.rawValue.count) : path
    }
}
