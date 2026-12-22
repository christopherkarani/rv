import RVPresentation

extension HelpCatalog {
    /// The full list: `rv packs` opens it, `rv packs aws` searches it.
    static let packs = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv packs", description: "Every tool rv has a pack for: type to search, Tab marks, Enter turns on"),
                HelpRow(name: "rv packs <tool or command>", description: "Find one: aws, database, \"drop table\""),
                HelpRow(name: "rv packs [--enabled] [--category <c>] [--verbose] [--json]", description: "The packs by id"),
                HelpRow(name: "rv packs enable <pack>"),
                HelpRow(name: "rv packs disable <pack> [--propose]", description: "Asks the owner; off a terminal or with --propose, files a proposal"),
                HelpRow(name: "rv packs info <pack>"),
                HelpRow(name: "rv packs test <pack|file.json>"),
                HelpRow(name: "rv packs new <name>", description: "Start your own pack in ~/.config/rv/packs"),
            ]),
        ],
        examples: [
            "rv packs",
            "rv packs \"delete bucket\"",
            "rv packs enable core.git",
            "rv packs test database.redis",
        ]
    )

    /// What is on, and one tool or sentence at a time.
    static let protect = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv protect", description: "What rv is protecting, and tools on this Mac it could"),
                HelpRow(name: "rv packs", description: "Every tool rv can protect, searchable"),
                HelpRow(name: "rv protect <tool>", description: "Protect a tool; asks nobody, then proves it with a test stop"),
                HelpRow(name: "rv protect <tool> --details", description: "Every command a tool's protection stops"),
                HelpRow(name: "rv protect <tool> off", description: "Stop protecting it; you only, with Touch ID or your password"),
                HelpRow(name: "rv protect \"<sentence>\"", description: "A rule in plain words; only ever stricter (was rv rule)"),
                HelpRow(name: "rv protect \"<sentence>\" off", description: "Take your rule back; you only, with Touch ID"),
            ]),
        ],
        examples: [
            "rv protect",
            "rv protect terraform",
            "rv protect \"never force-push to main\"",
        ]
    )
}
