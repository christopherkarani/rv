import RVPresentation

extension HelpCatalog {
    /// `rv undo --help`.
    static let undo = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv undo", description: "In a box whose agent runs: rewind its last turn there; again goes one more back"),
                HelpRow(name: "rv undo <id>"),
                HelpRow(name: "rv undo --list", description: "The box's turns, newest first, or rv's copies here"),
                HelpRow(name: "rv undo --seat rv/codex-1", description: "A joining agent's turns in a shared box; the main seat by default"),
                HelpRow(name: "rv undo --copies", description: "rv's copies here, even in a box whose agent runs"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "when rv keeps a copy", description: "Before a reset, discard, clean or delete goes through in watch mode, or after you unlock it, and before a cp, mv or > that rv lets run replaces a file outside the project"),
                HelpRow(name: "what it keeps", description: "Unsaved git work as commits, deleted files as copies; owner-only in ~/.config/rv/undo, nothing added to your repo. Kept 7 days"),
                HelpRow(name: "what it skips", description: "Secrets files (also inside folders), links, rv's own folder, copies over 256 MB or too slow to make; the copy says why"),
                HelpRow(name: "what it can't undo", description: "What already left the machine: pushes, API calls and uploads. A turn's rewind puts files back, not the world"),
                HelpRow(name: "restoring", description: "Needs you at a terminal, and a y. Never overwrites: git work comes back on a new branch, files only where nothing is now; a file outside the project comes back and the agent's version is renamed <name>.from-agent beside it"),
            ]),
            HelpSection(heading: "Exit codes", rows: [
                HelpRow(name: "0", description: "Restored, or listed"),
                HelpRow(name: "1", description: "Not restored (no copy kept, declined, no terminal, or it would overwrite)"),
                HelpRow(name: "2", description: "No copy here from the last 7 days, or no turn to rewind"),
            ]),
        ]
    )
}
