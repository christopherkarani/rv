import RVPresentation

/// Help pages for `rv check`, `rv prompt`, `rv news`, `rv week` and `rv tune`.
extension HelpCatalog {
    static let check = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv check \"cmd\" \"cmd\" …", description: "What rv would do with each step, in order"),
                HelpRow(name: "rv check < plan.txt", description: "One command per line; blank lines and # comments are skipped"),
                HelpRow(name: "--host claude", description: "Check as that agent's hook would, in its own guard mode"),
                HelpRow(name: "--json", description: "rv.check.v1: each step's outcome, rule and reason"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "read-only", description: "Each step is checked like rv why: nothing is approved, spent or written, and rvd is not asked"),
                HelpRow(name: "approves nothing", description: "A step that needs a person still needs one when the agent runs it"),
                HelpRow(name: "exit", description: "0 when nothing needs a person (watch-mode would-stops still run), 1 otherwise, 64 for bad input"),
                HelpRow(name: "one at a time", description: "Each step is checked on its own, from this folder: a cd in step 1 does not move step 2"),
            ]),
        ],
        examples: ["rv check \"npm test\" \"git push --force origin main\""]
    )

    static let prompt = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv prompt", description: "◆ guarding · ◐ 2 watching, 2 would-stops today · ⏺ claude waiting · ✕ claude off · ✕ rv down"),
                HelpRow(name: "rv prompt --shell zsh", description: "Coloured, wrapped in %{ %} for PROMPT (bash: \\[ \\] for PS1)"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "read-only", description: "Reads the guard mode, the pending requests and today's denial rows; sends rvd only a hello"),
                HelpRow(name: "fast", description: "Waits at most 30 ms for rvd, then shows ◆? (not known) instead of guessing; always exits 0"),
            ]),
        ],
        examples: [
            "PROMPT='%~ $(rv prompt --shell zsh) %# '",
            "PS1='\\w $(rv prompt --shell bash) \\$ '",
        ]
    )

    static let review = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv review on", description: "When Claude finishes the code for a task in a box, Opus 5.5 reviews the whole change and Claude fixes what it finds"),
                HelpRow(name: "rv review off", description: "Turn it off"),
                HelpRow(name: "rv review", description: "Whether it is on"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "from the next box", description: "Boxes already open keep running as they are"),
                HelpRow(name: ".rv/review.md", description: "What to check in this project, read as it was when the box started"),
                HelpRow(name: "your Claude plan", description: "The review runs in the box on Claude's sign-in there"),
            ]),
        ]
    )

    static let news = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv news", description: "This rv's highlights, and your last 7 days: commands checked, stopped, watched"),
                HelpRow(name: "--json", description: "rv.news.v1"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "read-only", description: "Reads the decision log and the audit log on this Mac; never writes them, never asks rvd or the network"),
                HelpRow(name: "commands checked", description: "Needs an rvd that keeps the decision log"),
            ]),
        ]
    )

    static let week = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv log --week", description: "Your last 7 days: commands checked, times rv stepped in, one habit worth a rule"),
                HelpRow(name: "rv log --week --card", description: "Also save it as an image: rv-week-<day>.svg in this folder (owner-only), never over a file"),
                HelpRow(name: "--json", description: "rv.week.v1; a line rv cannot count is null"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "read-only", description: "Reads the decision log (or the audit log) on this Mac; never asks rvd or the network"),
                HelpRow(name: "honest", description: "A line rv cannot count is left out; judge notes in shadow are not counted"),
                HelpRow(name: "old name", description: "rv week still works and prints the same"),
                HelpRow(name: "Mondays", description: "Opt in: \"week\": {\"recap\": true} in ~/.config/rv/config.json, and bare rv points here on Mondays"),
            ]),
        ]
    )

    static let tune = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv tune", description: "Five of this week's judge calls: answer y if rv was right to worry, n if not"),
                HelpRow(name: "--json", description: "rv.tune.v1: the calls it would ask about, read-only"),
                HelpRow(name: "--export", description: "Your answers as Laya eval corpus rows, one JSON object per line"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "changes nothing", description: "Answers are training data for the judge's next retrain; the judge's mode, thresholds, rules and packs stay as they are"),
                HelpRow(name: "you, at a terminal", description: "Answers steer the judge, so an agent's rv tune is stopped; --json and --export only read"),
                HelpRow(name: "kept", description: "Owner-only in ~/.config/rv/tune/labels.jsonl, commands redacted as in the decision log; never sent anywhere"),
                HelpRow(name: "which calls", description: "Ones you unlocked first, then ones the judge keeps flagging, then its least sure scores; each command once"),
            ]),
        ],
        examples: ["rv tune", "rv tune --export > tune-labels.jsonl"]
    )
}
