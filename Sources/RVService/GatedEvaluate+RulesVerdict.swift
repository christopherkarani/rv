import RVDomain
import RVEngine
import RVPolicy

extension GatedEvaluate {
    /// The observe floor's reader for some rules alone: what the packs say of a
    /// text when those are all they hold.
    func rulesVerdict(_ door: Door, home: HomeDirectory?) -> ((Set<RuleID>, ShellCommand) -> EvaluationResult)? {
        guard case .shell(let request, let inputs, _) = door else { return nil }
        let secretPaths = SecretPathDecider(
            safety: inputs.store.safety, allowPaths: inputs.store.allowPaths.effective, home: home)
        return { rules, text in
            if HookCutoff.passed { return HookCutoff.result }
            var inner = request
            inner.command = text
            return self.resolvedSession().evaluate(
                inner, onlyRules: rules, secretPaths: secretPaths,
                patternBudget: PatternBudget(hardDeadline: JudgeOffload.hookDeadline))
        }
    }
}
