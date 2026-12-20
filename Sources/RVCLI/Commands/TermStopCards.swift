import RVDomain
import RVHooks
import RVService
import RVTerm

/// The stop card rv term shows under a ◐ or ✕ row: the same harm, safer
/// command and person's line every stop uses (`stopCard`), from the row's
/// command and rule. Never the rule id.
enum TermStopCards {
    static func card(_ row: TermRow) -> TermStopCard? {
        guard let rule = row.rule.flatMap(RuleID.init(rawValue:)) else { return nil }
        let command = row.isLogged && row.run == nil ? ShellCommand(rawValue: row.text) : nil
        let card = stopCard(command: command, deny: Deny(ruleID: rule, reason: ""), voice: .live)
        guard card.headlineIsHarm else { return nil }
        return TermStopCard(headline: card.headline, safer: card.safer, saferNote: card.saferNote, you: card.youLine)
    }
}
