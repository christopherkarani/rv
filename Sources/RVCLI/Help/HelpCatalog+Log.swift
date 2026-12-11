import RVPresentation

extension HelpCatalog {
    /// `rv log --help`.
    static let log = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv log [--all] [--rule <text>] [--host <host>] [--json] [--robot] [--plain] [--no-color]", description: "Every run on this Mac and what rv stopped in it"),
                HelpRow(name: "rv log <run> [--all] [--json]", description: "One run in full: its id from the runs table, or the start of it"),
                HelpRow(name: "rv log --week [--card]", description: "Your week: commands checked, where rv stepped in, one habit worth a rule"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--week", description: "The weekly recap instead of the rows; --card also saves it as an image"),
                HelpRow(name: "--all", description: "Every row, judge notes too (default: the newest 20)"),
                HelpRow(name: "--rule", description: "Only rules whose id contains this text"),
                HelpRow(name: "--host", description: "Only this agent"),
                HelpRow(name: "--json", description: "The rows shown and the summary counts, as JSON"),
                HelpRow(name: "--robot", description: "Same as --json"),
                HelpRow(name: "--plain", description: "Disable color"),
                HelpRow(name: "--no-color", description: "Disable color"),
            ]),
            HelpSection(heading: "Runs", rows: [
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
                HelpRow(name: "code", description: "Names the call: the same code its rv blocks row and decision-log row carry. Not an unlock code"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "week", description: "rv log --week --json prints the recap as JSON. Its old name, rv week, still works"),
                HelpRow(name: "judge", description: "The judge's notes in shadow fold into one count; --all or --rule core.judge lists them"),
                HelpRow(name: "source", description: "rvd's decision log, the last 7 days, paths with ~ for home. Without it (an older rvd, or decisions.enabled off) the rv blocks ledger, and the summary says commands are not recorded"),
            ]),
        ],
        examples: [
            "rv log",
            "rv log cc8a1",
            "rv log --rule core.git",
            "rv log --host claude --all",
            "rv log --json",
            "rv log --week",
        ]
    )
}
