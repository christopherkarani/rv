import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation

struct Policy: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "policy",
        abstract: "Show, list, draft, share, check, or roll back compiled typed rules.",
        subcommands: [
            Show.self, List.self, PolicyDraftCommand.self, Validate.self, Export.self, Apply.self,
            PolicyRollbackCommand.self, PolicyCheck.self, PolicyCeilingCommand.self, PolicyStatusCommand.self,
        ],
        defaultSubcommand: Show.self
    )

    struct Show: AsyncParsableCommand, CommandUsage {
        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "List built-in, machine, and repo typed rules."
        )

        static let usage = [
            HelpRow(name: "rv policy show [--base] [--effective]"),
            HelpRow(name: "rv policy show --revision <n> [--repo]"),
        ]

        @OptionGroup
        var format: FormatFlags

        @Flag(name: .customLong("base"), help: "Show per-layer base rules.")
        var base = false

        @Flag(name: .customLong("effective"), help: "Show merged effective rules.")
        var effective = false

        @Option(name: .customLong("revision"), help: "Print one revision's policy.toml from the revision log.")
        var revision: PolicyRevisionNumber?

        @Flag(name: .customLong("repo"), help: "With --revision: read the repo layer's log.")
        var repo = false

        func validate() throws {
            if revision != nil, base || effective {
                throw ValidationError("--revision cannot be combined with --base or --effective")
            }
            if repo, revision == nil {
                throw ValidationError("--repo applies only with --revision")
            }
        }

        func run() async throws {
            let ctx = CommandContext.current(command: "policy show", format: format)
            let home = try ctx.requireHome()
            let workspace = URL(
                fileURLWithPath: CLIProcess.workspacePath(),
                isDirectory: true
            )
            if let revision {
                ctx.writeStdout(try PolicyShowRun.revisionText(
                    ctx, home: home, workspace: workspace, revision: revision.value, repo: repo))
                return
            }
            let showBase = base || effective == false
            let snapshot: PolicyShowSnapshot?
            do {
                snapshot = showBase
                    ? try PolicyShowRun.load(home: home, workspace: workspace)
                    : nil
            } catch {
                try ctx.fail(PolicyFileErrorText.layers(
                    PolicyWorkspace(home: home, workspace: workspace).documentFailures(), command: "policy show"))
            }
            let effectiveRules: [TypedRule]?
            do {
                effectiveRules = effective
                    ? try PolicyShowRun.loadEffective(home: home, workspace: workspace)
                    : nil
            } catch let error as PolicyCeilingError {
                try ctx.fail("rv policy show: refused: \(error.refusal)\n")
            } catch {
                try ctx.fail(PolicyFileErrorText.layers(
                    PolicyWorkspace(home: home, workspace: workspace).documentFailures(), command: "policy show"))
            }
            let exemptions = PolicyShowRun.loadExemptions(home: home, workspace: workspace)
            let text: String
            if ctx.explicitRobot {
                do {
                    switch (snapshot, effectiveRules) {
                    case (let baseSnapshot?, let rules?):
                        text = try PolicyShowRun.robotCombined(
                            baseSnapshot, effective: rules, exemptions: exemptions)
                    case (nil, let rules?):
                        text = try PolicyShowRun.robotEffective(rules)
                    case (let baseSnapshot?, nil):
                        text = try PolicyShowRun.robot(baseSnapshot, exemptions: exemptions)
                    case (nil, nil):
                        // Unreachable (`showBase` covers `!effective`): a
                        // logic error must fail loudly, never emit a
                        // fake-empty success document.
                        try ctx.fail("rv policy show: encode failed\n")
                    }
                } catch {
                    try ctx.fail("rv policy show: encode failed\n")
                }
            } else {
                var sections: [String] = []
                if let snapshot {
                    sections.append(PolicyShowRun.pretty(snapshot, exemptions: exemptions))
                }
                if let effectiveRules {
                    sections.append(PolicyShowRun.prettyEffective(effectiveRules))
                }
                text = sections.joined(separator: "\n\n")
            }
            ctx.writeStdout(text + "\n")
        }
    }

    struct List: AsyncParsableCommand, CommandUsage {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "List policy revisions for one layer, oldest first."
        )

        static let usage = [
            HelpRow(name: "rv policy list [--repo]"),
        ]

        @Flag(name: .customLong("repo"), help: "List the repo layer.")
        var repo = false

        @OptionGroup
        var format: FormatFlags

        func run() async throws {
            let ctx = CommandContext.current(command: "policy list", format: format)
            let home = try ctx.requireHome()
            let workspace = URL(
                fileURLWithPath: CLIProcess.workspacePath(),
                isDirectory: true
            )
            let revisions: [PolicyRevision]
            do {
                revisions = try PolicyListRun.load(home: home, workspace: workspace, repo: repo)
            } catch {
                try ctx.fail("rv policy list: invalid policy file\n")
            }
            let text: String
            if ctx.explicitRobot {
                do {
                    text = try PolicyListRun.robot(revisions)
                } catch {
                    try ctx.fail("rv policy list: encode failed\n")
                }
            } else {
                text = PolicyListRun.pretty(revisions)
            }
            ctx.writeStdout(text + "\n")
        }
    }

    struct Validate: AsyncParsableCommand, CommandUsage {
        static let configuration = CommandConfiguration(
            commandName: "validate",
            abstract: "Validate a policy document."
        )

        static let usage = [
            HelpRow(name: "rv policy validate [<policy.toml>]"),
        ]

        @Argument(help: "Path to policy.toml. Defaults to the machine file.")
        var path: String?

        func run() throws {
            let home = try CommandContext.requireHome(command: "policy validate")
            let target: PolicyValidateRun.Target
            if let path {
                target = .file(URL(fileURLWithPath: path), home)
            } else {
                target = .machine(home)
            }
            let report: PolicyDiffRiskReport
            do {
                report = try PolicyValidateRun.riskReport(target)
            } catch {
                try CommandContext.fail(PolicyValidateRun.failureText(error, target: target, path: path), exitCode: 2)
            }
            let validateWorkspace = URL(
                fileURLWithPath: CLIProcess.workspacePath(),
                isDirectory: true
            )
            for note in PolicyValidateRun.exemptionNotes(target, workspace: validateWorkspace) {
                CommandContext.writeStderr(note + "\n")
            }
            for line in report.findingLines {
                CommandContext.writeStdout(line + "\n")
            }
            if report.hasBlockingFindings {
                try CommandContext.fail(
                    "rv policy validate: blocked by policy risk findings\n",
                    exitCode: 2
                )
            }
        }
    }

    struct Export: AsyncParsableCommand, CommandUsage {
        static let configuration = CommandConfiguration(
            commandName: "export",
            abstract: "Write one origin as policy.toml."
        )

        static let usage = [
            HelpRow(name: "rv policy export [--repo] [--output <path>]"),
        ]

        @Flag(name: .customLong("repo"), help: "Export the repo layer.")
        var repo = false

        @Option(name: .customLong("output"), help: "Write to this path instead of stdout.")
        var output: String?

        func run() async throws {
            let home = try CommandContext.requireHome(command: "policy export")
            let workspace = URL(
                fileURLWithPath: CLIProcess.workspacePath(),
                isDirectory: true
            )
            let session = PolicyWorkspace(home: home, workspace: workspace)
            let document: PolicyDocument
            do {
                document = repo
                    ? try session.loadRepoDocument()
                    : try session.loadMachineDocument()
            } catch {
                try CommandContext.fail(PolicyFileErrorText.layers(session.documentFailures(), command: "policy export"))
            }
            // A rule `rv rule` saved for an hour stays on this machine: a
            // share is permanent, and `policy apply` refuses `expires_at`.
            var shared = document
            shared.rules.removeAll { $0.expiresAt != nil }
            let left = document.rules.count - shared.rules.count
            if left > 0 {
                CommandContext.writeStderr(
                    "rv policy export: left out \(left) rule\(left == 1 ? "" : "s") that end\(left == 1 ? "s" : "") on \(left == 1 ? "its" : "their") own\n"
                        + "  \(CommandVocabulary.Glyph.next.rawValue) To share one, keep it first: rv rule keep <id>\n")
            }
            let text = PolicyDocumentTOML.render(shared)
            if let output {
                try await OwnerConfirmation.require("write the \(repo ? "repo" : "machine") policy to \(output)")
                let url = URL(fileURLWithPath: output)
                do {
                    try text.write(to: url, atomically: true, encoding: .utf8)
                } catch {
                    try CommandContext.fail("rv policy export: write failed\n")
                }
            } else {
                CommandContext.writeStdout(text)
            }
        }
    }

    struct Apply: AsyncParsableCommand, CommandUsage {
        static let configuration = CommandConfiguration(
            commandName: "apply",
            abstract: "Preview or merge a shared policy document."
        )

        static let usage = [
            HelpRow(name: "rv policy apply <policy.toml> [--repo] [--save [--wait [--wait-timeout <seconds>]]]"),
        ]

        @Argument(help: "Path to a policy.toml file.")
        var path: String

        @Flag(name: .customLong("save"), help: "Write the merged layer.")
        var save = false

        @Flag(name: .customLong("repo"), help: "Write the repo layer.")
        var repo = false

        @OptionGroup
        var waitFlags: PolicyWaitFlags

        func validate() throws {
            try waitFlags.check(save: save)
        }

        func run() async throws {
            let home = try CommandContext.requireHome(command: "policy apply")
            let workspace = URL(
                fileURLWithPath: CLIProcess.workspacePath(),
                isDirectory: true
            )
            let incoming: PolicyDocument
            do {
                incoming = try PolicyDocumentRun.load(URL(fileURLWithPath: path))
            } catch {
                try CommandContext.fail(PolicyDocumentRun.failureText(error, path: path))
            }
            let session = PolicyWorkspace(home: home, workspace: workspace)
            let layer: PolicyDocumentLayer = repo ? .repo : .machine
            let existing: PolicyDocument
            do {
                existing = repo
                    ? try session.loadRepoDocument()
                    : try session.loadMachineDocument()
            } catch {
                try CommandContext.fail(PolicyFileErrorText.layers(session.documentFailures(), command: "policy apply"))
            }
            let merged: PolicyDocument
            do {
                merged = try session.mergeIncoming(incoming, layer: layer, save: false, now: Date())
            } catch {
                try CommandContext.fail(PolicyFileErrorText.layers(session.documentFailures(), command: "policy apply"))
            }
            // Share-ask risk, not post-merge outcome: the merge is tighten-only,
            // so diffing the merged result could never flag a relaxation. A
            // share that asks to weaken an existing rule refuses `--save`.
            let risk = PolicyDiffRisk.evaluateShare(existing: existing, incoming: incoming)
            let preview = merged.rules.map { "  \(formatDocumentRule($0))" }.joined(separator: "\n")
            let body = preview.isEmpty ? "  (none)" : preview
            let riskText = risk.previewLines.map { "\($0)\n" }.joined()
            CommandContext.writeStdout("apply\n\(body)\n\(riskText)")
            if save {
                if risk.hasBlockingFindings {
                    try CommandContext.fail("rv policy apply: blocked by policy risk findings\n")
                }
                let authorization = try await OwnerConfirmation.require(
                    "apply policy from \(path) to the \(repo ? "repo" : "machine") layer")
                let saved: PolicyDocument
                do {
                    saved = try await ConfigChangeAudit.$authorization.withValue(authorization) {
                        try session.mergeIncoming(incoming, layer: layer, save: true, now: Date())
                    }
                } catch let unrecorded as ConfigChangeUnrecorded {
                    try ConfigChangeRefusal.fail(command: "policy apply", unrecorded)
                } catch let error as PolicyCeilingError {
                    try CommandContext.fail("rv policy apply: refused: \(error.refusal)\n")
                } catch TypedRuleStoreError.documentTooLarge {
                    try CommandContext.fail("rv policy apply: refused: \(PolicySaveRefusal.tooLarge)\n")
                } catch {
                    try CommandContext.fail("rv policy apply: write failed\n")
                }
                try await PolicyLoadWait.confirm(
                    command: "policy apply", layer: layer, hash: PolicyRevisionIdentity.hash(saved),
                    flags: waitFlags, robot: false)
            }
        }
    }
}

typealias PolicyShowSnapshot = PolicyWorkspace.ShowSnapshot

/// Blessed-union exemption view for `policy show` (T7).
///
/// The enforced set plus the repo-layer literals that requested exemption but
/// were dropped for lack of machine blessing. Base and effective policy are
/// inspected as separate views, borrowed from OpenShell:
/// https://docs.nvidia.com/openshell/latest/how-it-works/policies/manage-policies
struct SecretExemptionsView: Equatable, Sendable, Codable {
    var effective: [String]
    var droppedRepoLiterals: [String]
    var blessPaths: [String]
    var documentLoadFailed: Bool = false

    static let empty = SecretExemptionsView(effective: [], droppedRepoLiterals: [], blessPaths: [])
}

/// Robot document for `policy show`: the three rule origins plus the
/// exemption view. The `secretAllowPaths` key is purely additive; payloads
/// written before it existed still decode (missing key reads as empty).
struct PolicyShowRobotDocument: Equatable, Sendable, Codable {
    var builtin: [TypedRule]
    var machine: [TypedRule]
    var repo: [TypedRule]
    var secretAllowPaths: SecretExemptionsView

    init(
        builtin: [TypedRule],
        machine: [TypedRule],
        repo: [TypedRule],
        secretAllowPaths: SecretExemptionsView
    ) {
        self.builtin = builtin
        self.machine = machine
        self.repo = repo
        self.secretAllowPaths = secretAllowPaths
    }

    private enum CodingKeys: String, CodingKey {
        case builtin
        case machine
        case repo
        case secretAllowPaths
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.builtin = try container.decode([TypedRule].self, forKey: .builtin)
        self.machine = try container.decode([TypedRule].self, forKey: .machine)
        self.repo = try container.decode([TypedRule].self, forKey: .repo)
        self.secretAllowPaths =
            try container.decodeIfPresent(SecretExemptionsView.self, forKey: .secretAllowPaths)
            ?? .empty
    }
}

enum PolicyShowRun {
    static func load(
        home: HomeDirectory,
        workspace: URL,
        builtin: [TypedRule] = []
    ) throws -> PolicyShowSnapshot {
        try PolicyWorkspace(home: home, workspace: workspace).loadLayers(builtin: builtin, now: Date())
    }

    static func loadEffective(
        home: HomeDirectory,
        workspace: URL,
        builtin: [TypedRule] = []
    ) throws -> [TypedRule] {
        try PolicyWorkspace(home: home, workspace: workspace).loadEffectiveRules(builtin: builtin, now: Date())
    }

    /// Read-only exemption view. Missing files are empty; nothing is minted.
    static func loadExemptions(home: HomeDirectory, workspace: URL) -> SecretExemptionsView {
        let detailed = SecretAllowPaths.loadEffectiveDetailed(home: home, workspace: workspace)
        let configFile = RVPolicyPaths.configDirectory(home: home)
            .appendingPathComponent("config.json", isDirectory: false)
        return SecretExemptionsView(
            effective: detailed.effective.literals,
            droppedRepoLiterals: detailed.droppedRepoLiterals,
            blessPaths: SecretAllowPaths.loadBlessPaths(from: configFile),
            documentLoadFailed: detailed.documentLoadFailed
        )
    }

    static func pretty(_ snapshot: PolicyShowSnapshot) -> String {
        pretty(snapshot, exemptions: .empty)
    }

    static func pretty(_ snapshot: PolicyShowSnapshot, exemptions: SecretExemptionsView) -> String {
        [
            prettyExemptions(exemptions),
            prettyOrigin(.builtin, snapshot.builtin),
            prettyOrigin(.machine, snapshot.machine),
            prettyOrigin(.repo, snapshot.repo),
        ].joined(separator: "\n\n")
    }

    static func prettyExemptions(_ view: SecretExemptionsView) -> String {
        func row(_ values: [String]) -> String {
            values.isEmpty ? "(none)" : values.joined(separator: ", ")
        }
        var lines = [
            "secret.allow_paths",
            "  effective: \(row(view.effective))",
            "  dropped: \(row(view.droppedRepoLiterals))",
            "  bless_paths: \(row(view.blessPaths))",
        ]
        if view.documentLoadFailed {
            lines.append("  load: failed (a policy file could not be parsed; its exemptions were not evaluated)")
        }
        return lines.joined(separator: "\n")
    }

    static func prettyEffective(_ rules: [TypedRule]) -> String {
        let body: String
        if rules.isEmpty {
            body = "  (none)"
        } else {
            body = rules.map { "  \(formatRule($0))" }.joined(separator: "\n")
        }
        return "effective\n\(body)"
    }

    static func robot(_ snapshot: PolicyShowSnapshot) throws -> String {
        try robot(snapshot, exemptions: .empty)
    }

    static func robot(
        _ snapshot: PolicyShowSnapshot,
        exemptions: SecretExemptionsView
    ) throws -> String {
        try RobotJSON.encode(
            PolicyShowRobotDocument(
                builtin: snapshot.builtin,
                machine: snapshot.machine,
                repo: snapshot.repo,
                secretAllowPaths: exemptions
            ))
    }

    /// `policy show --revision <n>`: that revision's TOML (or its robot
    /// line) from the verified log. Same refusals as `policy rollback`.
    static func revisionText(
        _ ctx: CommandContext,
        home: HomeDirectory,
        workspace: URL,
        revision: Int,
        repo: Bool
    ) throws -> String {
        let entries: [PolicyRevision]
        do {
            entries = try PolicyListRun.load(home: home, workspace: workspace, repo: repo)
        } catch {
            try ctx.fail(PolicyRollbackRun.failure(error, revision: revision, repo: repo, command: "policy show"))
        }
        guard let entry = entries.first(where: { $0.revision == revision }) else {
            try ctx.fail(
                PolicyRollbackRun.failure(
                    TypedRuleStoreError.unknownRevision, revision: revision, repo: repo, command: "policy show"))
        }
        guard ctx.explicitRobot else {
            return entry.toml.hasSuffix("\n") ? entry.toml : entry.toml + "\n"
        }
        do {
            return try RobotJSON.encode(entry) + "\n"
        } catch {
            try ctx.fail("rv policy show: encode failed\n")
        }
    }

    static func robotEffective(_ rules: [TypedRule]) throws -> String {
        try RobotJSON.encode(PolicyShowEffectiveSnapshot(effective: rules))
    }

    static func robotCombined(
        _ snapshot: PolicyShowSnapshot,
        effective: [TypedRule],
        exemptions: SecretExemptionsView
    ) throws -> String {
        try RobotJSON.encode(
            PolicyShowCombinedSnapshot(
                builtin: snapshot.builtin,
                machine: snapshot.machine,
                repo: snapshot.repo,
                effective: effective,
                secretAllowPaths: exemptions
            ))
    }
}

struct PolicyShowEffectiveSnapshot: Sendable, Equatable, Codable {
    var effective: [TypedRule]
}

struct PolicyShowCombinedSnapshot: Sendable, Equatable, Codable {
    var builtin: [TypedRule]
    var machine: [TypedRule]
    var repo: [TypedRule]
    var effective: [TypedRule]
    var secretAllowPaths: SecretExemptionsView
}

enum PolicyListRun {
    static func load(
        home: HomeDirectory,
        workspace: URL,
        repo: Bool
    ) throws -> [PolicyRevision] {
        try PolicyWorkspace(home: home, workspace: workspace)
            .listRevisions(layer: repo ? .repo : .machine)
    }

    static func pretty(_ revisions: [PolicyRevision]) -> String {
        if revisions.isEmpty {
            return "(none)"
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return revisions.map { entry in
            "r\(entry.revision) \(entry.hash.prefix(12)) rules=\(entry.ruleCount) \(formatter.string(from: entry.recordedAt))"
        }.joined(separator: "\n")
    }

    static func robot(_ revisions: [PolicyRevision]) throws -> String {
        try RobotJSON.encode(revisions)
    }
}

enum PolicyDocumentRun {
    /// No file at the path a command was given.
    struct MissingFile: Error, Equatable {}

    static func load(_ url: URL) throws -> PolicyDocument {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MissingFile()
        }
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw PolicyDocumentError.invalidFile
        }
        return try PolicyDocumentTOML.parseShare(text)
    }

    /// Stderr text for a share file `load` refused: no file, the line and
    /// fix, or (unreadable) the file name and a fix.
    static func failureText(_ error: Error, path: String) -> String {
        if error is MissingFile {
            return PolicyFileErrorText.missing(path)
        }
        if let problem = (error as? PolicyDocumentError)?.problem {
            return PolicyFileErrorText.text(problem, file: path)
        }
        return "  ✕ \(DisplayedText.field(path))  cannot be read as UTF-8 text\n  → check the path and that it is a text file\n"
    }
}

enum PolicyValidateRun {
    enum Target: Equatable, Sendable {
        case machine(HomeDirectory)
        case file(URL, HomeDirectory)
    }

    /// Default (no path) uses the same machine load as `policy show` / evaluate:
    /// `policy.toml` if present, else legacy `typed-rules.json`. An explicit path
    /// is a share file: it must exist and parse as TOML.
    static func validate(_ target: Target) throws {
        let report = try riskReport(target)
        if report.hasBlockingFindings {
            throw PolicyDiffRiskError.blockedByFindings(report)
        }
    }

    /// Parse validation plus the Phase 2 diff-risk report. The machine file is
    /// checked standalone against an empty baseline. An explicit share file is
    /// checked as an adoption candidate against the machine layer (the default
    /// `policy apply` target) with overlay semantics, so a share that asks to
    /// relax a machine rule exits 2; a share bound for the repo layer is still
    /// checked against machine, which is stricter than the effective merge.
    /// Parse failures keep their original errors; risk never masks an
    /// invalid file.
    static func riskReport(_ target: Target) throws -> PolicyDiffRiskReport {
        switch target {
        case .machine(let home):
            let document = try PolicyWorkspace(home: home).loadMachineDocument()
            return PolicyDiffRisk.evaluate(
                oldDocument: PolicyDocument(),
                newDocument: document
            )
        case .file(let url, let home):
            let document = try PolicyDocumentRun.load(url)
            let baseline = try PolicyWorkspace(home: home).loadMachineDocument()
            return PolicyDiffRisk.evaluateShare(existing: baseline, incoming: document)
        }
    }

    /// Stderr text for a validate that could not read its target.
    static func failureText(_ error: Error, target: Target, path: String?) -> String {
        switch target {
        case .file:
            return PolicyDocumentRun.failureText(error, path: path ?? "")
        case .machine(let home):
            return PolicyFileErrorText.layers(
                PolicyWorkspace(home: home).documentFailures(), command: "policy validate")
        }
    }

    /// Dropped-literal visible signal for `policy validate` (T7). Read-only;
    /// notes never change the exit code. The candidate-vs-boundary check is
    /// borrowed from OpenShell:
    /// https://docs.nvidia.com/openshell/latest/how-it-works/policies/prover
    static func exemptionNotes(_ target: Target, workspace: URL?) -> [String] {
        switch target {
        case .machine(let home):
            let detailed = SecretAllowPaths.loadEffectiveDetailed(
                home: home, workspace: workspace)
            var notes = detailed.droppedRepoLiterals.map {
                "rv policy validate: dropped unblessed repo literal '\($0)'"
                    + " (add to secret.bless_paths to allow)"
            }
            if detailed.documentLoadFailed {
                notes.insert(
                    "rv policy validate: a policy file could not be parsed; "
                        + "its secret.allow_paths were not evaluated",
                    at: 0
                )
            }
            return notes
        case .file(let url, _):
            guard FileManager.default.fileExists(atPath: url.path) else {
                return []
            }
            guard let document = try? PolicyDocumentRun.load(url) else {
                return []
            }
            guard document.allowPaths.isEmpty == false else {
                return []
            }
            return [
                "rv policy validate: \(document.allowPaths.count) secret.allow_paths"
                    + " literal(s) take effect at the repo layer only when named"
                    + " in secret.bless_paths",
            ]
        }
    }
}

private func prettyOrigin(_ origin: TypedRuleOrigin, _ rules: [TypedRule]) -> String {
    let body: String
    if rules.isEmpty {
        body = "  (none)"
    } else {
        body = rules.map { "  \(formatRule($0))" }.joined(separator: "\n")
    }
    return "\(origin.rawValue)\n\(body)"
}

private func formatRule(_ rule: TypedRule) -> String {
    "\(DisplayedText.field(rule.id.rawValue)) \(rule.verdict.rawValue) \(predicateText(rule.predicate))"
}

/// Operator text for a policy save refused before anything is written.
enum PolicySaveRefusal {
    static let tooLarge =
        "the policy would be larger than 1 MiB, which rv refuses to load; nothing was written"
}
