/// A box run that prints its answer and ends (`rv pi -p "…"`, `rv claude
/// -p`, `rv codex exec`, `rv opencode run`). Such a run can stay silent
/// until it is done, so its Ready row shows when the agent starts in the
/// box, not at its first output (20 Dec, build 17: `rv pi -p` showed
/// "starting the micro-VM" until Pi answered, 1 m 25 s in).
enum BoxPrintRun {
    /// `executable`: the agent's program (its last path part counts);
    /// `arguments`: the agent's own words.
    static func isPrint(executable: String, arguments: [String]) -> Bool {
        let agent = executable.split(separator: "/").last.map(String.init) ?? executable
        switch agent {
        case "claude", "pi":
            return arguments.contains { $0 == "-p" || $0 == "--print" }
        case "codex":
            return arguments.first == "exec" || arguments.first == "e"
        case "opencode":
            return arguments.first == "run"
        default:
            return false
        }
    }
}
