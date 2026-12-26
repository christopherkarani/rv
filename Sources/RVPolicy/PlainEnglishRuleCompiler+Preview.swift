import RVDomain

extension PlainEnglishRuleCompiler {
    // MARK: Preview

    /// What a rule covers, in the words its preview uses. One describer
    /// for grammar and model rules, so a preview never just repeats the
    /// sentence it was drafted from.
    static func describe(_ predicate: PolicyPredicate) -> String {
        switch predicate {
        case .gitPush(let force, let branch):
            let target = branch.map(DisplayedText.field) ?? "any branch"
            switch force {
            case .exactly(.force): return "force-push to \(target)"
            case .exactly(.forceWithLease): return "git push --force-with-lease to \(target) (not plain --force)"
            case .exactly(.none): return "git push without force to \(target)"
            case .any: return "git push to \(target), forced or not"
            }
        case .gitReset(let mode):
            return mode.map { "git reset --\($0.rawValue)" } ?? "every git reset"
        case .gitClean(let force, let directories):
            if force == nil, directories == nil { return "every git clean" }
            var letters = ""
            if force == true { letters += "f" }
            if directories == true { letters += "d" }
            var text = letters.isEmpty ? "git clean" : "git clean -\(letters)"
            if force == false { text += " without -f" }
            if directories == false { text += " without -d" }
            return force == nil || directories == nil ? text + ", with or without other flags" : text
        case .gitDiscardWorktree(let pathspec):
            return pathspec.map { "discarding uncommitted changes to \(DisplayedText.field($0))" }
                ?? "discarding uncommitted changes"
        case .filesystemDelete(let recursive, let force):
            switch (recursive, force) {
            case (nil, nil): return "deleting files"
            case (true, nil): return "rm -r, with or without -f"
            case (nil, true): return "rm -f, with or without -r"
            case (true, true): return "rm -rf"
            default:
                var text = "rm"
                if recursive == true { text += " -r" }
                if force == true { text += " -f" }
                if recursive == false { text += " without -r" }
                if force == false { text += " without -f" }
                return text
            }
        case .filesystemMove:
            return "moving files"
        case .command(let words):
            return DisplayedText.field(words.joined(separator: " "))
        }
    }

    /// A rule a model drafted, put through the grammar's checks and its
    /// preview builder: the same branch rules and the same normalized
    /// sentence, never the model's own title.
    static func reviewed(_ preview: TypedRulePreview, english: String) -> Draft {
        let rule = preview.rule
        if let mismatch = disagreement(rule, english: english) {
            return .refused(.uncompilable, reason: "can't read this sentence for sure: \(mismatch); "
                + "say it like \"never force-push to main\"")
        }
        let draft: Draft
        if case .gitPush(let force, let branch) = rule.predicate {
            draft = pushDraft(force: force, branch: branch, verdict: rule.verdict, english: rule.english ?? english)
        } else {
            draft = .rule(TypedRulePreview(
                sentence: sentence(rule.verdict, describe(rule.predicate)), rule: rule, allowedToSave: true))
        }
        guard case .rule(let checked) = draft else { return draft }
        return .rule(TypedRulePreview(
            sentence: checked.sentence, rule: checked.rule,
            allowedToSave: checked.allowedToSave && preview.allowedToSave))
    }

    private static let denyCues: Set<String> = [
        "never", "not", "no", "t", "dont", "cannot", "block", "stop", "forbid", "prevent", "deny", "disallow",
        "prohibit", "refuse", "nobody", "mustn", "shouldn", "forbidden",
    ]
    private static let askCues: Set<String> = ["ask", "confirm", "approval", "approve", "check"]
    private static let allowCues: Set<String> = [
        "fine", "ok", "okay", "may", "can", "allow", "allowed", "permit", "permitted", "free", "alright", "sure",
        "let",
    ]

    /// Where a model's rule says something the sentence does not, or nil
    /// when the words back every field: the verdict, git push, the force
    /// kind and the branch. A model is free to read loosely; the rule it
    /// drafts is not.
    static func disagreement(_ rule: PolicyDocumentRule, english: String) -> String? {
        let tokens = Self.words(english)
        let keys = Set(tokens.map(\.key))
        guard case .gitPush(let force, let branch) = rule.predicate else {
            return "a model draft can only be a git push rule"
        }
        guard keys.contains("push") else { return "the sentence doesn't say push" }

        let expected: TypedRuleVerdict?
        if keys.contains(where: askCues.contains) {
            expected = .ask
        } else if keys.contains(where: denyCues.contains) {
            expected = .deny
        } else if keys.contains(where: allowCues.contains) {
            expected = .allow
        } else {
            expected = nil
        }
        guard let expected else { return "it doesn't say never, ask before, or allow" }
        guard rule.verdict == expected else {
            return "it reads as \(expected.rawValue), and the draft was \(rule.verdict.rawValue)"
        }

        let wantForce: GitPushForceConstraint
        if keys.contains("lease") || keys.contains("--force-with-lease") {
            wantForce = .exactly(.forceWithLease)
        } else if keys.contains("force") || keys.contains("-f") || keys.contains("--force") {
            wantForce = .exactly(.force)
        } else {
            wantForce = .any
        }
        guard force == wantForce else {
            return "it says \(forceWords(wantForce)), and the draft was \(forceWords(force))"
        }

        if let branch {
            let target = branchName(branch)
            guard tokens.contains(where: { $0.text == branch || branchName($0.text) == target }) else {
                return "it doesn't name the branch \(DisplayedText.field(branch))"
            }
        } else {
            let list = tokens.map(\.key)
            let saysEvery = list.indices.dropLast().contains { everyBranch.contains(list[$0]) && list[$0 + 1] == "branch" }
            guard saysEvery else { return "the draft covers every branch, and the sentence doesn't say so" }
        }
        return nil
    }

    private static func forceWords(_ force: GitPushForceConstraint) -> String {
        switch force {
        case .exactly(.force): return "force-push"
        case .exactly(.forceWithLease): return "--force-with-lease"
        case .exactly(.none): return "push without force"
        case .any: return "any push, forced or not"
        }
    }

    static func sentence(_ verdict: TypedRuleVerdict, _ thing: String) -> String {
        switch verdict {
        case .deny: return "Always block \(thing)"
        case .ask: return "Ask before \(thing)"
        case .allow: return "Always allow \(thing)"
        }
    }

    static func preview(
        _ predicate: PolicyPredicate, pack: PackID, name: String, verdict: TypedRuleVerdict, english: String
    ) -> Draft {
        .rule(TypedRulePreview(
            sentence: sentence(verdict, describe(predicate)),
            rule: PolicyDocumentRule(
                id: RuleID(pack: pack, pattern: "\(name)-\(verdict.rawValue)"),
                verdict: verdict,
                predicate: predicate,
                english: english
            ),
            allowedToSave: true
        ))
    }
}
