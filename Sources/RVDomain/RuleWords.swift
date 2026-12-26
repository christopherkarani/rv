/// A rule id in rv's words: what the agent tried, never the rule's id or
/// the agent's shell. rv term's rows and rv log share one table, so a stop
/// reads the same everywhere.
public enum RuleWords {
    public static func words(rule: String) -> String {
        let parts = rule.split(separator: ":", maxSplits: 1).map(String.init)
        var pattern = parts.last ?? rule
        // `rv.indeterminate/selfProtection`: the reason after the slash.
        if let slash = pattern.lastIndex(of: "/") { pattern = String(pattern[pattern.index(after: slash)...]) }
        switch pattern {
        case "selfProtection": return "changing rv itself"
        case "unresolvedInvocation": return "a command rv can't trace"
        case "inlineProgramNeedsJudge": return "a program rv can't read"
        case "packageScriptUnresolved": return "a script rv can't follow"
        case "budgetExhausted": return "too slow to check"
        case "secretSearchUnfinished": return "a search too big to check"
        case "commandTooLarge": return "too large to check"
        case "corePacksUnavailable": return "rv's rules didn't load"
        case "unanalyzable": return "a command rv can't see into"
        default: break
        }
        if pattern.contains("rv-config") || pattern.contains("rv-settings") { return "reading rv's own settings" }
        if pattern.contains("mcp") { return "changing MCP settings" }
        let pack = parts.count == 2 ? parts[0] : ""
        switch pattern {
        case "out-of-repo-write": return "outside this project"
        case "out-of-repo-read": return "reads outside this project"
        case "working-tree-discard": return "losing uncommitted work"
        case "remote-shared-branch-mutation": return "rewriting a shared branch"
        case "remote-branch-mutation": return "changing a remote branch"
        case "protected-path-mutation": return "changing a protected file"
        case "unresolved-path": return "a path rv can't resolve"
        case "forbidden-http-destination": return "reaching a blocked address"
        case "nested-agent-bypass": return "an agent with prompts off"
        case "nested-agent-without-rv": return "an agent without rv"
        case "waiting-shell": return "a shell rv can't check"
        case "secret-request-approval": return "asking for a secret"
        case "laya-block", "laya-review": return "the judge called it risky"
        case "not-read": return "the judge didn't read it"
        case "reset-hard": return "rewriting git history"
        case "clean-force": return "deleting untracked files"
        case "branch-force-delete": return "deleting or resetting a branch"
        default: break
        }
        if RuleEffect.of(RuleID(pack: PackID(unchecked: pack), pattern: pattern)).contains(.forcePush) {
            return "force-pushing"
        }
        if pack.contains("secret") { return "touching a secret" }
        if pack.hasPrefix("containers.") {
            if pattern == "rm-force" { return "removing containers" }
            if pattern == "rmi-force" { return "removing images" }
            if pattern == "rm-volumes" { return "removing containers and their data" }
        }
        if pattern.hasPrefix("rm") { return "deleting files" }
        if pattern.isEmpty { return "a risky command" }
        return plain(pattern)
    }
}

extension RuleWords {
    /// A rule id as words: `cloud-cli-delete` and `cloudCliDelete` both
    /// read "cloud cli delete", never as an id.
    public static func plain(_ id: String) -> String {
        var out = ""
        for char in id {
            if char == "-" || char == "_" || char == "." {
                out.append(" ")
            } else if char.isUppercase, !out.isEmpty, out.last != " " {
                out.append(" ")
                out.append(contentsOf: char.lowercased())
            } else {
                out.append(contentsOf: char.lowercased())
            }
        }
        return out
    }
}
