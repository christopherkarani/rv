import RVPresentation

extension HelpCatalog {
    /// The new version rehearses on this Mac's last week before it switches.
    static let upgrade = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv upgrade"),
            ]),
            HelpSection(heading: "What happens", rows: [
                HelpRow(name: "Rehearsal", description: "The new version answers your last 7 days of commands first"),
                HelpRow(name: "Never weaker", description: "If a core stop would get through, nothing switches"),
            ]),
        ],
        nextHeading: "",
        next: [
            HelpNextItem(command: Upgrade.installCommand, description: "Get the newest version"),
        ]
    )

    /// No Example — uninstall is destructive if pasted blindly.
    static let uninstall = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv uninstall [--remove-models] [--purge]"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--remove-models", description: "Also delete the judge weights in ~/.config/rv/models"),
                HelpRow(name: "--purge", description: "Also delete rv's data and the secret values it stored"),
            ]),
        ],
        nextHeading: "After uninstall",
        next: [
            HelpNextItem(command: "rv setup", description: "Re-wire hosts later"),
            HelpNextItem(command: "rv help", description: "All commands"),
        ]
    )
}
