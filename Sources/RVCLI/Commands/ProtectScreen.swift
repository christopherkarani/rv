import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import RVTUI

/// Where `rv protect` paints: rv ink on stdout, with the approved motion
/// (spinner → ✓, rows 30 ms apart, one shimmer on a protected verdict)
/// only for a person at a terminal. A pipe, a script or an agent gets the
/// same finished lines with no escapes and no waiting.
struct ProtectScreen {
    let ctx: CommandContext
    let palette: Palette
    let animate: Bool

    init(ctx: CommandContext) {
        self.ctx = ctx
        palette = if case .pretty(let value) = ctx.appearance { value } else { colorOffPalette }
        animate = CLIProcess.context == nil
            && InkMotion.allowed(environment: CLIProcess.environment(), isTerminal: CLIProcess.stdoutIsTTY())
    }

    var ink: Ink { Ink(palette) }

    func steps() -> InkSteps {
        var steps = InkSteps(palette: palette, animate: animate, write: { CommandContext.writeStdout($0) })
        if animate {
            let tty = CLIProcess.stdoutIsTTY()
            steps.columns = terminalColumns(isTerminal: tty)
            steps.powers = TerminalPowers(environment: CLIProcess.environment(), isTerminal: tty, quiet: false)
        }
        return steps
    }

    /// The terminal's width, for the header's right edge.
    var width: Int { min(80, terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())) }

    /// `◆ rv protect`, the line every changing `rv protect` opens with.
    func header(right: String? = nil) -> String {
        ink.header(CommandVocabulary.Command.protect.rawValue, right: right, width: width)
    }

    /// `◆ rv protect · docker        on`, a page for one tool.
    func page(_ word: String, state: Verdict, right: String) -> String {
        ink.header("\(CommandVocabulary.Command.protect.rawValue) · \(DisplayedText.field(word))", state: state, right: right,
                   width: min(width, 62))
    }

    /// Bare `rv protect`. `--json` keeps `rv packs --json`'s document.
    func overview(home: HomeDirectory) async throws {
        if ctx.explicitRobot {
            try await Packs.List.parse(["--json"]).run()
            return
        }
        let model: ProtectOverview
        do {
            model = try ProtectView.overview(home: home, observing: ProtectScreen.observing(home: home), onPath: ProtectScreen.onPath)
        } catch {
            try CommandContext.fail(ink.error("rv can't read what's protected", commands: ["rv doctor"]))
        }
        var steps = steps()
        for line in ProtectRenderer.overview(model, ink: ink, width: width) { steps.row(line) }
    }

    /// `rv protect --all`: the list `rv packs` opens.
    func catalog(home: HomeDirectory) async throws {
        try await Packs.List.parse(ctx.explicitRobot ? ["--all", "--json"] : []).run()
    }

    /// What one tool stops: `limit` rows (already on), or every row.
    func details(_ target: ProtectTarget, home: HomeDirectory, limit: Int?) async throws {
        if ctx.explicitRobot {
            try await Packs.Info.parse([target.packID.rawValue, "--json"]).run()
            return
        }
        let model = try ProtectView.details(home: home, target: target, observing: ProtectScreen.observing(home: home))
        var steps = steps()
        for line in ProtectRenderer.details(model, ink: ink, limit: limit, width: width) { steps.row(line) }
    }

    /// Whether nothing stops now: `rv observe on` (`guard.observe`), or the
    /// older whole-Mac watch mode, as every screen reads it
    /// (`ObservingState`: off under a policy that enforces).
    static func observing(home: HomeDirectory) -> Bool {
        ObservingState.current(home: home).isMachineWide
    }

    /// Whether `command` is an executable file on PATH. Looked up, never run.
    static func onPath(_ command: String) -> Bool {
        let path = CLIProcess.environment()["PATH"] ?? ""
        return path.split(separator: ":").contains { directory in
            FileManager.default.isExecutableFile(atPath: "\(directory)/\(command)")
        }
    }
}

/// `rv protect "<sentence>"` and `rv protect "<sentence>" off`: `rv rule`
/// in the same three steps as a tool (read it, prove it, save it and see
/// rvd use it). Saving only ever tightens and follows `RuleAdd` exactly:
/// the owner's check makes it permanent, anyone else's rule ends in an
/// hour. Taking one back needs the owner at a terminal.
enum ProtectRuleFlow {
    static let command = CommandVocabulary.Command.protect.rawValue

    static func add(_ sentence: String, screen: ProtectScreen) async throws {
        let home = try CommandContext.requireHome(command: command)
        let ink = screen.ink
        let workspace = URL(fileURLWithPath: CLIProcess.workspacePath(), isDirectory: true)
        let compiler: any EnglishCompiler = CLIProcess.context?.englishCompiler ?? EnglishCompileChain()
        let began = Date()
        var steps = screen.steps()
        steps.line(screen.header())
        steps.line()
        steps.begin("Reading your rule")
        let compiled: EnglishCompileResult
        do {
            compiled = try await compiler.compile(sentence)
        } catch {
            steps.finish { _ in .stopped("rv couldn't read that sentence. Nothing changed.") }
            throw ExitCode(1)
        }
        let preview: TypedRulePreview
        switch compiled {
        case .refuse(let reason):
            steps.finish { _ in .stopped("\(PolicyDraftRun.refusalReason(reason, english: sentence)). Nothing changed.") }
            throw ExitCode(1)
        case .preview(let compiledPreview):
            preview = compiledPreview
        }
        let rule = preview.rule
        guard preview.allowedToSave, rule.verdict != .allow else {
            steps.finish { _ in .stopped("rv can't save that rule as it reads. Nothing changed.") }
            steps.line()
            steps.line(ink.hint("See the draft:", command: "rv policy draft \"\(DisplayedText.field(sentence))\""))
            throw ExitCode(1)
        }
        steps.finish { .done("Understood: \(ink.name(DisplayedText.field(RuleText.covers(rule))))", detail: Ink.worthTiming($0)) }

        let proof = RuleProof.run(rule)
        let count = proof.examples.count
        steps.begin("Testing it on \(count) command\(count == 1 ? "" : "s")")
        guard proof.passed else {
            steps.finish { _ in .stopped("Not saved: it doesn't do what it says. Nothing changed.") }
            for line in RuleText.unproven(proof).split(separator: "\n") { steps.detail(String(line).trimmingCharacters(in: .whitespaces)) }
            throw ExitCode(1)
        }
        steps.finish { .done("Tested on \(proof.examples.count) commands", detail: Ink.worthTiming($0)) }
        let width = (proof.examples.map(\.command.count).max() ?? 0) + 3
        for example in proof.examples {
            let glyph = example.shouldMatch ? ink.stopped : ink.done
            let pad = String(repeating: " ", count: max(1, width - example.command.count))
            steps.row("    \(glyph) \(DisplayedText.field(example.command))\(pad)\(ink.detail(example.shouldMatch ? "stops" : "runs"))")
        }

        // A misspelt tool would be a rule that never stops anything.
        if case .command(let words) = rule.predicate, let program = words.first, ProtectScreen.onPath(program) == false,
           ProtectUnknown.isKnown(program, home: home) == false {
            steps.line("\(ink.watched) rv found no \(DisplayedText.field(program)) on this Mac: check the spelling")
        }

        // Q4: only the owner, confirmed at a terminal, saves a rule for
        // good. Anything else gets a rule that ends on its own in an hour.
        var authority = ChangeAuthority.unasked(.agentRule)
#if canImport(LocalAuthentication)
        steps.begin("Saving")
#endif
        // Elsewhere the password is typed at this terminal, so no spinner
        // runs over it: the step starts once it is answered.
        if LoosenRoute.isOwnerTerminal() {
            do {
                authority = .owner(try await OwnerConfirmation.check("save the rule: \(sentence)", announce: false))
            } catch let refused as OwnerConfirmation.Refused {
                steps.finish { _ in .stopped("Not approved. Nothing changed.") }
                CommandContext.writeStderr(refused.text)
                throw ExitCode(OwnerConfirmation.refusalExitCode)
            }
        }
#if !canImport(LocalAuthentication)
        steps.begin("Saving")
#endif
        let session = PolicyWorkspace(home: home, workspace: workspace)
        let result: RuleSaveResult
        do {
            result = try session.saveRule(rule, layer: .machine, now: Date(), by: authority)
        } catch let error as PolicyCeilingError {
            steps.abandon()
            try CommandContext.fail(ink.error("Refused: \(error.refusal). Nothing changed.", commands: []))
        } catch TypedRuleStoreError.documentTooLarge {
            steps.abandon()
            try CommandContext.fail(ink.error("Refused: \(PolicySaveRefusal.tooLarge). Nothing changed.", commands: []))
        } catch let unrecorded as ConfigChangeUnrecorded {
            steps.abandon()
            try ConfigChangeRefusal.fail(command: command, unrecorded)
        } catch TypedRuleStoreError.invalidFile where session.documentFailures().isEmpty == false {
            steps.abandon()
            try CommandContext.fail(PolicyFileErrorText.layers(session.documentFailures()) + "  Nothing changed.\n")
        } catch {
            steps.abandon()
            try PolicyLogRefusal.stop(on: error)
            try CommandContext.fail(ink.error("The policy file can't be written. Nothing changed.", commands: ["rv doctor"]))
        }
        let saved: PolicyDocumentRule
        switch result {
        case .alreadyOn:
            steps.finish { _ in .done("Already on: a rule at least this strict is saved") }
            return
        case .ownerDecides(let wait):
            steps.abandon()
            CommandContext.writeStdout(RuleText.ownerDecides(wait, sentence: sentence, repo: false))
            throw ExitCode(OwnerConfirmation.refusalExitCode)
        case .saved(let done):
            saved = done.rule
            if let revision = done.revision {
                _ = LastRule(rule: done.rule, repo: false, workspace: nil, revision: revision, hash: done.hash).save(home: home)
            }
        }
        let test = proof.examples.first { $0.shouldMatch }?.command
        let observing = ObservingState.current(home: home)
        let waited = test.map { ProtectProof.waitForRvd($0, home: home) } ?? .noAnswer
        switch waited {
        case .using:
            steps.finish { .done("Saved, rvd is using it", detail: Ink.worthTiming($0)) }
        case .noAnswer:
            steps.finish { .done("Saved", detail: Ink.worthTiming($0)) }
            steps.line("\(ink.watched) rvd isn't answering, so it starts the moment rvd is back")
        case .notUsing where observing.machine:
            // rvd's own answer while the machine observes is that it runs.
            steps.finish { .done("Saved", detail: Ink.worthTiming($0)) }
        case .notUsing:
            steps.finish { _ in .stopped("rvd let a test \(DisplayedText.field(test ?? "")) through") }
            steps.detail("Your rule is saved, but rvd isn't using it.")
            steps.line()
            steps.line(ink.hint("Fix it:", command: "rv doctor"))
            throw ExitCode(1)
        }
        if observing.isMachineWide {
            steps.line("\(ink.watched) rv is observing: agents still run it, and rv log lists it")
        }
        steps.line()
        steps.verdict("\(ink.name("◆ Your rule is on"))\(ink.timingIfWorthIt(Date().timeIntervalSince(began)).map { " " + $0 } ?? "")")
        steps.line()
        if saved.expiresAt != nil {
            steps.line(ink.hint("It ends on its own in an hour. To keep it:",
                                command: "rv rule keep \(DisplayedText.field(saved.id.rawValue))")
                + ink.detail(Screen.ownerTail))
        }
        steps.line(ink.hint("Undo:", command: "rv protect \"\(DisplayedText.field(sentence))\" off"))
    }

    /// Takes back the owner's live rule the sentence reads as.
    static func remove(_ sentence: String, screen: ProtectScreen) async throws {
        let home = try CommandContext.requireHome(command: command)
        let ink = screen.ink
        let undo = "rv protect \"\(DisplayedText.field(sentence))\" off"
        guard LoosenRoute.isOwnerTerminal() else {
            try CommandContext.fail(
                ink.error("Only you can take a rule away. Nothing changed.", label: ink.detail("Type it yourself:"), commands: [undo]),
                exitCode: OwnerConfirmation.refusalExitCode)
        }
        let compiler: any EnglishCompiler = CLIProcess.context?.englishCompiler ?? EnglishCompileChain()
        guard case .preview(let preview) = try? await compiler.compile(sentence) else {
            try CommandContext.fail(ink.error("rv couldn't read that sentence. Nothing changed.", commands: []))
        }
        let rule = preview.rule
        let session = PolicyWorkspace(home: home)
        let live = ((try? session.loadMachineDocument().rules) ?? []).contains {
            $0.predicate == rule.predicate && $0.verdict == rule.verdict && $0.isLive(at: Date())
        }
        guard live else {
            CommandContext.writeStdout("\n\(ink.detail("○")) No rule of yours says that. Nothing to do.\n\n"
                + ink.hint("See your rules:", command: "rv protect") + "\n")
            return
        }
        let began = Date()
        var steps = screen.steps()
        steps.line(screen.header())
        steps.line()
        steps.detail("Agents will be able to \(RuleExamples.covers(rule.predicate)) again.")
        steps.line()
        let approval: OwnerApproval
#if canImport(LocalAuthentication)
        steps.begin("Waiting for Touch ID")
#endif
        // Elsewhere the password is typed at this terminal: no spinner over it.
        do {
            approval = try await OwnerConfirmation.check("take back the rule: \(sentence)", announce: false)
        } catch let refused as OwnerConfirmation.Refused {
            steps.finish { _ in .stopped("Not approved. Your rule is still on.") }
            CommandContext.writeStderr(refused.text)
            throw ExitCode(OwnerConfirmation.refusalExitCode)
        }
        steps.finish { .done("Approved", detail: Ink.worthTiming($0)) }
        steps.begin("Taking it back")
        let removed: PolicyDocumentRule?
        do {
            removed = try session.changeLiveRule(
                .remove(predicate: rule.predicate, verdict: rule.verdict), layer: .machine, now: Date(),
                by: .owner(approval))
        } catch let unrecorded as ConfigChangeUnrecorded {
            steps.abandon()
            try ConfigChangeRefusal.fail(command: command, unrecorded)
        } catch {
            steps.abandon()
            try PolicyLogRefusal.stop(on: error)
            try CommandContext.fail(ink.error("The policy file can't be written. Nothing changed.", commands: ["rv doctor"]))
        }
        guard removed != nil else {
            steps.finish { _ in .watched("It was already gone. Nothing changed.") }
            return
        }
        steps.finish { .done("rv stopped using your rule", detail: Ink.worthTiming($0)) }
        steps.line()
        steps.verdict("\(ink.name("◆ Your rule is off"))\(ink.timingIfWorthIt(Date().timeIntervalSince(began)).map { " " + $0 } ?? "")", shimmer: false)
        steps.line()
        steps.line(ink.hint("Put it back:", command: "rv protect \"\(DisplayedText.field(sentence))\""))
    }
}
