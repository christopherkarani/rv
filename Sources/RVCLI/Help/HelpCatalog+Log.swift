import RVPresentation

extension HelpCatalog {
    /// `rv log --help`.
    static let log = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv log [--all]", description: "Today, your week, and each agent run on this Mac: what it ran and what rv stopped"),
                HelpRow(name: "rv log <run> [--all]", description: "One run: its number (rv log 1), last, or its id or the start of it. --all lists its every row"),
                HelpRow(name: "rv log other", description: "Calls that came with no agent run: scripts and tests"),
                HelpRow(name: "rv log [--rule <text>] [--host <host>] [--json] [--robot] [--plain] [--no-color]", description: "The row list, filtered, or as JSON"),
                HelpRow(name: "rv log --week [--card]", description: "Your week: commands checked, where rv stepped in, one habit worth a rule"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--week", description: "The weekly recap instead of the rows; --card also saves it as an image"),
                HelpRow(name: "--all", description: "Every run on the board; with a run, its every row, judge notes too"),
                HelpRow(name: "--rule", description: "Only rules whose id contains this text"),
                HelpRow(name: "--host", description: "Only this agent"),
                HelpRow(name: "--json", description: "The rows shown and the summary counts, as JSON"),
                HelpRow(name: "--robot", description: "Same as --json"),
                HelpRow(name: "--plain", description: "Disable color"),
                HelpRow(name: "--no-color", description: "Disable color"),
            ]),
            HelpSection(heading: "Board", rows: [
                HelpRow(name: "#1", description: "Runs are numbered newest first; rv log 1 opens one"),
                HelpRow(name: "marks", description: "✕ stopped: it did not run. ↶ ran after rv kept a copy (rv undo). ◐ would stop: observe mode let it run. ✓ nothing to say"),
                HelpRow(name: "left out", description: "rv doctor's own checks, and calls with no agent run (rv log other)"),
            ]),
            HelpSection(heading: "Runs (row list)", rows: [
                HelpRow(name: "run", description: "The agent session's id, as short as it can be and still name one run"),
                HelpRow(name: "agent", description: "The host that ran it"),
                HelpRow(name: "age", description: "Since its newest row"),
                HelpRow(name: "stopped", description: "Stops in red; ◐ n would-stops watch mode let run; – none. Rows with no run are listed below the runs"),
            ]),
            HelpSection(heading: "Rows", rows: [
                HelpRow(name: "time", description: "Local time; the day too when it is not today"),
                HelpRow(name: "agent", description: "The host that sent the command"),
                HelpRow(name: "verdict", description: "✕ Stopped: it did not run. ◐ Would stop: watch mode let it run"),
                HelpRow(name: "rule", description: "The rule that matched"),
                HelpRow(name: "command", description: "The command, credentials redacted, from rvd's decision log; the file for a file tool. Without the log, the tool. Cut with … to fit a terminal, whole when piped"),
                HelpRow(name: "code", description: "Names the call: the same code its rv blocks row and decision-log row carry"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "week", description: "rv log --week --json prints the recap as JSON. Its old name, rv week, still works"),
                HelpRow(name: "judge", description: "The judge's notes in shadow fold into one count; --all or --rule core.judge lists them"),
                HelpRow(name: "source", description: "rvd's decision log, the last 7 days, paths with ~ for home. Without it (an older rvd, or decisions.enabled off) the rv blocks ledger, and the summary says commands are not recorded"),
            ]),
        ],
        examples: [
            "rv log",
            "rv log 1",
            "rv log other",
            "rv log --rule core.git",
            "rv log --host claude --all",
            "rv log --json",
            "rv log --week",
        ]
    )
}
