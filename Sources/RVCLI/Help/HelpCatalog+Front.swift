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

    /// `rv --help`: two groups and the command to type next, one screen.
    static let root = HelpViewModel(
        title: "\(CommandVocabulary.Glyph.rv.rawValue) \(CommandVocabulary.program)",
        blurb: story,
        sections: [
            HelpSection(
                heading: "Every day",
                rows: [
                    HelpRow(name: "claude, codex, agy", description: "Start your agent in its own box, signed in (macOS only)"),
                    HelpRow(name: "rv", description: "What's happening now, and anything waiting for your y/n"),
                    HelpRow(name: "undo", description: "Undo a turn or a delete; not pushes, API calls or uploads"),
                    HelpRow(name: "keys", description: "Every key your agents use but never see: add, list, forget"),
                ],
                accentNames: true
            ),
            HelpSection(heading: "One door down", rows: [
                HelpRow(name: "log", description: "Every run and what rv stopped; rv log week for your week"),
                HelpRow(name: "why", description: "Why rv would stop a command"),
                HelpRow(name: "protect", description: "A tool or a sentence: rv protect terraform"),
                HelpRow(name: "mcp", description: "MCP servers behind rv: add, remove, list, check"),
                HelpRow(name: "doctor", description: "Check everything, and fix what it can"),
                HelpRow(name: "connect", description: "Link this machine to your team's rv console"),
                HelpRow(name: "pause, uninstall", description: "Pause rv for an hour; remove rv"),
                HelpRow(name: "try", description: "Watch rv stop a fake agent, in 30 seconds"),
            ]),
        ],
        nextHeading: "",
        next: [
            HelpNextItem(command: "rv claude", description: "start Claude in its own box"),
            HelpNextItem(command: "rv help all", description: "every command; old names still work"),
        ]
    )

    /// `rv help all`: every command a person can type, the hidden ones
    /// too, grouped by the job they do. `hook` and `operator` are for
    /// programs (`UnknownCommand.internalCommands`) and stay off it.
    static let all = HelpViewModel(
        title: "\(CommandVocabulary.Glyph.rv.rawValue) \(CommandVocabulary.program) help all",
        blurb: "Every command. Old names still work.",
        sections: [
            HelpSection(heading: "Run an agent", rows: [
                HelpRow(name: "claude, codex, agy, opencode", description: "An agent in its own box (macOS only)"),
                HelpRow(name: "box, workspace, run", description: "The long spelling; the engine; placeholders"),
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
                HelpRow(name: "undo, unlock, wait, pause", description: "Put back; run once; wait for it; an hour off"),
                HelpRow(name: "proposals, egress", description: "Agents' asks and network asks (bare rv lists both)"),
            ]),
            HelpSection(heading: "Set the rules", rows: [
                HelpRow(name: "protect, rule, packs, allowlist", description: "A tool, a rule, the catalog, exceptions"),
                HelpRow(name: "guard, watch, host, safety", description: "Boxed or watched: guard or watch an agent"),
                HelpRow(name: "policy, tune", description: "Rules as files; teach the judge (off)"),
            ]),
            HelpSection(heading: "Keys and MCP", rows: [
                HelpRow(name: "keys, keep, secrets, auth", description: "keys add is keep; every option; app sign-ins"),
                HelpRow(name: "mcp", description: "MCP servers behind rv"),
            ]),
            HelpSection(heading: "Install and team", rows: [
                HelpRow(name: "setup, doctor, service, init", description: "Wire agents; check; rvd; a sandbox profile"),
                HelpRow(name: "connect, audit, managed, report", description: "Console, audit trail, org policy, posture"),
                HelpRow(name: "scan, uninstall", description: "Past agent sessions; remove rv"),
            ]),
        ],
        nextHeading: "",
        next: [
            HelpNextItem(command: "rv help <command>", description: "one command's page"),
        ]
    )
}
