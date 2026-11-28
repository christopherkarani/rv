import RVDomain
import RVPresentation

extension HelpCatalog {
    /// `rv keys --help`.
    static let keys = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv keys [--json] [--robot] [--plain] [--no-color]"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "health", description: "From the calls rv's gateway logged in the last 30 days (rv audit --kind secret.use). Nothing is checked live, and no value is read or shown"),
                HelpRow(name: "who", description: "The agent, or the rv run command, that made the last call"),
                HelpRow(name: "calls", description: "Calls in the last 7 days"),
                HelpRow(name: "needs you", description: "✕ its upstream rejected the last call (401, 403) or it expired; ◐ a call its rules refused in the last day and still refuse, or it expires within a week"),
                HelpRow(name: "next", description: "The last line is the command that fixes the first thing that needs you"),
            ]),
        ],
        examples: ["rv keys", "rv keys --json"]
    )
}
