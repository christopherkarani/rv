import RVDomain

/// What runs inside `$( )`, backticks and `<( )` / `>( )`, judged as a
/// command of its own.
///
/// The pattern packs already scan a substitution's text inside the outer
/// command, but the semantic analyzers (filesystem, git, unwrap, secrets)
/// read one command line at a time and never see a body: `echo "$( true;
/// bash -c 'rm -r ~' )"` hid the delete. Bash runs each body before the
/// outer command, in the shell's working directory and with its variables
/// at that point, so the door's verdict on the body (after the directory
/// changes and plain assignments that run before it) is a verdict on the
/// command.
extension ShellPipeline {
    /// The text to judge for each substitution body bash runs for
    /// `command`, outer bodies only (a body's own substitutions are judged
    /// with it), in order. Each is the body's source text when it reads
    /// back as the parsed body, otherwise (a backtick body with escapes,
    /// heredoc bodies past its last command) its canonical rendering, led
    /// by every earlier top-level `cd`, `pushd`, `popd` and plain
    /// assignment (`setsContext`), one per line, since those run first and
    /// the body sees their effect. Nil when the parse stopped at its
    /// nesting cap, so a body past it could be missing.
    public static func substitutionBodies(of command: String) -> [String]? {
        guard mayHoldSubstitution(command) else { return [] }
        let utf8 = Array(command.utf8)
        let parse = ShellSyntax.parse(command)
        if case .partial(let sites) = parse.coverage, sites.contains(where: { $0.site == .limit }) { return nil }
        func source(_ span: Range<Int>) -> String? {
            span.lowerBound < span.upperBound && span.upperBound <= utf8.count
                ? String(decoding: utf8[span], as: UTF8.self) : nil
        }
        var context: [String] = []
        var bodies: [String] = []
        for list in parse.script.lists {
            for pipeline in list.pipelines {
                for command in pipeline.commands {
                    for body in command.substitutionBodies where body.lists.isEmpty == false {
                        bodies.append((context + [text(of: body, source: source)]).joined(separator: "\n"))
                    }
                }
                // A pipeline member or a background list runs in a subshell
                // and changes nothing for what follows.
                guard pipeline.commands.count == 1, list.background == false,
                      case .simple(let simple) = pipeline.commands[0], setsContext(simple),
                      let text = source(simple.span.utf8)
                else { continue }
                context.append(text)
            }
        }
        return bodies
    }

    private static func mayHoldSubstitution(_ command: String) -> Bool {
        command.contains("$(") || command.contains("`") || command.contains("<(") || command.contains(">(")
    }

    private static func text(of body: ShellSyntax.Script, source: (Range<Int>) -> String?) -> String {
        let rendered = ShellSyntax.render(body)
        let spans = body.topLevelCommands.map(\.span.utf8)
        if let first = spans.map(\.lowerBound).min(), let last = spans.map(\.upperBound).max(),
           let text = source(first..<last), ShellSyntax.render(ShellSyntax.parse(text).script) == rendered
        {
            return text
        }
        return rendered
    }

    /// `cd`, `pushd` and `popd` move the shell; a command of assignments
    /// alone sets its variables. Both carry into a later body. An
    /// assignment from a substitution is left out: each later body would
    /// judge it again, and without it the body reads the variable as
    /// unknown, which only tightens.
    private static func setsContext(_ simple: ShellSyntax.SimpleCommand) -> Bool {
        guard let head = simple.head else {
            return simple.assignments.isEmpty == false
                && ShellSyntax.Command.simple(simple).substitutionBodies.isEmpty
        }
        return ["cd", "pushd", "popd"].contains(head.staticText)
    }
}

/// The most hidden commands one evaluation judges, resolved spellings and
/// substitution bodies and dynamic-head readings together, nested ones
/// included. Past it the evaluation is indeterminate (`budgetExhausted`),
/// never allow.
public struct HiddenCommandBudget: Sendable {
    public static let judgements = 64
    private var remaining = HiddenCommandBudget.judgements

    public init() {}

    /// Spends one judgement; false once none are left.
    public mutating func spend() -> Bool {
        guard remaining > 0 else { return false }
        remaining -= 1
        return true
    }

    /// The verdict once the budget is spent.
    public static func spent(_ command: ShellCommand) -> EvaluationResult {
        EvaluationResult(
            outcome: .indeterminate(.budgetExhausted), matchingView: Normalize.matchingView(of: command))
    }
}

/// The door's verdict with the commands it hides folded in: `pu\sh` is
/// judged as `push` too, and what runs inside `$( )`, backticks and
/// `<( )` is judged as a command of its own. Only an allow is
/// reconsidered, and only a verdict that stops replaces it, reported
/// against the written command's matching view, which stays the grant
/// key. `judge` is the whole door including this step (a caller spends a
/// `HiddenCommandBudget` in it), so a body's own bodies and spellings are
/// judged too.
public func judgingHiddenCommands(
    _ written: EvaluationResult,
    command: ShellCommand,
    door: (ShellCommand) -> EvaluationResult,
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult {
    func judged(_ hidden: ShellCommand) -> EvaluationResult {
        var result = judge(hidden)
        result.judgedText = result.judgedText ?? hidden
        return result
    }
    let headed = judgingDynamicHeads(written, command: command, door: door)
    let spelled = resolvingSpellings(headed, command: command) { resolved in
        // A reading that spells the written text again is that text.
        resolved == command ? headed : judged(resolved)
    }
    return judgingSubstitutions(spelled, command: command, judge: judged)
}

/// `door`'s verdict on `request` with every command it hides judged by
/// `door` too, recursively, within one `HiddenCommandBudget` that each
/// dynamic-head reading spends from as well.
public func judgingHiddenCommands(
    _ request: EvaluationRequest,
    door: (EvaluationRequest) -> EvaluationResult
) -> EvaluationResult {
    var hidden = HiddenCommandBudget()
    func full(_ request: EvaluationRequest) -> EvaluationResult {
        judgingHiddenCommands(
            door(request), command: request.command,
            // A reading's own bodies and spellings are judged too
            // (`$SHELL -c 'echo "$(cp a /etc/x)"'` read as bash).
            door: { reading in
                guard hidden.spend() else { return HiddenCommandBudget.spent(reading) }
                var next = request
                next.command = reading
                return full(next)
            },
            judge: { inner in
                guard hidden.spend() else { return HiddenCommandBudget.spent(inner) }
                var next = request
                next.command = inner
                return full(next)
            })
    }
    return full(request)
}

/// When the door allows `command` and judges one of its substitution
/// bodies as anything but allow (a deny, or an indeterminate such as
/// self-protection or a spent budget), that verdict stands. With more
/// than one such body, the strongest stands (`stopStrength`), and when
/// that is a deny the bodies that stop are judged once more as one
/// script, one per line: a later reader that may let one deny through
/// (the lean cut rules read `judgedText`) then sees every body that
/// stops, not only the first (`strongestStop`).
func judgingSubstitutions(
    _ written: EvaluationResult,
    command: ShellCommand,
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult {
    guard written.outcome.decision == .allow else { return written }
    guard let bodies = ShellPipeline.substitutionBodies(of: command.rawValue) else {
        return EvaluationResult(outcome: .indeterminate(.unresolvedInvocation), matchingView: written.matchingView)
    }
    let stops = bodies.map { ($0, judge(ShellCommand(rawValue: $0))) }
    guard var strongest = strongestStop(of: stops, judge: judge) else { return written }
    strongest.matchingView = written.matchingView
    return strongest
}

/// The strongest of the verdicts that stop (`stopStrength`), or nil when
/// all allow. When it is a deny and more than one stops, the texts that
/// stop are judged once more as one script, one per line: a later reader
/// that may let one deny through (the lean cut rules read `judgedText`)
/// then sees every one, not only the first. A weaker joint verdict never
/// replaces the strongest.
func strongestStop(
    of verdicts: [(text: String, result: EvaluationResult)],
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult? {
    let stops = verdicts.filter { $0.result.decision != .allow }
    guard var strongest = stops.map(\.result).max(by: { stopStrength($0) < stopStrength($1) }) else { return nil }
    if stops.count > 1, case .deny = strongest.decision {
        let together = judge(ShellCommand(rawValue: stops.map(\.text).joined(separator: "\n")))
        if stopStrength(together) >= stopStrength(strongest) { strongest = together }
    }
    return strongest
}

/// How hard a verdict stops: an indeterminate no reader lifts, then a
/// pinned deny (a secret read, a protected path, a builtin action deny, a
/// bound review) no grant lifts, then a deny a person may unlock. Allow
/// is 0.
private func stopStrength(_ result: EvaluationResult) -> Int {
    switch result.decision {
    case .allow: 0
    case .deny: HookAuthorization.isPinned(result) ? 2 : 1
    case .indeterminate: 3
    }
}

/// `dynamicSegmentHeads` of `command` and of every substitution body it
/// runs, nested ones included: a verdict judged on a body names the
/// body's targets, so a cut rule reading the written command must see the
/// body's dynamic heads too.
package func dynamicHeadsWithBodies(_ command: ShellCommand) -> Set<String> {
    var heads = dynamicSegmentHeads(command)
    var pending = ShellPipeline.substitutionBodies(of: command.rawValue) ?? []
    var seen = 0
    while let body = pending.popLast(), seen < HiddenCommandBudget.judgements {
        seen += 1
        heads.formUnion(dynamicSegmentHeads(ShellCommand(rawValue: body)))
        pending += ShellPipeline.substitutionBodies(of: body) ?? []
    }
    return heads
}
