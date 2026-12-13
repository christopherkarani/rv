import RVDomain

/// What runs inside `$( )`, backticks and `<( )` / `>( )`, judged as a
/// command of its own.
///
/// The pattern packs already scan a substitution's text inside the outer
/// command, but the semantic analyzers (filesystem, git, unwrap, secrets)
/// read one command line at a time and never see a body: `echo "$( true;
/// bash -c 'rm -r ~' )"` hid the delete. Bash runs each body before the
/// outer command, with the same working directory and environment, so the
/// door's verdict on the body is a verdict on the command.
extension ShellPipeline {
    /// The text of each substitution body bash runs for `command`, outer
    /// bodies only (a body's own substitutions are judged with it). The
    /// body's source text when it reads back as the parsed body; otherwise
    /// (a backtick body with escapes, heredoc bodies past its last
    /// command) its canonical rendering.
    public static func substitutionBodies(of command: String) -> [String] {
        guard command.contains("$(") || command.contains("`") || command.contains("(") else { return [] }
        let utf8 = Array(command.utf8)
        let parse = ShellSyntax.parse(command)
        var bodies: [String] = []
        for body in parse.script.substitutionBodies where body.lists.isEmpty == false {
            let rendered = ShellSyntax.render(body)
            let spans = body.topLevelCommands.map(\.span.utf8)
            if let first = spans.map(\.lowerBound).min(), let last = spans.map(\.upperBound).max(),
               first < last, last <= utf8.count
            {
                let source = String(decoding: utf8[first..<last], as: UTF8.self)
                if ShellSyntax.render(ShellSyntax.parse(source).script) == rendered {
                    bodies.append(source)
                    continue
                }
            }
            bodies.append(rendered)
        }
        return bodies
    }
}

/// The door's verdict with every substitution body folded in: when the door
/// allows `command` and it judges a body as anything but allow (a deny, or
/// an indeterminate such as self-protection or a spent pattern budget),
/// that verdict stands, reported against the written command's matching
/// view, which stays the grant key. `judge` is the whole door, so a body's
/// own substitutions and resolved spellings are judged too. Only tightens.
func judgingSubstitutions(
    _ written: EvaluationResult,
    command: ShellCommand,
    judge: (ShellCommand) -> EvaluationResult
) -> EvaluationResult {
    guard written.outcome.decision == .allow else { return written }
    for body in ShellPipeline.substitutionBodies(of: command.rawValue) {
        var inner = judge(ShellCommand(rawValue: body))
        guard inner.outcome.decision != .allow else { continue }
        inner.matchingView = written.matchingView
        return inner
    }
    return written
}
