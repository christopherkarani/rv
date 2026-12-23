import RVDomain
import RVPolicy
import RVPresentation
import RVService
import Foundation

/// rv help, round two (Chris, 2026-12-11): each front-door word's own page
/// is short. `◆ rv keys` and one sentence, its Usage rows (format flags
/// left out), examples written as jobs, and one grey line to every option.
/// The full page, notes and all, is `rv keys --help --all`. Pure.
enum HelpShort {
    struct Spec: Sendable {
        var word: String
        var blurb: String
        var jobs: [(String, String)]
    }

    /// The words on the front door, and the jobs each page shows.
    static func spec(_ topic: HelpTopic) -> Spec? {
        switch topic {
        case .agents:
            Spec(word: "claude", blurb: "Claude, Codex, Antigravity, Pi or OpenCode in its own box, signed in", jobs: [
                ("Start Claude in this folder", "rv claude"),
                ("Pick up the last conversation", "rv claude --resume"),
                ("Codex on your ChatGPT sign-in", "rv codex"),
                ("Pi on the keys rv holds", "rv pi"),
            ])
        case .undo:
            Spec(word: "undo", blurb: "Take back the agent's last turn", jobs: [
                ("Undo the last turn", "rv undo"),
                ("See the turns you can go back to", "rv undo --list"),
            ])
        case .browser:
            Spec(word: "browser", blurb: "The box's own browser, so agents don't need yours", jobs: [
                ("Watch it, or take over", "rv browser"),
                ("Sign it in to a site", "rv browser share staging.shop.com"),
                ("Sign out and delete the login", "rv browser forget staging.shop.com"),
            ])
        case .keys:
            Spec(word: "keys", blurb: "Keys your agents use but never see", jobs: [
                ("Keep the key you just copied", "rv keys add"),
                ("Get one from Stripe and keep it", "rv keys add stripe"),
                ("See what agents can do with it", "rv keys stripe"),
                ("Bring in the keys in your .env files", "rv keys find"),
                ("Sign in to GitHub instead of a key", "rv auth github login"),
            ])
        case .log:
            Spec(word: "log", blurb: "Every run, and what rv stopped", jobs: [
                ("See the runs on this machine", "rv log"),
                ("Open one run in full", "rv log cc8a1"),
                ("Your week", "rv log week"),
            ])
        case .explain:
            Spec(word: "why", blurb: "Why rv would stop a command", jobs: [
                ("Ask about a command", "rv why 'git reset --hard'"),
            ])
        case .protect:
            Spec(word: "protect", blurb: "What rv guards: tools, and rules in your own words", jobs: [
                ("See what's protected", "rv protect"),
                ("Never let terraform destroy", "rv protect terraform"),
                ("A rule in your words", "rv protect \"never force-push to main\""),
                ("Turn a tool's rules off", "rv protect redis off"),
            ])
        case .mcp:
            Spec(word: "mcp", blurb: "MCP servers, through rv", jobs: [
                ("See what your agents use", "rv mcp"),
                ("Add one by name, or copy it first", "rv mcp add linear"),
                ("Take one away", "rv mcp remove linear"),
                ("Turn one off for an app", "rv mcp playwright off codex"),
                ("Sign in again, and fix what can't start", "rv mcp fix"),
            ])
        case .doctor:
            Spec(word: "doctor", blurb: "Check rv, and fix what it can", jobs: [
                ("Check this machine", "rv doctor"),
                ("Every fact", "rv doctor --details"),
            ])
        case .connect:
            Spec(word: "connect", blurb: "Link this machine to your team's console", jobs: [
                ("Connect", "rv connect"),
                ("Check the link", "rv connect status"),
            ])
        case .pause:
            Spec(word: "pause", blurb: "Turn rv off for a while", jobs: [
                ("Pause for ten minutes", "rv pause 10m"),
                ("End the pause", "rv pause --end"),
            ])
        case .observe:
            Spec(word: "observe", blurb: "Let everything run, and log what rv would stop", jobs: [
                ("Start observing", "rv observe on"),
                ("See the would-stops", "rv observe"),
                ("Guard again", "rv observe off"),
            ])
        case .analytics:
            Spec(word: "analytics", blurb: "Turn rv's anonymized usage counts off or on", jobs: [
                ("See if it's on", "rv analytics"),
                ("Opt out", "rv analytics off"),
                ("Turn it back on", "rv analytics on"),
            ])
        case .hooks:
            Spec(word: "hooks", blurb: "See each agent's hook, and turn stopping on or off", jobs: [
                ("Every agent", "rv hooks"),
                ("Only watch one for a while", "rv hooks codex watch 30m"),
                ("Stop again", "rv hooks codex on"),
            ])
        case .auto:
            Spec(word: "auto", blurb: "Let rv's on-device model also stop risky commands", jobs: [
                ("Turn it on", "rv auto on"),
                ("See what it stopped", "rv auto"),
                ("Turn it off", "rv auto off"),
            ])
        case .usage:
            Spec(word: "usage", blurb: "See what your agents spent today, and draw a daily line", jobs: [
                ("Draw a line", "rv usage 20 a day"),
                ("See today", "rv usage"),
                ("Raise it once", "rv usage +10 today"),
            ])
        case .try:
            Spec(word: "try", blurb: "Watch rv stop a fake agent, in 30 seconds", jobs: [("Try it", "rv try")])
        case .test:
            Spec(word: "test", blurb: "The verdict and the rule for a command, in one screen", jobs: [
                ("Would rv stop this?", "rv test 'git reset --hard'"),
                ("Every step rv took", "rv test --explain 'rm -rf /tmp/x'"),
            ])
        case .term:
            Spec(word: "term", blurb: "Your agents live: what needs you, what ran, what rv stopped", jobs: [
                ("Open the glance", "rv term"),
                ("The newest box run", "rv term box"),
                ("One frame, then exit", "rv term --once"),
            ])
        case .setup:
            Spec(word: "setup", blurb: "Wire your agents to rv", jobs: [
                ("Set up this machine", "rv setup"),
                ("See what it would write first", "rv setup --dry-run"),
                ("Keep the keys your agents can read", "rv setup keys"),
            ])
        // No jobs: uninstall's page shows no pasteable teardown.
        case .uninstall:
            Spec(word: "uninstall", blurb: "Remove rv from this machine", jobs: [])
        default:
            nil
        }
    }

    /// Flags every command takes; the short page leaves them out.
    static let formatFlags = ["[--json]", "[--robot]", "[--plain]", "[--no-color]"]

    /// The short page built from `full`, or nil for a word not on the
    /// front door.
    static func page(_ topic: HelpTopic, full: HelpViewModel) -> HelpViewModel? {
        guard let spec = spec(topic) else { return nil }
        let usage = full.sections.first { $0.heading.lowercased().hasPrefix("usage") }
        let rows = (usage?.rows ?? []).map { row in
            var name = row.name
            for flag in formatFlags { name = name.replacingOccurrences(of: " " + flag, with: "") }
            return HelpRow(name: name, description: row.description)
        }
        let program = CommandVocabulary.program
        return HelpViewModel(
            title: "\(CommandVocabulary.Glyph.rv.rawValue) \(program) \(spec.word)",
            blurb: spec.blurb,
            sections: rows.isEmpty ? [] : [HelpSection(heading: "Usage", rows: rows)],
            nextHeading: "",
            next: spec.jobs.map { HelpNextItem(command: $0.1, description: $0.0) },
            footer: HelpNextItem(command: "\(program) \(spec.word) --help --all", description: "Every option and note"),
            short: true
        )
    }
}

/// Where this machine stands for `rv --help`'s top line, from the agents'
/// own config files only: never a wait on rvd, never a write.
enum HelpStandingProbe {
    static func live(environment: [String: String]) -> HelpStanding? {
        guard let home = CLIProcess.home() else { return nil }
        let pathEntries = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let agents = StatusRun.wiredAgents(
            home: home, paths: OwnedPaths(home: home), pathEntries: pathEntries, fileManager: .default)
        // `wiredAgents` shows every agent watched while `rv observe on` holds.
        let observing = agents.isEmpty == false && ObservingState.current(home: home).everything
        return standing(agents: agents.count, observing: observing)
    }

    static func standing(agents: Int, observing: Bool = false) -> HelpStanding {
        guard agents > 0 else { return .notSetUp(start: "\(CommandVocabulary.program) claude") }
        return observing ? .observing(agents: agents) : .covered(agents: agents)
    }
}
