import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVService

/// `rv rule "…"` (F4): plain English in, a tested rule out. rv compiles the
/// sentence to a typed rule, tests it on commands it must cover and ones it
/// must leave alone (through rv's own analyzer), and saves it only when every
/// example proves it. Saving only ever tightens (a stop or an ask; the merge
/// never softens a rule already there), so it needs no Touch ID. `rv rule
/// undo` takes the last one back, which loosens, so only the owner at a
/// terminal may run it.
struct RuleCommand: AsyncParsableCommand {
    static let name = CommandVocabulary.Command.rule.rawValue

    static let configuration = CommandConfiguration(
        commandName: name,
        abstract: "Turn a plain sentence into a tested rule; stricter rules save right away.",
        subcommands: [RuleAdd.self, RuleUndo.self],
        defaultSubcommand: RuleAdd.self
    )
}

struct RuleAdd: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Compile, test and save one rule."
    )

    @Argument(help: "The rule, in plain words: \"never force-push to main\".")
    var sentence: String

    @Flag(name: .customLong("repo"), help: "Save to this repo's .rv/policy.toml instead of your machine policy.")
    var repo = false

    @Flag(name: .customLong("dry-run"), help: "Test the rule and save nothing.")
    var dryRun = false

    func run() async throws {
        let command = RuleCommand.name
        let home = try CommandContext.requireHome(command: command)
        let workspace = URL(fileURLWithPath: CLIProcess.workspacePath(), isDirectory: true)
        let compiler: any EnglishCompiler = CLIProcess.context?.englishCompiler ?? EnglishCompileChain()
        let compiled: EnglishCompileResult
        do {
            compiled = try await compiler.compile(sentence)
        } catch {
            try CommandContext.fail("rv \(command): rv could not read that sentence. Nothing changed.\n")
        }
        let preview: TypedRulePreview
        switch compiled {
        case .refuse(let reason):
            try CommandContext.fail(
                "rv \(command): \(PolicyDraftRun.refusalReason(reason, english: sentence)). Nothing changed.\n")
        case .preview(let compiledPreview):
            preview = compiledPreview
        }
        let rule = preview.rule
        guard rule.verdict != .allow, preview.allowedToSave else {
            try CommandContext.fail(
                "rv \(command): an allow rule is looser, so the owner saves it at a terminal: "
                    + "rv policy draft \"\(DisplayedText.field(sentence))\" --save. Nothing changed.\n",
                exitCode: OwnerConfirmation.refusalExitCode)
        }
        let proof = RuleProof.run(rule)
        var out = RuleText.understood(rule) + RuleText.tested(proof, verdict: rule.verdict)
        guard proof.passed else {
            CommandContext.writeStdout(out + RuleText.unproven(proof))
            throw ExitCode(1)
        }
        guard dryRun == false else {
            CommandContext.writeStdout(out + "\n  Not saved (--dry-run).\n")
            return
        }
        let layer: PolicyDocumentLayer = repo ? .repo : .machine
        let session = PolicyWorkspace(home: home, workspace: workspace)
        let before: PolicyDocument
        let saved: PolicyDocument
        do {
            before = repo ? try session.loadRepoDocument() : try session.loadMachineDocument()
            saved = try session.upsert(rule, layer: layer)
        } catch let error as PolicyCeilingError {
            try CommandContext.fail("rv \(command): refused: \(error.refusal). Nothing changed.\n")
        } catch TypedRuleStoreError.documentTooLarge {
            try CommandContext.fail("rv \(command): refused: \(PolicySaveRefusal.tooLarge). Nothing changed.\n")
        } catch let unrecorded as ConfigChangeUnrecorded {
            try ConfigChangeRefusal.fail(command: command, unrecorded)
        } catch {
            try CommandContext.fail("rv \(command): the policy file cannot be written. Nothing changed.\n")
        }
        guard saved != before, saved.rules.contains(rule) else {
            out += "\n  \(CommandVocabulary.Glyph.done.rawValue) Already on: a rule at least this strict is saved. Nothing to save.\n"
            CommandContext.writeStdout(out)
            return
        }
        let replaced = before.rules.first { $0.predicate == rule.predicate }
        LastRule(rule: rule, replaced: replaced, repo: repo, workspace: repo ? workspace.path : nil)
            .save(home: home)
        out += "\n  \(CommandVocabulary.Glyph.done.rawValue) Saved. Stricter rules apply right away.  undo: rv \(command) undo\n"
        CommandContext.writeStdout(out)
    }
}

struct RuleUndo: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "undo",
        abstract: "Take back the last rule rv rule saved (asks the owner)."
    )

    func run() async throws {
        let command = "\(RuleCommand.name) undo"
        let home = try CommandContext.requireHome(command: command)
        guard let last = LastRule.load(home: home) else {
            try CommandContext.fail("rv \(command): no rule to take back. Nothing changed.\n")
        }
        // Taking a rule away makes rv less strict: only the owner, at a
        // terminal, with rv's owner check. Never a prompt for a script.
        guard LoosenRoute.isOwnerTerminal() else {
            try CommandContext.fail(
                "rv \(command): taking a rule away makes rv less strict, so it needs "
                    + "\(ProposalText.ownerName) at a terminal. Nothing changed.\n",
                exitCode: OwnerConfirmation.refusalExitCode)
        }
        let authorization = try await OwnerConfirmation.require(
            "take back the policy rule \(formatDocumentRule(last.rule))")
        let workspace = last.workspace.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let session = PolicyWorkspace(home: home, workspace: workspace)
        let result: PolicyDocument?
        do {
            result = try ConfigChangeAudit.$authorization.withValue(authorization) {
                try session.undo(last.rule, restore: last.replaced, layer: last.repo ? .repo : .machine)
            }
        } catch let unrecorded as ConfigChangeUnrecorded {
            try ConfigChangeRefusal.fail(command: command, unrecorded)
        } catch {
            try CommandContext.fail("rv \(command): the policy file cannot be written. Nothing changed.\n")
        }
        LastRule.clear(home: home)
        guard result != nil else {
            CommandContext.writeStdout("  That rule is no longer saved. Nothing changed.\n")
            return
        }
        CommandContext.writeStdout(
            "  \(CommandVocabulary.Glyph.done.rawValue) Took back: \(RuleText.covers(last.rule)).\n")
    }
}

/// The words `rv rule` prints, as the v2 artifact lays them out.
enum RuleText {
    static func verb(_ verdict: TypedRuleVerdict) -> String {
        switch verdict {
        case .deny: "stop"
        case .ask: "ask"
        case .allow: "allow"
        }
    }

    static func covers(_ rule: PolicyDocumentRule) -> String {
        "\(verb(rule.verdict)) \(RuleExamples.covers(rule.predicate))"
    }

    static func understood(_ rule: PolicyDocumentRule) -> String {
        "\n  Understood: \(DisplayedText.field(covers(rule)))\n"
    }

    static func tested(_ proof: RuleProof, verdict: TypedRuleVerdict) -> String {
        let covered = verdict == .ask ? CommandVocabulary.Glyph.ask : CommandVocabulary.Glyph.stopped
        let lines = proof.examples.map { example -> String in
            let glyph = example.shouldMatch ? covered : CommandVocabulary.Glyph.done
            return "    \(glyph.rawValue) \(example.command)"
        }
        let count = proof.examples.count
        return "\n  Tested on \(count) command\(count == 1 ? "" : "s")\n" + lines.joined(separator: "\n") + "\n"
    }

    static func unproven(_ proof: RuleProof) -> String {
        let failed = proof.examples.filter { $0.passed == false }
        let why = failed.map { example in
            example.shouldMatch
                ? "it does not cover \(example.command)"
                : "it also covers \(example.command)"
        }
        return "\n  \(CommandVocabulary.Glyph.stopped.rawValue) Not saved: \(why.joined(separator: "; ")). "
            + "Nothing changed.\n"
            + "  \(CommandVocabulary.Glyph.next.rawValue) Say it another way, or see the draft: "
            + "rv policy draft \"…\"\n"
    }
}

/// The last rule `rv rule` saved, so `rv rule undo` takes back exactly it.
struct LastRule: Codable, Equatable {
    var rule: PolicyDocumentRule
    /// The rule it replaced (same predicate, softer verdict), restored on undo.
    var replaced: PolicyDocumentRule?
    var repo: Bool
    var workspace: String?

    static func url(home: HomeDirectory) -> URL {
        RVPolicyPaths.lastRuleFile(inConfigDir: RVPolicyPaths.configDirectory(home: home))
    }

    func save(home: HomeDirectory) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? data.write(to: Self.url(home: home), options: .atomic)
    }

    static func load(home: HomeDirectory) -> LastRule? {
        guard let data = try? Data(contentsOf: url(home: home)) else { return nil }
        return try? JSONDecoder().decode(LastRule.self, from: data)
    }

    static func clear(home: HomeDirectory) {
        try? FileManager.default.removeItem(at: url(home: home))
    }
}
