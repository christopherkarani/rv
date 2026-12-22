import RVPresentation

extension HelpCatalog {
    static let analytics = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv analytics"),
                HelpRow(name: "rv analytics off"),
                HelpRow(name: "rv analytics on"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "what", description: "Anonymized counts: installs, stops, box starts, which rv commands run. Never commands, paths or keys"),
                HelpRow(name: "off", description: "Takes effect at once; rvd sends nothing more"),
                HelpRow(name: "also", description: "DO_NOT_TRACK=1 or RV_ANALYTICS=0 turns it off too, and analytics.enabled in config.json is the same switch"),
            ]),
        ],
        examples: [
            "rv analytics",
            "rv analytics off",
        ]
    )
}
