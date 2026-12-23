import RVDomain
import RVPresentation

/// The front door (the five-word cut, Chris 2026-12-10, and the second cut
/// the same night): `rv --help` leads with the box, shows the four everyday
/// words and the nine commands one door down. Everything else still runs
/// and is listed by `rv help all`; nothing was removed, and old names stay
/// aliases (`rule` is `protect` with a sentence, `setup` runs itself on the
/// first `rv claude` and `doctor` offers it).
extension HelpCatalog {
    /// The sentence `rv --help` opens with, and the parser's abstract.
    static let story = "Your agent gets its own computer. You keep yours."

    /// What `rv undo` cannot take back, said wherever undo is promised:
    /// the root help, `rv help undo` and the first boxed start.
    static let undoLimit = "rv undo can't take back pushes, API calls or uploads"

    /// The box words, macOS only today; said only where it is not a Mac.
    static var boxNote: String {
        #if os(macOS)
        "each in its own box, signed in"
        #else
        "each in its own box, signed in (macOS only)"
        #endif
    }

    /// `rv --help`, round two (Chris, 2026-12-11): the version and where
    /// this machine stands in grey, `◆ rv` and the sentence, the agents to
    /// start on one row, the three everyday words, the rest on one grey
    /// line, examples as jobs on one line each, and the way to ask by job.
    static let root = HelpViewModel(
        title: "\(CommandVocabulary.Glyph.rv.rawValue) \(CommandVocabulary.program)",
        blurb: story,
        sections: [
            HelpSection(heading: "Start an agent", rows: [HelpRow(name: "claude  codex  agy  pi  opencode", description: boxNote)]),
            HelpSection(
                heading: "Every day",
                rows: [
                    HelpRow(name: "rv", description: "what's running, and what rv stopped today"),
                    HelpRow(name: "undo", description: "take back the last turn; not pushes, API calls or uploads"),
                    HelpRow(name: "keys", description: "keys your agents use but never see"),
                ]
            ),
            HelpSection(heading: "Also", rows: [
                "log", "why", "protect", "hooks", "mcp", "doctor", "connect", "uninstall", "try",
            ].map { HelpRow(name: $0, description: "") }, compact: true),
        ],
        nextHeading: "",
        next: [
            HelpNextItem(command: "rv claude", description: "Start Claude in this folder"),
            HelpNextItem(command: "rv keys add", description: "Keep the key you just copied"),
            HelpNextItem(command: "rv protect terraform", description: "Never let terraform destroy"),
        ],
        front: true,
        version: "\(CommandVocabulary.program) \(ProductVersion.semver)",
        footer: HelpNextItem(command: "rv help \"undo a delete\"", description: "Ask by job"),
        footerTail: HelpNextItem(command: "rv help all", description: "every command")
    )

    /// `rv help all`: every command a person can type, the hidden ones
    /// too, grouped by the job they do. `hook` and `operator` are for
    /// programs (`UnknownCommand.internalCommands`) and stay off it.
    static let all = HelpViewModel(
        title: "\(CommandVocabulary.Glyph.rv.rawValue) \(CommandVocabulary.program) help all",
        blurb: "Every command. Old names still work.",
        sections: [
            HelpSection(heading: "Run an agent", rows: [
                HelpRow(name: "claude, codex, agy, pi, opencode", description: "An agent in its own box (macOS only)"),
                HelpRow(name: "box, workspace, run", description: "The long spelling; the engine; placeholders"),
                HelpRow(name: "browser", description: "The box's own browser: watch, take over, share a login"),
                HelpRow(name: "review", description: "Opus 5.5 checks a box's finished code"),
            ]),
            HelpSection(heading: "See what happened", rows: [
                HelpRow(name: "rv, term, status", description: "Live view (bare rv), full screen, four lines"),
                HelpRow(name: "log, week, blocks", description: "Every run and what rv stopped; your week (rv log week)"),
                HelpRow(name: "prompt, news", description: "A shell-prompt glyph; what's new"),
            ]),
            HelpSection(heading: "Would rv stop this?", rows: [
                HelpRow(name: "why, test, check, try", description: "Why; the verdict; a whole plan; the demo"),
            ]),
            HelpSection(heading: "Answer or loosen", rows: [
                HelpRow(name: "undo, pause", description: "Put back; an hour off"),
                HelpRow(name: "observe", description: "Stop nothing for a while; log what rv would stop"),
                HelpRow(name: "auto", description: "rv's on-device model also stops risky commands"),
                HelpRow(name: "usage", description: "What agents spent today; a daily line"),
                HelpRow(name: "proposals, egress", description: "Agents' asks and network asks (bare rv lists both)"),
            ]),
            HelpSection(heading: "Set the rules", rows: [
                HelpRow(name: "protect, rule, packs, allowlist", description: "A tool, a rule, the catalog, exceptions"),
                HelpRow(name: "hooks, host, safety, analytics", description: "Turn an agent on, watch or off; usage counts"),
                HelpRow(name: "policy, tune", description: "Rules as files; teach the judge (off)"),
            ]),
            HelpSection(heading: "Keys and MCP", rows: [
                HelpRow(name: "keys, keep, secrets, auth", description: "keys add is keep; every option; app sign-ins"),
                HelpRow(name: "mcp", description: "MCP servers behind rv"),
            ]),
            HelpSection(heading: "Install and team", rows: [
                HelpRow(name: "setup, doctor, service, init", description: "Wire agents; check; rvd; a sandbox profile"),
                HelpRow(name: "connect, audit, managed, report", description: "Console, audit trail, org policy, posture"),
                HelpRow(name: "scan, upgrade, uninstall", description: "Past agent sessions; the newest rv; remove rv"),
            ]),
        ],
        nextHeading: "",
        next: [
            HelpNextItem(command: "rv help <command>", description: "one command's page"),
        ]
    )
}
