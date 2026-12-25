import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import RVTUI
import RVPacks

struct Packs: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "packs",
        abstract: "List, test, and turn packs on or off (everyday: rv protect <tool>).",
        subcommands: [List.self, Enable.self, Disable.self, Info.self, TestPack.self, NewPack.self],
        defaultSubcommand: List.self
    )

    /// `rv packs`: every tool, searchable (`PacksBrowser` at a terminal,
    /// `PacksText` elsewhere). `--verbose`, `--category` and `--enabled`
    /// keep the tree of pack ids.
    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "Every tool rv has a pack for; name one, or a command, to find it."
        )

        @Argument(help: ArgumentHelp(
            "A tool, a kind of tool, or a command you're worried about (aws, database, \"drop table\").", valueName: "search"))
        var words: [String] = []

        @Flag(name: .customLong("enabled"), help: "Only enabled packs.")
        var enabledOnly = false

        @Flag(name: .customLong("all"), help: "List every pack grouped by category, with descriptions.")
        var all = false

        @Flag(name: .customLong("verbose"), help: "Show descriptions and pattern counts.")
        var verbose = false

        @Flag(name: .customLong("expand"), help: "Show all patterns when --verbose. By default truncates to --max-patterns.")
        var expand = false

        @Option(name: .customLong("max-patterns"), help: "Maximum patterns per section when --verbose (default 10).")
        var maxPatterns: Int = 10

        @Option(name: .customLong("category"), help: "Filter to a single category.")
        var category: String?

        @Option(name: .customLong("search"), help: "The same as naming it: rv packs <search>.")
        var search: String?

        @OptionGroup
        var format: FormatFlags

        func run() async throws {
            let ctx = CommandContext.current(command: "packs", format: format)
            let home = try ctx.requireHome()
            let typed = ((search.map { [$0] } ?? []) + words).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // The tree of pack ids: for flags that ask about packs as rv
            // stores them. Everything else is the list of tools.
            let tree = verbose || enabledOnly || category != nil
            if ctx.explicitRobot == false, tree == false {
                try await PacksListRun(ctx: ctx, home: home).run(typed)
                return
            }
            // Always load the full snapshot; filtering is local so JSON and pretty share the same view.
            let full = try PacksFacade.list(home: home, enabledOnly: false)
            if (try? PacksConfigStore.load(home: home)) == nil {
                ctx.writeStderr(
                    "warning: \(PacksConfigStore.configURL(home: home).path) cannot be read; every bundled pack is enforced until you fix or remove it\n")
            } else if let problems = try? PacksFacade.configProblems(home: home), problems.isEmpty == false {
                // The doors skip these lines; say so instead of listing a
                // pack the owner thinks is on as off without a word.
                let file = DisplayedText.field(PacksConfigStore.configURL(home: home).path)
                let lines = ["warning: [packs] has lines rv does not read; rv skips them:"]
                    + problems.flatMap { $0.lines(file: file) }
                ctx.writeStderr(lines.joined(separator: "\n") + "\n")
            }
            for problem in PacksFacade.refusedEnabledCustomPacks(home: home) {
                ctx.writeStderr(CustomPackText.enabledButRefused(problem))
            }
            let filtered = PacksListFilter.apply(
                tree || typed.isEmpty ? full : try PacksListRun.matching(typed, in: full, home: home),
                category: category,
                search: tree && typed.isEmpty == false ? typed : nil,
                enabledOnly: enabledOnly && !all
            )
            let rows = filtered.packs

            if ctx.explicitRobot {
                let payload = packsRobotPayload(
                    rows: rows.map(packsRobotRow),
                    enabledCount: filtered.enabledCount,
                    totalCount: filtered.totalCount
                )
                let text = try RobotDocument.packsList(payload).render()
                ctx.writeStdout(text + "\n")
                return
            }

            if rows.isEmpty && filtered.refusedCustomPacks.isEmpty {
                let hint: String
                if category != nil || typed.isEmpty == false {
                    hint = "No packs match. `rv packs` lists every tool.\n"
                } else if enabledOnly {
                    hint = "No packs enabled. Try `rv packs` to see available packs.\n"
                } else {
                    hint = "No packs found.\n"
                }
                ctx.writeStdout(hint)
                return
            }

            // Bare `rv packs` shows what is on (each category's enabled packs,
            // then a count of the rest), not the ~250-line catalog. --all,
            // --verbose, --category and --search show the full tree.
            let collapsedView = !all && !verbose && category == nil && typed.isEmpty
            let verboseFlag = verbose
            let expandFlag = expand
            let maxPat = max(1, maxPatterns)

            let groupedRows = rows.map { row in
                GroupedPackRow(
                    id: row.id,
                    name: row.name,
                    category: row.category,
                    description: row.description,
                    isEnabled: row.enabled,
                    safePatternCount: row.safePatternCount,
                    destructivePatternCount: row.destructivePatternCount,
                    safePatterns: verboseFlag ? row.safePatterns : [],
                    destructivePatterns: verboseFlag ? row.destructivePatterns : [],
                    isCustom: row.isCustom
                )
            }
            let model = groupedPacksViewModel(
                rows: groupedRows,
                enabledCount: filtered.enabledCount,
                totalCount: filtered.totalCount,
                refused: filtered.refusedCustomPacks.map(CustomPackText.refusedRow)
            )

            let text = PacksListFormat.prettyGrouped(model, appearance: ctx.appearance, verbose: verboseFlag, expand: expandFlag, maxPatterns: maxPat, collapsed: collapsedView)
            ctx.writeStdout(text)
            if collapsedView {
                ctx.writeStdout(
                    "\n\(filtered.enabledCount) of \(filtered.totalCount) packs on. "
                        + "See every pack: rv packs\n")
            }
        }
    }

    struct Enable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "enable",
            abstract: "Enable pack, category, or preset IDs.",
            aliases: ["on"]
        )

        @Argument(help: "Pack, category, or preset IDs.")
        var ids: [String]

        func run() async throws {
            try await mutate(ids: ids, enabling: true)
        }
    }

    struct Disable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "disable",
            abstract: "Disable pack, category, or preset IDs (asks the owner).",
            aliases: ["off"]
        )

        @Argument(help: "Pack, category, or preset IDs.")
        var ids: [String]

        @Flag(name: .customLong("propose"), help: "Send it to the owner as a proposal instead of asking now.")
        var propose = false

        func run() async throws {
            try await mutate(ids: ids, enabling: false, propose: propose)
        }
    }

    struct Info: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "info",
            abstract: "Show one pack."
        )

        @OptionGroup
        var format: FormatFlags

        @Argument(help: "Pack ID.")
        var id: String

        func run() async throws {
            let ctx = CommandContext.current(command: "packs", format: format)
            let home = try ctx.requireHome()
            let row: PacksListRow
            do {
                guard let packID = PackID(validating: id) else {
                    try ctx.fail("unknown pack id: \(DisplayedText.field(id))\n")
                }
                row = try PacksFacade.info(home: home, id: packID)
            } catch PacksCommandError.packNotFound(let packID) {
                try ctx.fail("unknown pack id: \(DisplayedText.field(packID.rawValue)) (rv packs lists every pack)\n")
            }
            if ctx.explicitRobot {
                let text = try RobotDocument.packsInfo(packsRobotRow(row)).render()
                ctx.writeStdout(text + "\n")
                return
            }
            let lines = [
                "id: \(row.id.rawValue)",
                "name: \(row.name)",
                "category: \(row.category)",
                "enabled: \(row.enabled)\(row.requiredByOrganization ? " (required by organization policy)" : "")",
                "safe_patterns: \(row.safePatternCount)",
                "destructive_patterns: \(row.destructivePatternCount)",
            ]
            ctx.writeStdout(lines.joined(separator: "\n") + "\n")
        }
    }
}

extension Packs {
    /// `rv packs test <pack>`: runs every example of the pack's rules and
    /// shows which pass. Reads the bundle only; changes nothing.
    struct TestPack: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "test",
            abstract: "Run a pack's examples and show which rules pass."
        )

        @OptionGroup
        var format: FormatFlags

        @Argument(help: "Pack ID, or a pack file to try before you install it (./acme_deploy.json).")
        var id: String

        func run() async throws {
            let ctx = CommandContext.current(command: "packs", format: format)
            if CustomPacksFacade.isPath(id) {
                try testFile(ctx: ctx)
                return
            }
            let probe: PackProbe
            do {
                probe = try PackProbe.current(home: ctx.home)
            } catch {
                try ctx.failError("the bundled packs cannot be read. Run rv doctor.")
            }
            if let refused = CustomPacksFacade.refusal(for: id, home: ctx.home) {
                try emitRefused(refused, ctx: ctx)
                return
            }
            guard let packID = PackID(validating: id), let runs = probe.runExamples(of: packID) else {
                let ids = probe.packIDs.map(\.rawValue)
                var text = "No pack is named \(DisplayedText.field(id))."
                if let near = PacksConfigStore.nearestSelection(to: id, in: ids) { text += " Did you mean \(near)?" }
                try ctx.failError(text, label: "Every pack:", commands: ["rv packs"])
            }
            let enabled = ctx.home.map { EvaluationWorld.walkedPackIDs(home: $0).ids } ?? dayOnePackIDs
            let turnOn = enabled.contains(packID) ? nil : ProtectTurnOn.command(packID, home: ctx.home)
            try emit(packID: packID, runs: runs, turnOn: turnOn, ctx: ctx)
        }

        /// `rv packs test ./acme_deploy.json`: the same checks rv makes when
        /// it loads the packs folder, then the examples, with the pack on
        /// beside the day-one packs. Installs nothing: the last line is the
        /// copy the owner makes (an agent cannot write rv's config).
        private func testFile(ctx: CommandContext) throws {
            let trial: Result<CustomPacksFacade.FileTrial, CustomPackProblem>
            do {
                trial = try CustomPacksFacade.tryFile(path: id, home: ctx.home)
            } catch {
                try ctx.failError("the bundled packs cannot be read. Run rv doctor.")
            }
            switch trial {
            case .failure(let problem):
                try emitRefused(problem, ctx: ctx)
            case .success(let trial):
                let on = ctx.home.map { EvaluationWorld.walkedPackIDs(home: $0).ids.contains(trial.packID) } ?? false
                let next = trial.installed
                    ? (on ? nil : ProtectTurnOn.command(trial.packID, home: ctx.home))
                    : CustomPackText.install(path: id, packID: trial.packID)
                try emit(packID: trial.packID, runs: trial.runs, turnOn: next, ctx: ctx)
            }
        }

        private func emitRefused(_ problem: CustomPackProblem, ctx: CommandContext) throws {
            if ctx.explicitRobot {
                try ctx.emit(stdout: PackTestReport.refusedJSON(problem) + "\n", exitCode: 1)
            }
            try ctx.emit(stdout: CustomPackText.refusedTest(problem), exitCode: 1)
        }

        private func emit(packID: PackID, runs: [RuleExampleRun], turnOn: String?, ctx: CommandContext) throws {
            let model = PackTestReport.model(packID: packID, runs: runs, turnOn: turnOn)
            let exitCode: Int32 = model.passed ? 0 : 1
            if ctx.explicitRobot {
                try ctx.emit(stdout: PackTestReport.json(packID: packID, runs: runs) + "\n", exitCode: exitCode)
            }
            let palette: Palette
            switch ctx.appearance {
            case .robot: palette = colorOffPalette
            case .pretty(let value): palette = value
            }
            try ctx.emit(stdout: PrettyWriter.join(PackTestRenderer().render(model, palette: palette)), exitCode: exitCode)
        }
    }
}

/// `rv packs test` results to the view model and `--json`.
enum PackTestReport {
    static func model(packID: PackID, runs: [RuleExampleRun], enabled: Bool) -> PackTestViewModel {
        model(packID: packID, runs: runs, turnOn: enabled ? nil : ProtectTurnOn.command(packID))
    }

    static func model(packID: PackID, runs: [RuleExampleRun], turnOn: String?) -> PackTestViewModel {
        PackTestViewModel(
            packID: packID,
            rules: runs.map { run in
                PackTestViewModel.Rule(
                    name: run.ruleID.pattern,
                    stops: run.stops,
                    allows: run.allows,
                    failures: run.failures.map { "\($0.label.rawValue): \(DisplayedText.field($0.command)) \($0.got)" }
                )
            },
            turnOn: turnOn
        )
    }

    /// A custom pack rv did not load: `passed` false, no rules, the reason.
    static func refusedJSON(_ problem: CustomPackProblem) throws -> String {
        let object: [String: Any] = [
            "schema": "rv.packs.test.v1",
            "pack_id": CustomPackText.label(problem),
            "passed": false,
            "loaded": false,
            "why": problem.why,
            "rules": [Any](),
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    /// `{"schema":"rv.packs.test.v1","pack_id":…,"passed":…,"rules":[…]}`
    static func json(packID: PackID, runs: [RuleExampleRun]) throws -> String {
        let rules: [[String: Any]] = runs.map { run in
            [
                "rule_id": run.ruleID.rawValue,
                "stops": run.stops,
                "allows": run.allows,
                "passed": run.passed,
                "failures": run.failures.map { ["label": $0.label.rawValue, "command": $0.command, "got": $0.got] },
            ]
        }
        let object: [String: Any] = [
            "schema": "rv.packs.test.v1",
            "pack_id": packID.rawValue,
            "passed": runs.allSatisfy(\.passed),
            "rules": rules,
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }
}

enum PacksListFilter {
    static func apply(
        _ snapshot: PacksListSnapshot,
        category: String?,
        search: String?,
        enabledOnly: Bool
    ) -> PacksListSnapshot {
        var rows = snapshot.packs

        if let category = category?.trimmingCharacters(in: .whitespacesAndNewlines), !category.isEmpty {
            rows = rows.filter { $0.category == category }
        }
        if let search = search?.trimmingCharacters(in: .whitespacesAndNewlines), !search.isEmpty {
            let needle = search.lowercased()
            rows = rows.filter {
                $0.id.rawValue.lowercased().contains(needle)
                    || $0.name.lowercased().contains(needle)
                    || $0.category.lowercased().contains(needle)
                    || $0.description.lowercased().contains(needle)
            }
        }
        if enabledOnly {
            rows = rows.filter(\.enabled)
        }

        var refused = snapshot.refusedCustomPacks
        if let category = category?.trimmingCharacters(in: .whitespacesAndNewlines), !category.isEmpty,
           category != CustomPacksFacade.category {
            refused = []
        }
        if let search = search?.trimmingCharacters(in: .whitespacesAndNewlines), !search.isEmpty {
            let needle = search.lowercased()
            refused = refused.filter {
                CustomPackText.label($0).lowercased().contains(needle) || CustomPacksFacade.category.contains(needle)
            }
        }
        return PacksListSnapshot(
            packs: rows,
            enabledCount: snapshot.enabledCount,
            totalCount: snapshot.totalCount,
            refusedCustomPacks: refused
        )
    }
}

private func mutate(ids: [String], enabling: Bool, propose: Bool = false) async throws {
    // Check every name and the config before asking the owner anything:
    // a typo fails in a second, not after Touch ID.
    try preflightPackMutation(ids: ids, enabling: enabling)
    // G6: adding protection asks nobody (an agent may add it); only turning
    // packs off needs the owner. The enable path refuses any change that
    // would leave a pack off (`PacksFacade.enableTightening`).
    guard enabling == false else {
        try applyPackMutation(ids: ids, enabling: true, by: .notAsked)
        return
    }
    guard let approval = try await packsOffApproval(
        "disable packs \(ids.joined(separator: ", "))",
        sheet: ids.count == 1 ? "turn off the \(ids[0]) protection" : "turn off \(ids.count) protections",
        packs: ids, command: "packs disable", propose: propose)
    else {
        return
    }
    try applyPackMutation(ids: ids, enabling: false, by: .owner(approval))
}

/// The one owner gate for turning packs off, from `rv packs disable/off`
/// and `rv protect <tool> off`. Returns the owner's approval, or nil
/// when the change was filed for the owner instead and nothing may be
/// changed now (F2's proposal route). A refusal exits 77.
///
/// Only the owner at a real terminal is asked directly. Anything else
/// (an agent, a script, `--propose`) files one proposal with rvd that
/// names every pack by exact id. rvd applies it only after its own owner
/// check; nothing changes
/// here and no prompt is raised.
func packsOffApproval(
    _ summary: String, sheet: String? = nil, packs: [String], command: String, propose: Bool = false
) async throws -> OwnerApproval? {
    if propose == false, LoosenRoute.isOwnerTerminal() {
        return try await OwnerConfirmation.require(summary, sheet: sheet)
    }
    // A category or preset is expanded now and filed as one proposal that
    // names every pack in it by exact id: the owner approves exactly those
    // packs, all of them or none.
    let ids: [PackID]
    do {
        ids = try PacksFacade.packIDs(named: packs, home: CommandContext.requireHome(command: command))
    } catch PacksCommandError.unknownID(let token) {
        try CommandContext.fail("unknown pack id: \(DisplayedText.field(token.rawValue))\n")
    } catch {
        try CommandContext.failError("the bundled packs cannot be read", label: "See why:", commands: ["rv doctor"])
    }
    guard ids.isEmpty == false else { return nil }
    let change: PolicyLoosen = ids.count == 1
        ? .packOff(pack: ids[0].rawValue)
        : .packsOff(packs: ids.map(\.rawValue))
    _ = try await LoosenRoute.propose(change)
    return nil
}

/// Fails, with the fix, on what `applyPackMutation` would refuse anyway:
/// a name that is no pack, category or preset, or a `[packs]` section rv
/// does not read as written. Asks nobody and writes nothing.
func preflightPackMutation(ids: [String], enabling: Bool = true) throws {
    guard !ids.isEmpty else {
        throw ValidationError("missing pack id")
    }
    let home = try CommandContext.requireHome(command: "packs")
    do {
        try PacksFacade.preflight(home: home, ids: ids, enabling: enabling)
    } catch let error as PacksCommandError {
        try failPackMutation(error, home: home)
    }
}

/// One stderr block per refusal, then exit 1.
func failPackMutation(_ error: PacksCommandError, home: HomeDirectory) throws -> Never {
    switch error {
    case .unknownSelection(let name, let suggestion):
        var text = "No pack, category or preset is named \(DisplayedText.field(name))."
        if let suggestion { text += " Did you mean \(suggestion)?" }
        try CommandContext.failError(text, label: "Every pack:", commands: ["rv packs"])
    case .configInvalid(let problems):
        let file = DisplayedText.field(PacksConfigStore.configURL(home: home).path)
        let lines = ["\(CommandVocabulary.Glyph.stopped.rawValue) [packs] has lines rv does not read, so nothing was changed:"]
            + problems.flatMap { $0.lines(file: file) }
        try CommandContext.fail(lines.joined(separator: "\n") + "\n")
    case .unknownID(let token):
        try CommandContext.fail("unknown pack id: \(DisplayedText.field(token.rawValue))\n")
    case .criticalPatternUncompilable(let rule):
        try CommandContext.fail("critical pattern uncompilable: \(rule.rawValue)\n")
    case .configUnreadable:
        try CommandContext.fail(
            "\(PacksConfigStore.configURL(home: home).path) cannot be read; every bundled pack is enforced until you fix or remove it\n")
    case .wouldLoosen:
        try CommandContext.failError("that change would turn a pack off, which needs the owner; nothing changed.")
    case .customPackRefused(let problem):
        try CommandContext.fail(CustomPackText.refusedChange(problem))
    case .packNotFound(let id):
        try CommandContext.fail("unknown pack id: \(DisplayedText.field(id.rawValue))\n")
    case .configUnwritable:
        try CommandContext.failError("\(PacksConfigStore.configURL(home: home).path) could not be written; nothing changed.")
    }
}

/// Pack enable/disable. Disabling needs the owner's word.
func applyPackMutation(ids: [String], enabling: Bool, by authority: borrowing ChangeAuthority) throws {
    guard !ids.isEmpty else {
        throw ValidationError("missing pack id")
    }
    let home = try CommandContext.requireHome(command: "packs")
    let result: PacksMutationResult
    do {
        result = enabling
            ? try PacksFacade.enableTightening(home: home, ids: ids)
            : try PacksFacade.disable(home: home, ids: ids, by: authority)
    } catch let error as PacksCommandError {
        try failPackMutation(error, home: home)
    } catch let unrecorded as ConfigChangeUnrecorded {
        try ConfigChangeRefusal.fail(command: "packs", unrecorded)
    } catch {
        try failPackMutation(.configUnwritable, home: home)
    }
    let verb = enabling ? "enabled" : "disabled"
    let changed = result.changed.isEmpty ? "none" : result.changed.map(\.rawValue).joined(separator: ", ")
    let line =
        "\(verb): \(changed) (\(result.enabledCount)/\(result.totalCount) enabled)\n"
    CommandContext.writeStdout(line)
    if enabling == false {
        let required = Set(ManagedGate.requiredPacks(home: home).map(\.rawValue))
        let stillOn = ids.filter { required.contains($0) }
        if stillOn.isEmpty == false {
            CommandContext.writeStdout(
                "note: \(stillOn.joined(separator: ", ")) stays enforced: required by organization policy\n")
        }
    }
}

enum PacksListFormat {
    static func pretty(_ model: PacksViewModel, appearance: CLIAppearance) -> String {
        let palette: Palette
        switch appearance {
        case .robot:
            palette = colorOffPalette
        case .pretty(let value):
            palette = value
        }
        return PrettyWriter.join(PacksRenderer().render(model, palette: palette))
    }

    static func prettyGrouped(
        _ model: PacksGroupedViewModel,
        appearance: CLIAppearance,
        verbose: Bool,
        expand: Bool = false,
        maxPatterns: Int = 10,
        collapsed: Bool = false
    ) -> String {
        let palette: Palette
        switch appearance {
        case .robot:
            palette = colorOffPalette
        case .pretty(let value):
            palette = value
        }
        return PrettyWriter.join(
            PacksRenderer().render(
                PacksGroupedFrame(
                    model: model,
                    verbose: verbose,
                    expand: expand,
                    maxPatterns: maxPatterns,
                    collapsed: collapsed
                ),
                palette: palette
            )
        )
    }
}

private func packsRobotRow(_ row: PacksListRow) -> PacksRobotRow {
    PacksRobotRow(
        id: row.id,
        name: row.name,
        category: row.category,
        description: row.description,
        isEnabled: row.enabled,
        safePatternCount: row.safePatternCount,
        destructivePatternCount: row.destructivePatternCount
    )
}
