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

    /// `rv --help`, rv ink's front door (Chris, 2026-12-11, the Vercel
    /// way): the version in grey, the usage line, the four everyday words
    /// with a line each, the nine one door down on one grey line, examples
    /// written as jobs, and `rv help all` last.
    static let root = HelpViewModel(
        title: "\(CommandVocabulary.Glyph.rv.rawValue) \(CommandVocabulary.program)",
        blurb: story,
        sections: [
            HelpSection(
                heading: "Every day",
                rows: [
                    HelpRow(name: "claude", description: "Start Claude in its own box, signed in (macOS only)"),
                    HelpRow(name: "codex, agy", description: "The same for Codex and Antigravity"),
                    HelpRow(name: "rv", description: "What's running, and anything waiting on you"),
                    HelpRow(name: "undo", description: "Undo a turn or a delete; not pushes, API calls or uploads"),
                    HelpRow(name: "keys", description: "Keys your agents use but never see: add, list, forget"),
                ]
            ),
            HelpSection(heading: "One door down", rows: [
                "log", "why", "protect", "mcp", "doctor", "connect", "pause", "uninstall", "try",
            ].map { HelpRow(name: $0, description: "") }, compact: true),
        ],
        nextHeading: "",
        next: [
            HelpNextItem(command: "rv claude", description: "Start Claude in its own box, in this folder"),
            HelpNextItem(command: "rv keys add", description: "Keep the key on your clipboard"),
            HelpNextItem(command: "rv help \"stop terraform destroy\"", description: "Find the command for a job"),
        ],
        front: true,
        version: "\(CommandVocabulary.program) \(ProductVersion.semver)",
        footer: HelpNextItem(command: "rv help all", description: "Every command, old names too")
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
