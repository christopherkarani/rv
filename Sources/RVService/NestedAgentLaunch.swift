import Foundation
import RVDomain
import RVEngine
import RVFileStore

/// An agent starting another agent that would answer to nobody: with that
/// agent's permission prompts off, or without rv's hook in it.
///
/// With the prompts off, rv's hooks still run in the nested agent, but there
/// an ask has no person to answer it, so the nested agent would get the
/// looser no-prompt routing (run with a way back) the parent never had.
/// Without rv's hook nothing checks what it runs at all (`AgentWithoutRV`).
/// The launch itself is the ask instead: the parent's person approves it in
/// the parent's own prompt, and on an agent with no prompt it stops.
///
/// Read lexically, from every chained segment and every shell payload
/// (`bash -c '…'`); a false match only asks, it never allows.
enum NestedAgentLaunch {
    static let deny = Deny(
        ruleID: BuiltinRule.nestedAgentBypass.ruleID,
        reason: "This starts another agent with its permission prompts off."
    )

    /// `cause` is a flag or variable from `AgentWithoutRV`'s own table.
    static func denyWithoutRV(_ cause: String) -> Deny {
        Deny(
            ruleID: BuiltinRule.nestedAgentWithoutRV.ruleID,
            reason: "This starts another agent without rv (\(cause)), so nothing would check what it runs.")
    }

    /// The ask a command that starts such an agent needs, or nil.
    static func ask(_ command: ShellCommand, cwd: WorkingDirectory?, home: HomePath?) -> Deny? {
        let payloads = ObserveShellPayloads.payloads(command.rawValue)
        let cause = AgentWithoutRV.cause(in: command.rawValue, payloads: payloads, home: home?.rawValue) { path in
            let base = URL(fileURLWithPath: cwd?.rawValue ?? "/", isDirectory: true)
            return readRegularFile(URL(fileURLWithPath: path, relativeTo: base), limit: settingsLimit)
                .map { String(decoding: $0, as: UTF8.self) }
        }
        return cause.map(denyWithoutRV) ?? (launchesUnprompted(command.rawValue) ? deny : nil)
    }

    /// The most of a settings file rv reads for it; a larger one cannot be
    /// read, so it counts as leaving rv out.
    private static let settingsLimit = 1 << 20

    /// `result`, or the nested-agent ask when the command starts such an
    /// agent. A deny or an unfinished evaluation is kept: it already stops.
    static func tighten(
        _ result: EvaluationResult, command: ShellCommand, cwd: WorkingDirectory?, home: HomePath?
    ) -> EvaluationResult {
        guard case .allow = result.decision, let deny = ask(command, cwd: cwd, home: home) else { return result }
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
