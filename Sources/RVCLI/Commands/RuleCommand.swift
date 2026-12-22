import ArgumentParser
import Foundation
import RVDomain
import RVFileStore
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
        subcommands: [RuleAdd.self, RuleKeep.self, RuleUndo.self],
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
        guard preview.allowedToSave else {
            try CommandContext.fail(
                "rv \(command): rv cannot save that rule as it reads. Nothing changed.\n"
                    + "  \(CommandVocabulary.Glyph.next.rawValue) See the draft: "
                    + "rv policy draft \"\(DisplayedText.field(sentence))\"\n")
        }
        guard rule.verdict != .allow else {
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
        // Q4: only the owner, confirmed at a terminal, saves a rule for
        // good. Anything else gets a rule that ends on its own in an hour.
        let confirmed = LoosenRoute.isOwnerTerminal()
        var authorization: String?
        if confirmed {
            authorization = try await OwnerConfirmation.require("save the policy rule \(formatDocumentRule(rule))")
        }
        let result: RuleSaveResult
        do {
            result = try ConfigChangeAudit.$authorization.withValue(authorization) {
                try session.saveRule(rule, layer: layer, confirmed: confirmed)
            }
        } catch let error as PolicyCeilingError {
            try CommandContext.fail("rv \(command): refused: \(error.refusal). Nothing changed.\n")
        } catch TypedRuleStoreError.documentTooLarge {
            try CommandContext.fail("rv \(command): refused: \(PolicySaveRefusal.tooLarge). Nothing changed.\n")
        } catch let unrecorded as ConfigChangeUnrecorded {
            try ConfigChangeRefusal.fail(command: command, unrecorded)
        } catch TypedRuleStoreError.invalidFile where session.documentFailures().isEmpty == false {
            // Either layer: an agent's save reads the other one's cooldowns too.
            try CommandContext.fail(
                "rv \(command): a policy file does not load. Nothing changed.\n"
                    + PolicyFileErrorText.layers(session.documentFailures(), command: command))
        } catch {
            try CommandContext.fail("rv \(command): the policy file cannot be written. Nothing changed.\n")
        }
        switch result {
        case .alreadyOn:
            out += "\n  \(CommandVocabulary.Glyph.done.rawValue) Already on: a rule at least this strict is saved. Nothing to save.\n"
            CommandContext.writeStdout(out)
        case .ownerDecides(let wait):
            CommandContext.writeStdout(out + RuleText.ownerDecides(wait, sentence: sentence, repo: repo))
            throw ExitCode(OwnerConfirmation.refusalExitCode)
        case .saved(let saved):
            let recorded = saved.revision.map { revision in
                LastRule(
                    rule: saved.rule, repo: repo, workspace: repo ? workspace.path : nil,
                    revision: revision, hash: saved.hash
                ).save(home: home)
            } ?? false
            out += RuleText.saved(saved.rule, undoRecorded: recorded)
            CommandContext.writeStdout(out)
        }
    }
}

struct RuleKeep: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "keep",
        abstract: "Keep an agent's rule that would end on its own (asks the owner)."
    )

    @Argument(help: "The rule's id, as rv rule printed it.")
    var id: String

    @Flag(name: .customLong("repo"), help: "The rule is in this repo's .rv/policy.toml.")
    var repo = false

    func run() async throws {
        let command = "\(RuleCommand.name) keep"
        let home = try CommandContext.requireHome(command: command)
        guard let ruleID = RuleID(rawValue: id) else {
            try CommandContext.fail("rv \(command): \(DisplayedText.field(id)) is not a rule id (pack:name). Nothing changed.\n")
        }
        // A rule kept for good can stop every agent for good: the owner's,
        // at a terminal, with rv's owner check (Q4).
        guard LoosenRoute.isOwnerTerminal() else {
            try CommandContext.fail(
                "rv \(command): keeping a rule for good can stop every agent, so it needs "
                    + "\(ProposalText.ownerName) at a terminal. Nothing changed.\n",
                exitCode: OwnerConfirmation.refusalExitCode)
        }
        let authorization = try await OwnerConfirmation.require("keep the policy rule \(ruleID.rawValue) for good")
        let workspace = URL(fileURLWithPath: CLIProcess.workspacePath(), isDirectory: true)
        let session = PolicyWorkspace(home: home, workspace: workspace)
        let kept: PolicyDocumentRule?
        do {
            kept = try ConfigChangeAudit.$authorization.withValue(authorization) {
                try session.keepRule(ruleID, layer: repo ? .repo : .machine)
            }
        } catch let unrecorded as ConfigChangeUnrecorded {
            try ConfigChangeRefusal.fail(command: command, unrecorded)
        } catch {
            try CommandContext.fail("rv \(command): the policy file cannot be written. Nothing changed.\n")
        }
        guard let kept else {
            try CommandContext.fail("rv \(command): no rule \(ruleID.rawValue) is waiting to end. Nothing changed.\n")
        }
        CommandContext.writeStdout(
            "  \(CommandVocabulary.Glyph.done.rawValue) Kept: \(DisplayedText.field(RuleText.covers(kept))). "
                + "It no longer ends on its own.\n")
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
        // last-rule.json is only a pointer; any same-user process can write
        // it. What undo does comes from the layer's revision log: the save
        // it names must still be the head and must have added just this
        // rule. The rule put back is the earlier revision's, never an allow.
        let layer: PolicyDocumentLayer = last.repo ? .repo : .machine
        let workspace = last.workspace.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let session = PolicyWorkspace(home: home, workspace: workspace)
        let plan: RuleUndoPlan
        do {
            plan = try session.planRuleUndo(last.rule, revision: last.revision, hash: last.hash, layer: layer)
        } catch {
            try CommandContext.fail(
                "rv \(command): the policy changed since rv rule saved, so there is nothing to take back. "
                    + "Nothing changed.\n  \(CommandVocabulary.Glyph.next.rawValue) See the history: rv policy list\n")
        }
        let authorization = try await OwnerConfirmation.require(RuleText.undoSummary(plan, last: last))
        do {
            try ConfigChangeAudit.$authorization.withValue(authorization) {
                try session.applyRuleUndo(plan, layer: layer)
            }
        } catch RuleUndoRefusal.notTheLastSave {
            try CommandContext.fail(
                "rv \(command): the policy changed while you were asked. Nothing changed.\n")
        } catch let unrecorded as ConfigChangeUnrecorded {
            try ConfigChangeRefusal.fail(command: command, unrecorded)
        } catch {
            try CommandContext.fail("rv \(command): the policy file cannot be written. Nothing changed.\n")
        }
        LastRule.clear(home: home)
        var text = "  \(CommandVocabulary.Glyph.done.rawValue) Took back: \(RuleText.covers(last.rule)).\n"
        if let restore = plan.restore { text += "  Put back: \(RuleText.covers(restore)).\n" }
        if plan.droppedAllow { text += "  The allow rule it replaced is not put back.\n" }
        CommandContext.writeStdout(text)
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

    /// What the owner approves for `rv rule undo`: the rule taken back,
    /// the rule put back if any (read from the revision log), and the layer.
    static func undoSummary(_ plan: RuleUndoPlan, last: LastRule) -> String {
        var text = "take back the policy rule \(formatDocumentRule(plan.rule))"
        if let restore = plan.restore { text += " and put back \(formatDocumentRule(restore))" }
        if last.repo { text += " in \(last.workspace ?? "this repo")/.rv/policy.toml" }
        return text
    }

    /// The saved line: a rule the owner confirmed is for good; anything
    /// else ends on its own in an hour, and the owner's command to keep it
    /// comes last (as F3's host block).
    static func saved(_ rule: PolicyDocumentRule, undoRecorded: Bool) -> String {
        let done = CommandVocabulary.Glyph.done.rawValue
        let next = CommandVocabulary.Glyph.next.rawValue
        guard rule.expiresAt != nil else {
            let undo = undoRecorded
                ? "  undo: rv \(RuleCommand.name) undo"
                : "\n  rv could not record the undo; take it back with rv policy rollback"
            return "\n  \(done) Saved. Stricter rules apply right away.\(undo)\n"
        }
        return "\n  \(done) Saved. Stricter rules apply right away.\n"
            + "  It ends on its own in an hour. To keep it, you type:\n"
            + "  \(next) rv \(RuleCommand.name) keep \(DisplayedText.field(rule.id.rawValue))\n"
    }

    /// Nothing changed: why it waits, and the command the owner types, last.
    static func ownerDecides(_ wait: RuleSaveWait, sentence: String, repo: Bool) -> String {
        let why = switch wait {
        case .ownersSofterRule:
            "A softer rule you saved covers these commands; an agent's rule would replace it, so nothing changed."
        case .cooldown:
            "An agent's rule for these commands ended less than 6 hours ago; another waits for you, so nothing changed."
        }
        let flag = repo ? " --repo" : ""
        return "\n  \(CommandVocabulary.Glyph.ask.rawValue) asks  this rule: you decide\n"
            + "  \(why)\n"
            + "  To save it, you type:\n"
            + "  \(CommandVocabulary.Glyph.next.rawValue) rv \(RuleCommand.name) \"\(DisplayedText.field(sentence))\"\(flag)\n"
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

/// A pointer to the last rule `rv rule` saved: the rule and the revision
/// its save created. Only a pointer: `rv rule undo` reads what to do from
/// the layer's revision log, so a forged file can name nothing but the
/// head save itself.
struct LastRule: Codable, Equatable {
    var rule: PolicyDocumentRule
    var repo: Bool
    var workspace: String?
    /// The revision the save created, and the layer's hash then.
    var revision: Int
    var hash: String

    static func url(home: HomeDirectory) -> URL {
        RVPolicyPaths.lastRuleFile(inConfigDir: RVPolicyPaths.configDirectory(home: home))
    }

    /// Owner-only, written through a 0600 temp file and a rename. False
    /// when it was not written, and the caller says so.
    func save(home: HomeDirectory) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return false }
        return OwnerOnlyFile.write(data, to: Self.url(home: home))
    }

    static func load(home: HomeDirectory) -> LastRule? {
        guard case .success(let data?) = OwnerOnlyFile.read(url(home: home), maximumBytes: 64 * 1024) else { return nil }
        return try? JSONDecoder().decode(LastRule.self, from: data)
    }

    static func clear(home: HomeDirectory) {
        try? FileManager.default.removeItem(at: url(home: home))
    }
}
