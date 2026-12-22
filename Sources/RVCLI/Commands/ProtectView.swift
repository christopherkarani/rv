import Foundation
import RVDomain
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
        home: HomeDirectory, now: Date = Date(), observing: Bool = false, onPath: (String) -> Bool
    ) throws -> ProtectOverview {
        let snapshot = try PacksFacade.list(home: home)
        let list = try PackToolList.load(home: home, onPath: onPath)
        func tool(_ tool: PackTool) -> ProtectOverview.Tool {
            var part: String?
            if case .part(let on, let total) = tool.state { part = "\(on) of \(total) packs on" }
            return ProtectOverview.Tool(
                name: DisplayedText.field(tool.name),
                stops: PackDisplay.stops[tool.id.rawValue] ?? DisplayedText.field(tool.line),
                checks: tool.stops.count, requiredByTeam: tool.isRequiredByTeam, part: part)
        }
        let on = list.tools.filter { $0.state != .off }
        let start = dayOnePackIDs.compactMap { id in on.first { $0.id == id } }.map(tool)
        let added = on.filter { dayOnePackIDs.contains($0.id) == false }.map(tool)

        let rules = ((try? PolicyWorkspace(home: home).loadMachineDocument().rules) ?? [])
            .filter { $0.verdict != .allow && $0.isLive(at: now) }
            .map { rule in
                ProtectOverview.Rule(
                    words: DisplayedText.field(rule.english ?? RuleExamples.covers(rule.predicate)),
                    minutesLeft: rule.expiresAt.map { max(1, Int(($0.timeIntervalSince(now) / 60).rounded(.up))) })
            }

        let broken = snapshot.refusedCustomPacks.map { problem in
            ProtectOverview.Broken(
                name: DisplayedText.field(problem.label.hasPrefix("custom.") ? String(problem.label.dropFirst(7)) : problem.label),
                why: DisplayedText.field(problem.why),
                command: "rv packs test \(DisplayedText.field(problem.label))")
        }

        // In `PackDisplay.commands`' order: the tools people know best first.
        let found = PackDisplay.commands
            .compactMap { entry in list.tools.first { $0.id.rawValue == entry.pack && $0.isHere && $0.state == .off } }
            .prefix(6)

        let file = PacksConfigStore.configURL(home: home).path
        // A config rv can't read is said, never read as "nothing skipped"
        // (every bundled pack is enforced then: PacksConfigStore fails closed).
        let unreadable = (try? PacksConfigStore.load(home: home)) == nil
        let problems = unreadable ? [] : ((try? PacksFacade.configProblems(home: home)) ?? [])
        let skipped = problems.flatMap { $0.lines(file: DisplayedText.field(file)) }
        return ProtectOverview(
            fromTheStart: start, added: added, rules: rules, broken: broken, notYet: found.map { DisplayedText.field($0.name) }, notYetCommand: found.first?.typed,
            observing: observing,
            skippedLines: skipped, skippedCount: problems.count, configUnreadable: unreadable, configFile: tilde(file, home: home), known: list.tools.count)
    }

    /// What `target`'s packs stop, worst first: only checks that really
    /// stop a command on this Mac (`PackStops`), never ones that only log.
    static func details(home: HomeDirectory, target: ProtectTarget) throws -> ProtectDetails {
        let on = Set(try PacksFacade.list(home: home).packs.filter(\.enabled).map(\.id))
        let stops = try PackStops.of(documents(home: home, target: target))
        // Files' own examples open with a contrived one: a plain one leads.
        let first = (PackListText.first[target.packID.rawValue] ?? []).map { command in
            ProtectDetails.Check(command: command, harm: "deletes it and everything in it")
        }
        let checks = stops.map { stop in
            ProtectDetails.Check(
                command: DisplayedText.field(stop.shown),
                harm: DisplayedText.field(stop.guidance.harm ?? plainHarm(stop.rule.reason, command: stop.command)))
        }
        return ProtectDetails(
            name: name(target), tool: target.tool, on: target.packIDs.allSatisfy(on.contains),
            checks: first.filter { lead in checks.contains { $0.command == lead.command } == false } + checks)
    }

    /// What `rv protect` can send rvd to prove a tool is in force, pack by
    /// pack, the lead pack's first. Each pack brings several commands: with
    /// PostgreSQL on, its rule stops `sqlite3 app.db "DROP TABLE users"`
    /// first, and only a later one shows the SQLite pack itself at work. A
    /// pack with none adds none; empty skips the proof step.
    static func packTests(home: HomeDirectory?, target: ProtectTarget) -> [ProtectProof.PackTest] {
        guard let documents = try? documents(home: home, target: target) else { return [] }
        return documents.compactMap { document in
            let commands = PackStops.of(document).prefix(ProtectProof.triesPerPack).map(\.command)
            return commands.isEmpty ? nil : ProtectProof.PackTest(pack: document.id, commands: commands)
        }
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
