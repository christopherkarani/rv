import RVDomain
import RVEngine

/// The commands that delete or shrink a volume (`zfs destroy`, `lvremove`:
/// `DiskRuleClass.volumeLoss`), which observe stops as it does a disk wipe.
///
/// A line can hold such a command without running it: in a search, a commit
/// message, a note, a script for later. Guarding already tells those apart, but
/// it names one stop for a line, and that may be another one (`git reset --hard;
/// sh x.sh`). So the packs read the line again with these rules as the only
/// ones, and observe stops what they stop.
struct ObserveVolumes {
    /// The whole command.
    let line: String
    /// The packs' verdict on a text when `rules` are all they hold.
    let verdict: (Set<RuleID>, ShellCommand) -> EvaluationResult
    let inTime: () -> Bool

    enum Search {
        case none
        /// The verdict for a command that loses a volume.
        case found(EvaluationResult)
        /// The budget ran out, or shells feed shells too deep to read.
        case tooLong
    }

    /// A lost volume in `line`, whatever else stops there.
    func search() -> Search {
        guard Self.mayName(line) else { return .none }
        // A comment's quote (`# don't`) reads as an open string.
        let text = withoutComments(withoutMessageText(line))
        var rules = DiskRuleClass.volumeLossRules
        return search(text, in: text, rules: &rules, depth: 0)
    }

    /// `rules` loses each one that `whole` only names.
    private func search(_ text: String, in whole: String, rules: inout Set<RuleID>, depth: Int) -> Search {
        guard Self.mayName(text) else { return .none }
        guard inTime(), depth < 4 else { return .tooLong }
        // A note or a script nothing runs is left out, as the packs leave it out.
        let shown = maskNonExecutingHeredocBodies(text)
        if Self.mayName(shown) {
            // Each command on its own too: `git reset --hard; /sbin/zfs destroy
            // tank/x` shows the rule its program only there.
            guard let segments = ObserveFloor.catastropheSegments(ShellCommand(rawValue: shown), inTime: inTime) else { return .tooLong }
            for command in [shown] + segments where Self.mayName(command) {
                let read = read(command, in: whole, rules: &rules)
                guard case .none = read else { return read }
            }
        }
        // What a shell reads from its input, the packs may call unread
        // (`timeout 60 bash - <<EOF`).
        for script in Self.pipelines(in: ShellSyntax.parse(text).script).flatMap(\.shellInputs) {
            let inner = search(withoutComments(script), in: whole, rules: &rules, depth: depth + 1)
            guard case .none = inner else { return inner }
        }
        return .none
    }

    private func read(_ command: String, in whole: String, rules: inout Set<RuleID>) -> Search {
        while inTime() {
            let read = verdict(rules, ShellCommand(rawValue: command))
            if read.decision == .indeterminate(.budgetExhausted) { return .tooLong }
            guard case .deny(let deny) = read.decision, rules.contains(deny.ruleID) else { return .none }
            guard Self.onlyNames(deny.ruleID, in: whole) else { return .found(read) }
            rules.remove(deny.ruleID)
        }
        return .tooLong
    }

    /// Every pipeline of `script`, those in groups, loops and `$(…)` too.
    private static func pipelines(in script: ShellSyntax.Script) -> [ShellSyntax.Pipeline] {
        script.lists.flatMap(\.pipelines).flatMap { [$0] + $0.commands.flatMap(\.innerScripts).flatMap(pipelines) }
    }

    /// Whether a rule for a lost volume could match in `text`: a long note
    /// without one of these names is not read again.
    private static func mayName(_ text: String) -> Bool {
        if text.contains("$'") { return true }
        let bare = text.contains { "\\'\"".contains($0) } ? text.filter { "\\'\"".contains($0) == false } : text
        return programs.values.contains { bare.contains($0) }
    }

    /// Whether `ruleID` stops `line` for text that only names its program (`rg
    /// lvremove`, `echo zfs destroy pool/x > notes.txt`). The whole line says
    /// which: `grep lvremove a.sh > x.sh; sh x.sh` runs it.
    static func onlyNames(_ ruleID: RuleID, in line: String) -> Bool {
        programs[ruleID].map { onlyNamesProgram($0, in: line) } ?? false
    }

    /// The program each of these rules stops.
    private static let programs = Dictionary(uniqueKeysWithValues: DiskRuleClass.volumeLossRules.map { rule in
        (rule, String(rule.pattern.prefix { $0 != "-" }))
    })
}
