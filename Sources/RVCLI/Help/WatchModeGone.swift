import RVDomain

/// Machine-wide watch mode is gone (launch defaults, item 2). Watching one
/// agent came back as `rv hooks <agent> watch` (Chris, 2026-12-21), so
/// `rv watch <agent>` runs its alias again. Bare `rv watch` and bare
/// `rv guard` print one line and change nothing.
/// `rv guard <agent>` keeps its alias (`rv host mode <agent> block`): it
/// only ever tightens, and wires an agent set off. `rv guard --help` still
/// shows `rv host`'s page.
///
/// Answered here, before the alias table rewrites the words: the table
/// itself is unchanged, so rv's self-protection judges `rv watch claude`
/// from an agent as the `rv host mode claude observe` it always was.
public enum WatchModeGone {
    /// `rv watch …`: no watch mode to set.
    public static let watchLine =
        "Nothing changed: name the agent to watch.\n> For a while: rv hooks codex watch 30m\n"
    /// Bare `rv guard`: every agent rv wired is guarded.
    public static let guardLine =
        "Every agent rv wired is already guarded.\n> See them: rv hooks\n"

    /// The line and exit code for the words typed after `rv`, or nil when
    /// they are not a retired spelling.
    public static func answer(_ typed: [String]) -> (text: String, code: Int32)? {
        guard let first = typed.first else { return nil }
        if first == CommandVocabulary.Alias.watch.rawValue,
           typed.dropFirst().allSatisfy({ $0.hasPrefix("-") && $0 != "-h" && $0 != "--help" }) {
            return (watchLine, 0)
        }
        if first == CommandVocabulary.Alias.guard.rawValue,
           typed.dropFirst().allSatisfy({ $0.hasPrefix("-") && $0 != "-h" && $0 != "--help" }) {
            return (guardLine, 0)
        }
        return nil
    }
}
