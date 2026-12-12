import RVDomain

/// rv 0.4.0 has one posture (launch defaults, item 2). `rv watch <agent>`,
/// bare `rv watch` and bare `rv guard` still parse, so old scripts run,
/// but no help page lists them: each prints one line and changes nothing.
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
        "rv: watch mode is gone, so nothing changed. To loosen rv for a while: rv pause 10m, 30m or 1h\n"
    /// Bare `rv guard`: every agent rv wired is guarded.
    public static let guardLine =
        "rv: every agent rv wired is already guarded. rv host lists them.\n"

    /// The line and exit code for the words typed after `rv`, or nil when
    /// they are not a retired spelling.
    public static func answer(_ typed: [String]) -> (text: String, code: Int32)? {
        guard let first = typed.first else { return nil }
        if first == CommandVocabulary.Alias.watch.rawValue { return (watchLine, 0) }
        if first == CommandVocabulary.Alias.guard.rawValue,
           typed.dropFirst().allSatisfy({ $0.hasPrefix("-") && $0 != "-h" && $0 != "--help" }) {
            return (guardLine, 0)
        }
        return nil
    }
}
