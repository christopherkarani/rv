import RVDomain
import RVTheme

/// `rv help "add a key"`: the command for a job, the way `vercel help
/// search` finds one. A small table of jobs, matched by their words; the
/// best one to three come back, each as its job and the command to type.
/// Read-only and pure: nothing runs.
enum HelpSearch {
    struct Job: Equatable, Sendable {
        var words: [String]
        var job: String
        var command: String
    }

    static let jobs: [Job] = [
        Job(words: ["start", "claude", "box", "agent", "run", "launch"], job: "Start Claude in its own box", command: "rv claude"),
        Job(words: ["codex", "openai", "start", "box"], job: "Start Codex in its own box", command: "rv codex"),
        Job(words: ["antigravity", "agy", "gemini", "start", "box"], job: "Start Antigravity in its own box", command: "rv agy"),
        Job(words: ["undo", "rewind", "back", "revert", "restore", "turn", "delete", "deleted", "lost"], job: "Take back the agent's last turn, or a delete", command: "rv undo"),
        Job(words: ["browser", "watch", "screen", "website", "page", "ui", "chrome", "take", "over"], job: "Watch the box's browser, or take over", command: "rv browser"),
        Job(words: ["share", "website", "site", "login", "sign", "browser", "password"], job: "Sign the box's browser in to a site", command: "rv browser share staging.shop.com"),
        Job(words: ["key", "keys", "secret", "token", "api", "add", "keep", "store"], job: "Keep the key on your clipboard", command: "rv keys add"),
        Job(words: ["keys", "list", "secrets", "which", "rejected"], job: "Every key and who used it last", command: "rv keys"),
        Job(words: ["rotate", "swap", "replace", "new", "key"], job: "Swap a key for a new one", command: "rv keys rotate NAME"),
        Job(words: ["env", "dotenv", "find", "import", "files", "key", "keys"], job: "Bring in the keys in your .env files", command: "rv keys find"),
        Job(words: ["project", "run", "app", "env", "keys", "start"], job: "Run your app with the project's keys", command: "rv run -- npm run dev"),
        Job(words: ["forget", "remove", "delete", "key", "secret"], job: "Remove a key", command: "rv keys remove stripe"),
        Job(words: ["sign", "login", "log", "in", "auth", "github", "vercel", "account"], job: "Sign in to an app once", command: "rv auth github login"),
        Job(words: ["history", "log", "runs", "stopped", "happened", "blocked"], job: "Every run and what rv stopped", command: "rv log"),
        Job(words: ["week", "recap", "summary"], job: "Your week with rv", command: "rv log week"),
        Job(words: ["why", "blocked", "stopped", "stop", "explain"], job: "Why rv would stop a command", command: "rv why \"git push --force\""),
        Job(words: ["protect", "stop", "terraform", "destroy", "kubectl", "rule", "never", "block", "guard"], job: "Stop a tool's dangerous commands", command: "rv protect terraform"),
        Job(words: ["rule", "never", "sentence", "force", "push", "main"], job: "A rule in plain words", command: "rv protect \"never force-push to main\""),
        Job(words: ["mcp", "server", "servers", "tools", "add"], job: "Add an MCP server for every agent", command: "rv mcp add"),
        Job(words: ["mcp", "server", "servers", "remove", "delete", "forget"], job: "Remove an MCP server from every agent", command: "rv mcp remove"),
        Job(words: ["mcp", "server", "servers", "fix", "broken", "start", "sign"], job: "Fix MCP servers that can't start or need a sign-in", command: "rv mcp fix"),
        Job(words: ["fix", "broken", "check", "doctor", "working", "health"], job: "Check everything, and fix what it can", command: "rv doctor"),
        Job(words: ["team", "console", "connect", "dashboard", "company"], job: "Link this machine to your team's console", command: "rv connect"),
        Job(words: ["pause", "off", "disable", "hour", "stop"], job: "Pause rv for an hour", command: "rv pause"),
        Job(words: ["hooks", "hook", "agents", "active", "watch", "on", "off", "blocking", "per"], job: "See which agents rv guards, and turn one on or off", command: "rv hooks"),
        Job(words: ["uninstall", "remove", "delete", "rv"], job: "Remove rv", command: "rv uninstall"),
        Job(words: ["try", "demo", "see", "test"], job: "Watch rv stop a fake agent, in 30 seconds", command: "rv try"),
    ]

    /// The answer first, then at most two related jobs that match the
    /// job about as well. A job's own word (`undo`, `keys`) counts double,
    /// so "undo a delete" answers rv undo and not every job that says
    /// delete (Chris, 2026-12-11: one answer, not three).
    static func find(_ query: String) -> [Job] {
        let asked = Set(query.lowercased().split { $0.isLetter == false && $0.isNumber == false }.map(String.init))
            .subtracting(["a", "an", "the", "to", "my", "i", "how", "do", "can", "what", "of", "for", "with", "on", "is"])
        guard asked.isEmpty == false else { return [] }
        let scored = jobs.enumerated().compactMap { index, job -> (Int, Int, Job)? in
            let hits = asked.intersection(job.words).count
            guard hits > 0 else { return nil }
            let own = job.command.split(separator: " ").dropFirst().first.map { asked.contains(String($0)) } ?? false
            return (hits + (own ? 1 : 0), index, job)
        }
        let ranked = scored.sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
        guard let best = ranked.first else { return [] }
        let also = ranked.dropFirst().filter { $0.0 >= 2 && $0.0 >= best.0 - 1 }.prefix(2)
        return [best.2] + also.map(\.2)
    }

    /// The page: `> The job: rv undo` (a next step, not a done `✓`), any
    /// related jobs under `also:`, or
    /// a `✕` and `rv help all`.
    static func text(_ query: String, palette: Palette) -> String {
        let ink = Ink(palette)
        let found = find(query)
        guard let answer = found.first else {
            return ink.error("Nothing in rv does that yet.", label: "Every command:", commands: ["rv help all"])
        }
        var lines = [ink.hint(answer.job + ":", command: answer.command)]
        for job in found.dropFirst() {
            lines.append(ink.detail("  also:") + " " + ink.command(job.command) + "  " + ink.detail(job.job))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `rv help "<job>"`: one argument after help that holds a space, or
    /// more than one word that is not a command's page.
    static func query(arguments: [String]) -> String? {
        guard arguments.count >= 2, arguments[0] == CommandVocabulary.Command.help.rawValue else { return nil }
        let rest = Array(arguments.dropFirst())
        if rest.contains(where: { $0.hasPrefix("-") }) { return nil }
        if rest.count == 1, rest[0].contains(" ") { return rest[0] }
        return nil
    }
}
