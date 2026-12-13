import RVDomain
import RVEngine

/// An agent starting another agent with that agent's permission prompts
/// turned off. rv's hooks still run in the nested agent, but there an ask
/// has no person to answer it, so the nested agent would get the looser
/// no-prompt routing (run with a way back) the parent never had. The
/// launch itself is the ask instead: the parent's person approves it in
/// the parent's own prompt, and on an agent with no prompt it stops.
///
/// Read lexically, from every chained segment and every shell payload
/// (`bash -c '…'`); a false match only asks, it never allows.
enum NestedAgentLaunch {
    static let deny = Deny(
        ruleID: BuiltinRule.nestedAgentBypass.ruleID,
        reason: "This starts another agent with its permission prompts off."
    )

    /// `result`, or the nested-agent ask when the command launches an
    /// agent with its prompts off. A deny or an unfinished evaluation is
    /// kept: it already stops.
    static func tighten(_ result: EvaluationResult, command: ShellCommand) -> EvaluationResult {
        guard case .allow = result.decision, launchesUnprompted(command.rawValue) else { return result }
        return VerdictFloor.hold(result, EvaluationResult(
            outcome: .deny(deny, matched: nil),
            matchingView: result.matchingView,
            analysis: result.analysis,
            boundReview: .mandatoryHuman(deny)
        ))
    }

    static func launchesUnprompted(_ command: String) -> Bool {
        let texts = [command] + ObserveShellPayloads.payloads(command)
        return texts.flatMap { shellChainSegments($0) }.contains { segment in
            unprompted(words(segment))
        }
    }

    /// One simple command's words: an agent program, then a flag that
    /// turns its prompts off.
    private static func unprompted(_ words: [String]) -> Bool {
        guard let index = words.firstIndex(where: { agentPrograms.contains(program($0)) }) else { return false }
        let args = Array(words[(index + 1)...])
        for (offset, arg) in args.enumerated() {
            if bypassFlags.contains(arg) { return true }
            let next = offset + 1 < args.count ? args[offset + 1] : nil
            for (flag, value) in bypassValues {
                if arg == flag, next == value { return true }
                if arg == flag + "=" + value { return true }
            }
        }
        return false
    }

    private static let agentPrograms: Set<String> = ["claude", "codex"]

    private static let bypassFlags: Set<String> = [
        "--dangerously-skip-permissions",
        "--dangerously-bypass-approvals-and-sandbox",
        "--yolo",
    ]

    private static let bypassValues: [(String, String)] = [
        ("--permission-mode", "bypassPermissions"),
        ("--ask-for-approval", "never"),
        ("-a", "never"),
    ]

    private static func program(_ word: String) -> String {
        String(word.split(separator: "/").last ?? Substring(word))
    }

    /// The shell words of one simple command, quotes resolved: quoted text
    /// stays one word, so `git commit -m "document codex --yolo"` names no
    /// agent.
    private static func words(_ segment: String) -> [String] {
        ShellPipeline.tokenize(segment).map(\.lexeme)
    }
}
