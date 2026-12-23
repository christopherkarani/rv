import Foundation
import RVDomain
import RVHooks
import RVPacks
import RVPresentation
import RVService
import RVTheme
import RVTUI

/// `rv why '<command>'` and `rv test '<command>'`: one short screen in the
/// one look (bolder, 2026-12-20), the same card a stop shows the agent and
/// the person.
///
///     ◆ rv why   STOPPED
///
///       ▌ git reset --hard origin/main
///       ▌ Throws away changes you haven't committed.
///
///       Safer  git stash
///              sets them aside; git stash pop brings them back
///       You    meant it? run it yourself, in your terminal
///       Rule   core.git/reset-hard · part of rv protect git
///
///     > Everything rv checked: rv why 'git reset --hard origin/main' --all
///
/// The rule id shows here, grey, and nowhere else a person reads a stop.
/// The pack's long text, regex and pipeline stay behind `--all`.
enum WhyCard {
    /// What rv does with the command, as the card says it.
    enum Verdict: Equatable {
        /// It does not run.
        case stops
        /// It runs after rv keeps a way back; with none, it stops.
        case runsWithWayBack
        /// It runs, and rv logs that it would have stopped it.
        case runsLogged
        /// Nothing rv stops matches.
        case runs
    }

    static func verdict(
        result: EvaluationResult, observed: ObserveOutcome?, command: ShellCommand, cwd: WorkingDirectory?
    ) -> Verdict {
        switch result.decision {
        case .allow:
            return .runs
        case .indeterminate:
            if case .watched = observed { return .runsLogged }
            return .stops
        case .deny:
            if case .watched = observed { return .runsLogged }
            return GatedEvaluate.runsWithWayBack(result, command: command, cwd: cwd) ? .runsWithWayBack : .stops
        }
    }

    static func render(
        result: EvaluationResult,
        observed: ObserveOutcome?,
        command: ShellCommand,
        cwd: WorkingDirectory?,
        elapsed: Double?,
        palette: Palette,
        word: String = CommandVocabulary.Alias.why.rawValue,
        width: Int = 80,
        voice: StopVoice = .live,
        offPacks: [ExplainOffPack] = [],
        protectTool: (PackID) -> String? = WhyCard.liveProtectTool
    ) -> [String] {
        let ink = Ink(palette)
        let width = min(max(width, 40), maxWidth)
        let time = Ink.worthTiming(elapsed)
        let verdict = verdict(result: result, observed: observed, command: command, cwd: cwd)
        let card = Card(result: result, command: command, voice: voice)
        let shown = DisplayedText.field(hookDenyCommandPreview(command))
        let harm = [sentence(card.headline), card.fact.map(sentence)].compactMap { $0 }
        switch verdict {
        case .runs:
            if let off = offPacks.first { return offLines(off, header: ink.header(word, right: time, width: width), ink: ink) }
            return [
                ink.header(word, right: time, width: width),
                "",
                "\(ink.done) \(ink.name("Runs")) · nothing rv stops matches",
            ]
        case .runsLogged:
            return [ink.header(word, pill: .watching, right: time, width: width), ""]
                + bar(.warn, [shown] + harm, ink: ink)
                + ["", "  " + ink.detail("rv lets this run and logs it")]
                + ruleLines(card: card, command: command, ink: ink, protectTool: protectTool)
        case .runsWithWayBack:
            return [ink.header(word, right: time, width: width), ""]
                + bar(.warn, [shown] + harm, ink: ink)
                + [
                    "",
                    "\(ink.watched) \(ink.name("Runs, with a way back"))",
                    "  " + ink.detail("rv saves a way back first;") + " " + ink.command(CommandVocabulary.Command.undo.invocation)
                        + " " + ink.detail("brings it back"),
                    "  " + ink.detail("if rv can't save one, it stops"),
                ]
                + ruleLines(card: card, command: command, ink: ink, protectTool: protectTool)
        case .stops:
            var lines = [ink.header(word, pill: .stopped, right: time, width: width), ""]
                + bar(.bad, [shown] + harm, ink: ink)
            lines.append("")
            if let safer = card.safer {
                lines.append("  " + ink.detail(label("Safer")) + ink.command(safer))
                if let note = card.saferNote { lines.append("  " + label("") + ink.detail(note)) }
            }
            lines.append("  " + ink.detail(label("You")) + youLine(card.you, ink: ink))
            return lines + ruleLines(card: card, command: command, ink: ink, protectTool: protectTool)
        }
    }

    /// It runs only because the tool that would stop it is off:
    ///
    ///       ▲ Runs, because Terraform is off
    ///         it would destroy everything Terraform manages
    ///
    ///       > rv protect terraform   turn it on
    private static func offLines(_ off: ExplainOffPack, header: String, ink: Ink) -> [String] {
        let document = (try? PackRegistry.loadAllDocuments())?.first { $0.id == off.packID }
        let lead = PackFamilies.lead(of: off.packID)
        let name = DisplayedText.field(PackDisplay.name(lead, fallback: document?.name ?? off.packID.rawValue))
        var lines = [header, "", "  \(ink.warn("▲")) \(ink.name("Runs, because \(name) is off"))"]
        if let document, let rule = document.destructive.first(where: { $0.name == off.ruleID.pattern }) {
            let guidance = document.guidance.first { $0.ruleID == off.ruleID }
            let harm = guidance?.harm ?? ProtectView.plainHarm(rule.reason, command: guidance?.examples.stop.first ?? "")
            lines.append("    " + ink.detail("it \(DisplayedText.field(harm))"))
        }
        return lines + ["", ProtectRenderer.next(off.turnOn, "turn it on", ink)]
    }

    /// The widest the header stretches.
    static let maxWidth = 80

    /// The card: the command bold on a colour bar, the harm under it.
    private static func bar(_ tone: Tone, _ texts: [String], ink: Ink) -> [String] {
        guard let command = texts.first else { return [] }
        // A long command wraps on the bar, three lines at most.
        return Ink.wrapped(command, width: maxWidth - 4).map { "  " + ink.bar(tone, ink.name($0)) }
            + texts.dropFirst().map { "  " + ink.bar(tone, $0) }
    }

    /// `throws away changes` reads `Throws away changes.` on the card.
    private static func sentence(_ text: String) -> String {
        guard let first = text.first else { return text }
        // rv's own name stays lower case.
        let capital = text.hasPrefix("rv ") || text.hasPrefix("rv'") ? text : first.uppercased() + text.dropFirst()
        return capital.hasSuffix(".") || capital.hasSuffix("?") || capital.hasSuffix("!") || capital.hasSuffix("…") ? capital : capital + "."
    }

    /// The grey `Rule` row, then the one next step: the full frame.
    private static func ruleLines(
        card: Card, command: ShellCommand, ink: Ink, protectTool: (PackID) -> String?
    ) -> [String] {
        var lines: [String] = []
        if card.rule.isEmpty == false {
            var rule = ink.detail(label("Rule") + card.rule)
            if let pack = card.pack, let tool = protectTool(pack) {
                rule += ink.detail(" · part of ") + ink.command("\(CommandVocabulary.Command.protect.invocation) \(tool)")
            }
            lines.append("  " + rule)
        }
        let quoted = "'" + hookDenyCommandPreview(command).replacingOccurrences(of: "'", with: "'\\''") + "'"
        lines += ["", ink.hint("Everything rv checked:", command: "\(CommandVocabulary.Alias.why.invocation) \(quoted) --all")]
        return lines
    }

    /// `run it yourself:  rv secrets set X` keeps the command blue.
    private static func youLine(_ text: String, ink: Ink) -> String {
        if let range = text.range(of: ":  ") {
            return String(text[..<range.upperBound]) + ink.command(String(text[range.upperBound...]))
        }
        return text
    }

    private static func label(_ word: String) -> String {
        word + String(repeating: " ", count: max(1, 7 - word.count))
    }

    static func liveProtectTool(_ pack: PackID) -> String? {
        (try? ProtectTools.bundled())?.target(pack)?.tool
    }

    /// The card's parts, from the same composers the hook door uses.
    struct Card {
        var headline: String
        var fact: String?
        var safer: String?
        var saferNote: String?
        var you: String
        var rule: String
        var pack: PackID?

        init(result: EvaluationResult, command: ShellCommand, voice: StopVoice) {
            switch result.decision {
            case .deny(let deny):
                let card = stopCard(command: command, deny: deny, voice: voice)
                headline = card.headline
                fact = card.fact
                safer = card.safer
                saferNote = card.saferNote
                you = card.youLine
                rule = deny.ruleID.slashDisplay
                pack = deny.ruleID.pack
            case .indeterminate(let reason):
                let notice = indeterminateStopNotice(reason, command: command, cause: result.cause, voice: voice)
                headline = notice.why
                fact = notice.cause
                safer = notice.safer
                you = notice.you
                rule = notice.rule
            case .allow:
                headline = "nothing rv stops matches"
                you = meantItLine
                rule = ""
            }
        }
    }
}
