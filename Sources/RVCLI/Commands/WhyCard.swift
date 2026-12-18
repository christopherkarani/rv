import Foundation
import RVDomain
import RVHooks
import RVPresentation
import RVService
import RVTheme

/// `rv why '<command>'` and `rv test '<command>'`: one short screen in rv
/// ink, the same card a stop shows the agent and the person.
///
///     ✕ Stops · throws away changes you haven't committed [2ms]
///
///       Safer  git stash
///              sets them aside; git stash pop brings them back
///       You    meant it? run it yourself, in your terminal
///
///       Rule   core.git/reset-hard · part of rv protect git
///       More   rv why 'git reset --hard origin/main' --all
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
        voice: StopVoice = .live,
        protectTool: (PackID) -> String? = WhyCard.liveProtectTool
    ) -> [String] {
        let ink = Ink(palette)
        let time = elapsed.map { " " + ink.detail(Ink.timing($0)) } ?? ""
        let verdict = verdict(result: result, observed: observed, command: command, cwd: cwd)
        let card = Card(result: result, command: command, voice: voice)
        switch verdict {
        case .runs:
            return ["\(ink.done) \(ink.name("Runs")) · nothing rv stops matches\(time)"]
        case .runsLogged:
            return [
                "\(ink.watched) \(ink.name("Runs")) · \(card.headline)\(time)",
                "  " + ink.detail("rv lets this run and logs it"),
            ] + ruleLines(card: card, command: command, ink: ink, protectTool: protectTool)
        case .runsWithWayBack:
            return [
                "\(ink.watched) \(ink.name("Runs, with a way back")) · \(card.headline)\(time)",
                "  " + ink.detail("rv saves a way back first;") + " " + ink.command(CommandVocabulary.Command.undo.invocation)
                    + " " + ink.detail("brings it back"),
                "  " + ink.detail("if rv can't save one, it stops"),
            ] + ruleLines(card: card, command: command, ink: ink, protectTool: protectTool)
        case .stops:
            var lines = ["\(ink.stopped) \(ink.name("Stops")) · \(card.headline)\(time)"]
            if let fact = card.fact { lines.append("  " + ink.detail(fact)) }
            lines.append("")
            if let safer = card.safer {
                lines.append("  " + ink.detail(label("Safer")) + ink.command(safer))
                if let note = card.saferNote { lines.append("  " + label("") + ink.detail(note)) }
            }
            lines.append("  " + ink.detail(label("You")) + youLine(card.you, ink: ink))
            return lines + ruleLines(card: card, command: command, ink: ink, protectTool: protectTool)
        }
    }

    /// A blank line, then the grey `Rule` and `More` lines.
    private static func ruleLines(
        card: Card, command: ShellCommand, ink: Ink, protectTool: (PackID) -> String?
    ) -> [String] {
        var lines = [""]
        var rule = ink.detail(label("Rule") + card.rule)
        if let pack = card.pack, let tool = protectTool(pack) {
            rule += ink.detail(" · part of ") + ink.command("\(CommandVocabulary.Command.protect.invocation) \(tool)")
        }
        lines.append("  " + rule)
        let quoted = "'" + hookDenyCommandPreview(command).replacingOccurrences(of: "'", with: "'\\''") + "'"
        lines.append("  " + ink.detail(label("More"))
            + ink.command("\(CommandVocabulary.Alias.why.invocation) \(quoted) --all"))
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
