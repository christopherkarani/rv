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
        home: HomeDirectory, now: Date = Date(), onPath: (String) -> Bool
    ) throws -> ProtectOverview {
        let snapshot = try PacksFacade.list(home: home)
        let tools = try? ProtectTools.current(home: home)
        let rows = snapshot.packs
        func tool(_ row: PacksListRow) -> ProtectOverview.Tool {
            ProtectOverview.Tool(
                name: DisplayedText.field(PackDisplay.name(row.id, fallback: row.name)),
                stops: PackDisplay.stopsLine(row.id, description: row.description).map(DisplayedText.field),
                checks: checks(row.destructivePatterns),
                requiredByTeam: row.requiredByOrganization)
        }
        let on = rows.filter(\.enabled)
        let start = dayOnePackIDs.compactMap { id in on.first { $0.id == id } }.map(tool)
        let added = on.filter { dayOnePackIDs.contains($0.id) == false }
            .map(tool).sorted { $0.name.lowercased() < $1.name.lowercased() }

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

        let offIDs = Set(rows.filter { $0.enabled == false }.map(\.id.rawValue))
        let found = PackDisplay.commands
            .filter { offIDs.contains($0.pack) && $0.commands.contains(where: onPath) }
            .prefix(6)
        let notYet = found.compactMap { entry in
            rows.first { $0.id.rawValue == entry.pack }.map { PackDisplay.name($0.id, fallback: $0.name) }
        }
        let next = found.first.flatMap { entry -> String? in
            guard let id = PackID(rawValue: entry.pack) else { return nil }
            // The name people say (`terraform`) over the shortest (`tofu`).
            let said = PackDisplay.name(id, fallback: rows.first { $0.id == id }?.name ?? "").lowercased()
            if let tools, case .found(let target) = tools.resolve(said), target.packID == id { return said }
            return tools?.target(id)?.tool
        }

        let file = PacksConfigStore.configURL(home: home).path
        // A config rv can't read is said, never read as "nothing skipped"
        // (every bundled pack is enforced then: PacksConfigStore fails closed).
        let unreadable = (try? PacksConfigStore.load(home: home)) == nil
        let problems = unreadable ? [] : ((try? PacksFacade.configProblems(home: home)) ?? [])
        let skipped = problems.flatMap { $0.lines(file: DisplayedText.field(file)) }
        return ProtectOverview(
            fromTheStart: start, added: added, rules: rules, broken: broken, notYet: notYet, notYetCommand: next,
            observing: GuardConfig.read(home: home).machineMode == .observe,
            skippedLines: skipped, skippedCount: problems.count, configUnreadable: unreadable, configFile: tilde(file, home: home), known: snapshot.totalCount)
    }

    /// `rv protect --all`.
    static func catalog(home: HomeDirectory) throws -> ProtectCatalog {
        let snapshot = try PacksFacade.list(home: home)
        var groups: [String: [ProtectCatalog.Entry]] = [:]
        var order = PackDisplay.kinds.map(\.name)
        let ranked = snapshot.packs.sorted { lhs, rhs in
            let left = dayOnePackIDs.firstIndex(of: lhs.id) ?? Int.max
            let right = dayOnePackIDs.firstIndex(of: rhs.id) ?? Int.max
            if left != right { return left < right }
            return PackDisplay.name(lhs.id, fallback: lhs.name).lowercased()
                < PackDisplay.name(rhs.id, fallback: rhs.name).lowercased()
        }
        for row in ranked {
            let kind = row.isCustom ? "Yours" : PackDisplay.kind(of: row.category) ?? "Other"
            if order.contains(kind) == false { order.append(kind) }
            groups[kind, default: []].append(ProtectCatalog.Entry(
                name: DisplayedText.field(PackDisplay.name(row.id, fallback: row.name)), on: row.enabled))
        }
        return ProtectCatalog(kinds: order.compactMap { name in
            groups[name].map { ProtectCatalog.Kind(name: name, tools: $0) }
        })
    }

    /// What `target`'s pack stops, worst first.
    static func details(home: HomeDirectory, target: ProtectTarget) throws -> ProtectDetails {
        let on = try PacksFacade.list(home: home).packs.first { $0.id == target.packID }?.enabled ?? false
        let document = try documents(home: home).first { $0.id == target.packID }
        let checks = (document.map(ranked) ?? []).map { rule, guidance in
            ProtectDetails.Check(
                command: DisplayedText.field(guidance?.examples.stop.first ?? rule.name),
                harm: DisplayedText.field(guidance?.harm ?? plainHarm(rule.reason, command: guidance?.examples.stop.first ?? "")))
        }
        return ProtectDetails(
            name: DisplayedText.field(PackDisplay.name(target.packID, fallback: target.name)),
            tool: target.tool, on: on, checks: checks)
    }

    /// The command `rv protect` sends rvd to prove a pack is in force: the
    /// first stop example of its worst rule that stops by default. Nil
    /// when the pack has none (the proof step is then skipped).
    static func testCommand(home: HomeDirectory?, packID: PackID) -> String? {
        guard let document = try? documents(home: home).first(where: { $0.id == packID }) else { return nil }
        return ranked(document).first { rule, guidance in
            rule.severity.blocksByDefault && guidance?.examples.stop.isEmpty == false
        }?.1?.examples.stop.first
    }

    /// The display name `rv protect` uses for `target`.
    static func name(_ target: ProtectTarget) -> String {
        DisplayedText.field(PackDisplay.name(target.packID, fallback: target.name))
    }

    // MARK: Helpers

    private static func documents(home: HomeDirectory?) throws -> [PackDocument] {
        try PackLibraries.current(home: home).allDocuments(builtIn: PackRegistry.loadAllDocuments())
    }

    /// Rules a command can reach, critical first, then high, then the
    /// rest, keeping the pack's own order within each.
    private static func ranked(_ document: PackDocument) -> [(DestructiveRule, RuleGuidance?)] {
        let guidance = Dictionary(document.guidance.map { ($0.ruleID.pattern, $0) }, uniquingKeysWith: { first, _ in first })
        let rank: [Severity: Int] = [.critical: 0, .high: 1, .medium: 2, .low: 3]
        return document.destructive.enumerated()
            .filter { $0.element.pattern != "(?!)" }
            .sorted { (rank[$0.element.severity] ?? 4, $0.offset) < (rank[$1.element.severity] ?? 4, $1.offset) }
            .map { ($0.element, guidance[$0.element.name]) }
    }

    private static func checks(_ rules: [DestructiveRule]) -> Int {
        rules.filter { $0.pattern != "(?!)" }.count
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

    private static func tilde(_ path: String, home: HomeDirectory) -> String {
        path.hasPrefix(home.rawValue + "/") ? "~" + path.dropFirst(home.rawValue.count) : path
    }
}
