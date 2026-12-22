import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation

/// `rv policy check --ceiling`: read-only containment of the policy layers
/// (or one shared file) in the owner's ceiling, with a concrete witness for
/// each layer that exceeds it. Exit 0 within, 1 exceeds or indeterminate,
/// 2 for usage or an invalid ceiling or policy file.
struct PolicyCheck: AsyncParsableCommand, CommandUsage {
    static let exceedsExitCode: Int32 = 1
    static let invalidExitCode: Int32 = 2

    static let configuration = CommandConfiguration(
        commandName: "check",
        abstract: "Check policy layers against the policy ceiling (read-only)."
    )

    static let usage = [
        HelpRow(name: "rv policy check --ceiling [<policy.toml>]"),
    ]

    @Flag(name: .customLong("ceiling"), help: "Check containment in ceiling.toml.")
    var ceiling = false

    @Argument(help: "A policy.toml to check instead of the machine and repo layers.")
    var path: String?

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "policy check", format: format)
        guard ceiling else {
            try ctx.failError("pass --ceiling", exitCode: ExitStatus.usage.rawValue)
        }
        let home = try ctx.requireHome()
        let workspace = URL(fileURLWithPath: CLIProcess.workspacePath(), isDirectory: true)
        let report: PolicyCeilingReport
        do {
            report = try PolicyCeilingRun.check(
                home: home, workspace: workspace, file: path.map { URL(fileURLWithPath: $0) })
        } catch PolicyCeilingError.invalidFile {
            try ctx.failError("the policy ceiling (ceiling.toml) is invalid", exitCode: Self.invalidExitCode)
        } catch {
            let text = path.map { PolicyDocumentRun.failureText(error, path: $0) }
                ?? PolicyFileErrorText.layers(
                    PolicyWorkspace(home: home, workspace: workspace).documentFailures())
            try ctx.fail(text, exitCode: Self.invalidExitCode)
        }
        if ctx.explicitRobot {
            do {
                ctx.writeStdout(try RobotJSON.encode(report) + "\n")
            } catch {
                try ctx.failError("encode failed")
            }
        } else {
            ctx.writeStdout(report.pretty + "\n")
        }
        if report.withinCeiling == false {
            throw ExitCode(Self.exceedsExitCode)
        }
    }
}

/// `rv policy ceiling`: show or replace the owner's never-exceed bound.
struct PolicyCeilingCommand: AsyncParsableCommand, CommandUsage {
    static let configuration = CommandConfiguration(
        commandName: "ceiling",
        abstract: "Show or set the policy ceiling.",
        subcommands: [Show.self, SetCeiling.self],
        defaultSubcommand: Show.self
    )

    static let usage = [
        HelpRow(name: "rv policy ceiling [show | set <ceiling.toml>]"),
    ]

    struct Show: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "Print ceiling.toml."
        )

        func run() async throws {
            let home = try CommandContext.requireHome(command: "policy ceiling show")
            do {
                let ceiling = try PolicyWorkspace(home: home).loadCeiling()
                CommandContext.writeStdout(ceiling.map(PolicyCeilingTOML.render) ?? "(none)\n")
            } catch {
                try CommandContext.failError("the policy ceiling (ceiling.toml) is invalid", exitCode: 2)
            }
        }
    }

    struct SetCeiling: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Replace ceiling.toml (asks for owner authentication)."
        )

        @Argument(help: "Path to a ceiling.toml file.")
        var path: String

        func run() async throws {
            let home = try CommandContext.requireHome(command: "policy ceiling set")
            let workspace = URL(fileURLWithPath: CLIProcess.workspacePath(), isDirectory: true)
            let outcome: PolicyCeilingRun.SetOutcome
            do {
                outcome = try await PolicyCeilingRun.set(
                    home: home, workspace: workspace, file: URL(fileURLWithPath: path)
                ) { preview in
                    for line in preview { CommandContext.writeStdout(line + "\n") }
                }
            } catch let unrecorded as ConfigChangeUnrecorded {
                try ConfigChangeRefusal.fail(command: "policy ceiling set", unrecorded)
            }
            for line in outcome.lines { CommandContext.writeStdout(line + "\n") }
            if outcome.saved == false {
                throw ExitCode(2)
            }
        }
    }
}

/// One checked layer in `rv policy check --ceiling`.
struct PolicyCeilingLayerResult: Equatable, Sendable, Codable {
    struct Witness: Equatable, Sendable, Codable {
        /// The action, display-escaped. Something to check, not to run.
        var command: String
        /// The read-only `rv explain` of `command`.
        var check: String
        var candidateRule: String
        var candidateVerdict: String
        var ceilingRule: String
        var ceilingVerdict: String

        init(_ found: PolicyContainmentWitness) {
            command = found.command
            check = found.checkCommand
            candidateRule = DisplayedText.field(found.candidateRule.rawValue)
            candidateVerdict = found.candidateVerdict.rawValue
            ceilingRule = DisplayedText.field(found.ceilingRule.rawValue)
            ceilingVerdict = found.ceilingVerdict.rawValue
        }
    }

    /// `machine`, `repo`, or the checked file's path.
    var layer: String
    /// `within`, `exceeds`, `indeterminate`, or `unchecked`.
    var status: String
    var witness: Witness?
    var reason: String?
    /// A layer `allow` the ceiling overrides. Evaluation ignores typed
    /// allows, so this never makes the layer exceed.
    var advisory: Witness?

    init(layer: String, result: PolicyContainmentResult, advisory: PolicyContainmentResult = .contained) {
        self.layer = layer
        switch result {
        case .contained:
            status = "within"
        case .exceeds(let found):
            status = "exceeds"
            witness = Witness(found)
        case .indeterminate(let text):
            status = "indeterminate"
            reason = DisplayedText.field(text)
        }
        if case .exceeds(let found) = advisory {
            self.advisory = Witness(found)
        }
    }

    /// Advisory notes only for a layer that is otherwise within: one
    /// witness per layer is enough, and it skips a second enumeration.
    init(layer: String, ceiling: PolicyCeiling, document: PolicyDocument) {
        let now = Date()
        let result = ceiling.check(document, at: now)
        self.init(layer: layer, result: result, advisory: result.isContained ? ceiling.advisory(document, at: now) : .contained)
    }

    /// A layer whose policy file could not be read; nothing was checked.
    static func unchecked(layer: String) -> PolicyCeilingLayerResult {
        var result = PolicyCeilingLayerResult(layer: layer, result: .contained)
        result.status = "unchecked"
        result.reason = "invalid policy file"
        return result
    }

    var pretty: [String] {
        let name = DisplayedText.field(layer)
        var lines: [String]
        switch (status, witness) {
        case ("within", _):
            lines = ["\(name): within the ceiling"]
        case ("exceeds", let witness?):
            lines = [
                "\(name): exceeds the ceiling",
                "  witness: \(witness.check)",
                "  rule \(witness.candidateRule) says \(witness.candidateVerdict);"
                    + " ceiling rule \(witness.ceilingRule) says \(witness.ceilingVerdict)",
            ]
        case ("unchecked", _):
            lines = ["\(name): invalid policy file (not checked)"]
        default:
            lines = ["\(name): indeterminate (\(reason ?? "unknown")); treated as exceeding"]
        }
        if let advisory {
            lines.append(
                "  note: rule \(advisory.candidateRule) says allow on \(advisory.check);"
                    + " it has no effect, ceiling rule \(advisory.ceilingRule) says \(advisory.ceilingVerdict)"
            )
        }
        return lines
    }
}

struct PolicyCeilingReport: Equatable, Sendable, Codable {
    /// False when no ceiling.toml is set: nothing is bounded.
    var ceilingSet: Bool
    var layers: [PolicyCeilingLayerResult]

    /// Advisory notes and unchecked layers do not fail the check; an
    /// unreadable layer fails `check` itself with the invalid exit code.
    var withinCeiling: Bool {
        layers.allSatisfy { $0.status == "within" || $0.status == "unchecked" }
    }

    var pretty: String {
        guard ceilingSet else { return "ceiling: none (no ceiling.toml)" }
        return layers.flatMap(\.pretty).joined(separator: "\n")
    }
}

enum PolicyCeilingRun {
    /// Machine and repo layers, or one shared file. Throws
    /// `PolicyCeilingError.invalidFile` for an unreadable ceiling and the
    /// layer's own error for an unreadable policy file.
    static func check(home: HomeDirectory, workspace: URL, file: URL?) throws -> PolicyCeilingReport {
        let session = PolicyWorkspace(home: home, workspace: workspace)
        // A named file must exist and parse even with no ceiling to check
        // it against, so CI never passes a broken file.
        let shared = try file.map(PolicyDocumentRun.load)
        guard let ceiling = try session.loadCeiling() else {
            return PolicyCeilingReport(ceilingSet: false, layers: [])
        }
        if let file, let document = shared {
            return PolicyCeilingReport(
                ceilingSet: true,
                layers: [PolicyCeilingLayerResult(layer: file.path, ceiling: ceiling, document: document)]
            )
        }
        return PolicyCeilingReport(
            ceilingSet: true,
            layers: [
                PolicyCeilingLayerResult(layer: "machine", ceiling: ceiling, document: try session.loadMachineDocument()),
                PolicyCeilingLayerResult(layer: "repo", ceiling: ceiling, document: try session.loadRepoDocument()),
            ]
        )
    }

    struct SetOutcome: Equatable, Sendable {
        var lines: [String]
        var saved: Bool
    }

    /// Parse, refuse a ceiling the machine layer already exceeds, show the
    /// owner what it loosens (`preview`, before the prompt), confirm the
    /// owner, then `replaceCeiling`, which re-checks the machine layer
    /// under the machine policy locks before it writes. The current repo
    /// layer is reported, never refused: an invalid repo file does not
    /// block the owner, and evaluation overlays the ceiling on every repo.
    /// Loosening is reported, never refused: it is the owner's call.
    /// The mark a refused set leads with (docs/cli-style.md, results).
    static let stopped = CommandVocabulary.Glyph.stopped.rawValue

    static func set(
        home: HomeDirectory,
        workspace: URL,
        file: URL,
        preview: ([String]) -> Void = { _ in }
    ) async throws -> SetOutcome {
        let ceiling: PolicyCeiling
        do {
            guard let text = try PolicyCeilingStore.readText(at: file, followSymlinks: true) else {
                return SetOutcome(lines: ["\(Self.stopped) Invalid ceiling file."], saved: false)
            }
            ceiling = try PolicyCeilingTOML.parse(text)
        } catch {
            return SetOutcome(lines: ["\(Self.stopped) Invalid ceiling file."], saved: false)
        }
        let session = PolicyWorkspace(home: home, workspace: workspace)
        let machine: PolicyDocument
        do {
            machine = try session.loadMachineDocument()
        } catch {
            return SetOutcome(lines: ["\(Self.stopped) Invalid machine policy file."], saved: false)
        }
        let machineResult = PolicyCeilingLayerResult(layer: "machine", ceiling: ceiling, document: machine)
        let repoResult: PolicyCeilingLayerResult
        if let repo = try? session.loadRepoDocument() {
            repoResult = PolicyCeilingLayerResult(layer: "repo", ceiling: ceiling, document: repo)
        } else {
            repoResult = .unchecked(layer: "repo")
        }
        var lines = machineResult.pretty + repoResult.pretty
        let refused = "\(Self.stopped) Refused: the machine layer exceeds this ceiling."
        guard machineResult.status == "within" else {
            return SetOutcome(lines: lines + [refused], saved: false)
        }
        lines += loosenings(session: session, to: ceiling)
        preview(lines)
        let authorization = try await OwnerConfirmation.require("replace the policy ceiling from \(file.path)")
        do {
            try ConfigChangeAudit.$authorization.withValue(authorization) {
                try session.replaceCeiling(ceiling, now: Date())
            }
        } catch let unrecorded as ConfigChangeUnrecorded {
            throw unrecorded
        } catch let error as PolicyCeilingError {
            switch error {
            case .writeFailed:
                let line = "\(Self.stopped) " + CLIErrorLine.sentence("write failed: \(error.refusal)")
                return SetOutcome(lines: [line], saved: false)
            case .exceeds, .indeterminate:
                // The machine layer changed between the prompt and the lock.
                return SetOutcome(lines: [refused, "  \(error.refusal)"], saved: false)
            case .invalidFile, .egressExceeds:
                return SetOutcome(lines: ["\(Self.stopped) \(CLIErrorLine.sentence(error.refusal))"], saved: false)
            }
        } catch {
            return SetOutcome(lines: ["\(Self.stopped) Invalid machine policy file."], saved: false)
        }
        return SetOutcome(lines: ["saved ceiling.toml"], saved: true)
    }

    /// What the new ceiling loosens relative to the current one. An
    /// unreadable current ceiling is named, so the owner knows it is being
    /// replaced rather than compared.
    private static func loosenings(session: PolicyWorkspace, to ceiling: PolicyCeiling) -> [String] {
        let current: PolicyCeiling?
        do {
            current = try session.loadCeiling()
        } catch {
            return ["current ceiling.toml is invalid; it will be replaced"]
        }
        let changes = PolicyCeilingDiff.loosenings(from: current ?? PolicyCeiling(), to: ceiling)
        guard changes.isEmpty == false else { return [] }
        return ["this ceiling loosens the current one:"] + changes.map { "  \($0)" }
    }
}
