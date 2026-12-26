import RVDomain
import RVPresentation

extension HelpCatalog {
    /// `rv keys --help`.
    static let keys = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv keys [list] [--json] [--robot] [--plain] [--no-color]"),
                HelpRow(name: "rv keys <service>", description: "One key's page: what agents can do with it, where it goes, who used it"),
                HelpRow(name: "rv keys add [<service>|<name>]", description: "Keep the key on your clipboard (or piped in). With a service, rv opens the page that makes one and waits for the copy"),
                HelpRow(name: "rv keys rotate <service>", description: "Swap a key for a new one; agents that are running keep going"),
                HelpRow(name: "rv keys <service> allow <what>", description: "Let agents do one more thing with it: refunds, or a rule like \"POST /v1/refunds\""),
                HelpRow(name: "rv keys <service> live|test", description: "Which of a service's two keys agents get in this project. Test unless you say live"),
                HelpRow(name: "rv keys find [--clean]", description: "Copy the keys in your projects' .env files into rv. --clean also takes the values out of the files; rv undo puts them back"),
                HelpRow(name: "rv keys remove <service>", description: "Remove a key. rv says who uses it first, and offers to open the page where you delete it for good"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "screen", description: "At your own terminal rv keys stays open: arrows move, ⏎ opens a key, a adds, x removes, esc leaves. Piped, or run by an agent, it prints"),
                HelpRow(name: "copy", description: "c on a key's page puts it on your clipboard after Touch ID or your password; rv wipes it after a minute. Its last four characters show only at your own terminal"),
                HelpRow(name: "health", description: "Green means it worked when rv last asked or an agent last used it; an empty dot means nobody has tried it yet. From the last 30 days of calls (rv audit --kind secret.use)"),
                HelpRow(name: "who", description: "The agent, or the rv run command, that made the last call"),
                HelpRow(name: "calls", description: "Calls in the last 7 days"),
                HelpRow(name: "needs you", description: "▲ its site turned down the last call (401, 403) or it expired; or a call its rules refused in the last day and still refuse, or it expires within a week"),
                HelpRow(name: "next", description: "The last line is the command that fixes the first thing that needs you"),
                HelpRow(name: "projects", description: "Inside a project, rv keys shows the keys its .env.schema lists, and which are missing. rv offers once to write that file from your .env: names only. rv run -- <command> starts it with those keys"),
                HelpRow(name: "add", description: "rv keep's new name: one read-only call checks the key, a rejected key is not kept, the clipboard is wiped after. Your own terminal only"),
                HelpRow(name: "remove", description: "As the owner, in your own terminal, with Touch ID or your password. A service's word or a key's own name; forget, rm and delete mean the same. GitHub's one login leaves git, gh and the API together. A name rv does not keep exits 2"),
            ]),
            HelpSection(heading: "One door down", rows: [
                HelpRow(name: "rv auth <provider> login", description: "Sign in to an app or agent once (github, vercel, claude, codex, agy, pi); it is listed here as a key"),
                HelpRow(name: "rv secrets", description: "Every option: where a key goes, its allow rules, the commit check"),
            ]),
        ],
        examples: ["rv keys", "rv keys add stripe", "rv keys stripe", "rv keys rotate stripe", "rv keys find", "rv keys remove stripe"]
    )
}
