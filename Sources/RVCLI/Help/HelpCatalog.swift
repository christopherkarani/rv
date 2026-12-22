import Foundation
import RVDomain
import RVPolicy
import RVPresentation

/// Static help copy for every CLI surface that can show `--help` / `rv help`.
/// Usage rows a command declares itself (`CommandUsage`) are read from the
/// command; the rest of a page is prose kept here.
///
/// Leaf pages omit title/blurb (the typed command is enough) and omit Next unless
/// it marks a real workflow beat (`After setup` / `After uninstall`). Root keeps both.
enum HelpCatalog {
    static func page(_ topic: HelpTopic) -> HelpViewModel {
        switch topic {
        case .root: root
        case .all: all
        case .help: helpMeta
        case .test: test
        case .`try`: tryDemo
        case .term: term
        case .status: status
        case .wait: wait
        case .undo: undo
        case .review: review
        case .explain: explain
        case .check: check
        case .prompt: prompt
        case .news: news
        case .week: week
        case .tune: tune
        case .service: service
        case .serviceStatus: serviceStatus
        case .serviceRestart: serviceRestart
        case .hook: hook
        case .setup: setup
        case .initialize: initialize
        case .uninstall: uninstall
        case .upgrade: upgrade
        case .doctor: doctor
        case .allowOnce: allowOnce
        case .packs: packs
        case .protect: protect
        case .scan: scan
        case .policy: policy
        case .rule: rule
        case .allowlist: allowlist
        case .safety: safety
        case .proposals: proposals
        case .blocks: blocks
        case .log: log
        case .host: host
        case .hooks: hooks
        case .pause: pause
        case .observe: observe
        case .auto: auto
        case .usage: usage
        case .audit: audit
        case .connect: connect
        case .keep: keep
        case .secrets: secrets
        case .keys: keys
        case .mcp: mcp
        case .managed: managed
        case .report: report
        case .run: run
        case .opencode: opencode
        case .agents: agents
        case .workspace: workspace
        case .box: box
        case .`operator`: operatorHelp
        case .egress: egress
        case .login: login
        }
    }

    /// The command names a root row lists (`allowlist, safety` names two).
    static func commands(in row: HelpRow) -> [String] {
        // `claude, codex` and the front door's `claude  codex  agy  pi`.
        row.name.split { $0 == "," || $0 == " " }.map(String.init)
    }

    static let helpMeta = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv help"),
                HelpRow(name: "rv help <command>"),
                HelpRow(name: "rv help service status"),
            ]),
        ]
    )

    static let run = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv run -- <command> [args...]", description: "In a project with a .env.schema: the keys it lists. You get the real values; an agent gets stand-ins"),
                HelpRow(name: "rv run --secret <name> [--secret <name>]... -- <command> [args...]"),
                HelpRow(name: "rv run --all -- <command> [args...]"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--secret", description: "A secret from secrets.json to stage as a placeholder; repeatable. It must use gateway or awsSigV4 delivery and have no agents filter, or the launch is refused"),
                HelpRow(name: "--all", description: "Every secret that can be a placeholder; the ones it skips are named on stderr, and their variables are removed from the command's environment"),
                HelpRow(name: "--", description: "Everything after it is the command, including --help"),
            ]),
            HelpSection(heading: "Protects", rows: [
                HelpRow(name: "values", description: "With --secret or --all, and whenever an agent runs it, the command's environment holds per-launch placeholders, never the real values: the parent's copies of those variables, a hostEnvironment source's variable, and any variable holding one of those values (or containing one 12 bytes or longer) are removed (named on stderr), so it cannot print, log, or paste into a transcript a value it was never given"),
                HelpRow(name: "use", description: "The loopback gateway swaps a placeholder for the real value only on a connection from the command or a process it started, and only for requests the secret's allow rules permit. Requests an approve rule matches are refused: there is no approver outside a workspace"),
                HelpRow(name: "lifetime", description: "When the command exits, its placeholders are revoked, the gateway stops, and what is left of its process group is killed"),
            ]),
            HelpSection(heading: "Does not", rows: [
                HelpRow(name: "cage", description: "rv run is not a sandbox. The command runs as you, with your files and network. It can read anything your user can, which may include where the real values live (a .env file, ~/.aws/credentials, a signed-in password manager CLI), and it may be able to read the environments of its parent processes, rv's included"),
                HelpRow(name: "other secrets", description: "Every other variable passes through unchanged, including secrets you did not select"),
                HelpRow(name: "escape", description: "A process in a new session or group (setsid) can still spend the placeholders while its chain of parents reaches the command. Only one reparented to launchd (its parent exited) cannot, and it keeps running after rv run exits"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "command", description: "A bare name is searched in PATH's absolute directories; a name with a slash is a path"),
                HelpRow(name: "terminal", description: "When rv holds the terminal alone, the command gets it, so Ctrl-C and Ctrl-Z reach it. In a pipeline (rv run -- x | less), or when started with & from a script, the terminal stays where it is (rv says so on stderr for a pipeline): Ctrl-C reaches the command only because rv forwards it, and Ctrl-Z stops rv but not the command. SIGINT, SIGQUIT, SIGTERM and SIGHUP sent to rv are forwarded to its process group; a signal rv inherited ignored (nohup) stays ignored for the command"),
                HelpRow(name: "store login", description: "When a selected secret comes from Vault, rv's own Vault login (VAULT_TOKEN) is removed as well; ~/.vault-token is not. Provider CLIs (op, aws, infisical, bws, gcloud, az) keep their own logins and files, which the command can use as you can"),
                HelpRow(name: "exit", description: "The command's exit code, or 128+N when signal N ended it. 125: rv run refused and the command never started; 126: it could not be started; 127: not found"),
                HelpRow(name: "platform", description: "rv run first checks that it can start the command suspended and that the gateway can tell which process sent a request, and refuses otherwise. On Linux the suspended start needs rv-isolation-exec installed beside rv"),
            ]),
        ],
        examples: [
            "rv run -- npm run dev",
            "rv run --secret OPENAI_API_KEY -- codex",
            "rv run --all -- claude",
            "rv run --secret GITHUB_TOKEN -- gh pr list",
        ]
    )

    static let opencode = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv opencode [--executable <absolute-path>] [--workspace <absolute-path>] [--resource-profile <id>] [--] <agent-arguments>"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--executable", description: "Absolute executable; default searches absolute PATH directories"),
                HelpRow(name: "--workspace", description: "Writable workspace; default is the current directory"),
                HelpRow(name: "--resource-profile", description: "Owner-authorized resource profile ID; without one no credentials are staged"),
                HelpRow(name: "--", description: "Pass all following arguments to OpenCode, including --help"),
            ]),
            HelpSection(heading: "Isolation", rows: [
                HelpRow(name: "files", description: "Workspace read and write, plus the system locations needed to start programs. Children inherit those rules"),
                HelpRow(name: "limits", description: "Public HTTPS through the RV proxy; loopback allowed. Direct public, LAN, and metadata connections denied, as are Unix-socket connections to host sockets. Signals outside the sandbox are denied. Linux refuses launch until it can enforce the same limits. Limits: \(AcceptedRuntimeLimits.line)"),
                HelpRow(name: "failure", description: "Sandbox initialization failure stops execution; no unrestricted fallback"),
                HelpRow(name: "platform", description: "Contained runtime is macOS-only today. Hook guard (rv hook) works on Linux and macOS; on Linux this launch is refused instead of using a weaker sandbox. See docs/security/runtime-boundary.md for why"),
            ]),
        ],
        examples: ["rv opencode", "rv opencode --workspace /path/to/repo -- run 'describe this project'"]
    )

    static let workspace = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: UsageRows.under(Workspace.self)),
            HelpSection(heading: "Flags", rows: Workspace.flags),
            HelpSection(heading: "Platform", rows: [
                HelpRow(name: "platform", description: "Contained runtime is macOS-only today. Hook guard (rv hook) works on Linux and macOS; on Linux the workspace host refuses instead of using a weaker sandbox. See docs/security/runtime-boundary.md for why"),
            ]),
            HelpSection(heading: "Exit codes", rows: [
                HelpRow(name: "0", description: "Done; for status, the host answered or the printed state needs no host"),
                HelpRow(name: "1", description: "status: the saved endpoint is stale, or the host was refused (peer trust), is not answering, disconnected, busy, or speaks another protocol"),
                HelpRow(name: "64", description: "The command was refused or failed; the reason is on stderr"),
            ]),
        ],
        examples: ["rv workspace start", "rv workspace status"]
    )

    static let status = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv status", description: "Who rv covers, today's would-stops and stops, the last one, secrets and console"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "bare rv", description: "On your terminal opens rv term; under an agent or CI prints these four lines; piped prints the command list"),
                HelpRow(name: "read-only", description: "Reads rvd's snapshot, the hook files and the denial ledger; counts secrets by name only"),
            ]),
        ]
    )

    static let term = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv term", description: "Glance: whether anything needs you, the live box run beside its wall, a pulse of the last 30 minutes and what rv would have stopped, in words"),
                HelpRow(name: "rv term --view stream", description: "Open on Stream (or needs-you)"),
                HelpRow(name: "rv term box", description: "Open the newest running box run (or rv term cc8a1 for one run by its short id)"),
                HelpRow(name: "rv term --once", description: "Print one frame and exit"),
            ]),
            HelpSection(heading: "Keys", rows: [
                HelpRow(name: "1 2 3", description: "Glance, Stream, Needs you"),
                HelpRow(name: "space", description: "Swap Glance and Stream"),
                HelpRow(name: "↑↓ ⏎", description: "Stream: move, and why a command ran or stopped"),
                HelpRow(name: "f", description: "Stream: would-stops and stops only"),
                HelpRow(name: "b", description: "Stream: box runs only"),
                HelpRow(name: "↑↓ ⏎", description: "Glance: pick a box run and open its page"),
                HelpRow(name: "u", description: "Run page: rewind the newest turn, after ⏎ to confirm, with its owner check"),
                HelpRow(name: "h", description: "A finished run, or one that never came home: rv box done in its folder, which shows the review"),
                HelpRow(name: "x", description: "Glance: close a run that has stopped (asks first if its box may still hold work; closing only hides it)"),
                HelpRow(name: "w", description: "Glance: why the latest risky command in the last 30 minutes"),
                HelpRow(name: "a d", description: "Allow or deny the first request: runs the rv command for it, with its owner check"),
                HelpRow(name: "?", description: "Every key"),
                HelpRow(name: "esc / q", description: "Back / quit"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "read-only", description: "Reads the audit log, the decision log and the requests waiting; never writes them (it keeps only the runs you closed with x)"),
                HelpRow(name: "asks", description: "Needs you is the one queue: agents' proposals, commands stopped with a code, host and network asks, and MCP tool calls rv paused"),
                HelpRow(name: "answering", description: "A proposal runs rv \(CommandVocabulary.Command.proposals.rawValue) approve or reject at your own terminal, and both ask for \(OwnerAuthWording.method) first. Anything else, or an agent's terminal, shows the command to type"),
                HelpRow(name: "commands checked", description: "Needs an rvd that keeps the decision log; an older one shows only would-stops and stops"),
            ]),
        ]
    )

    /// Retired with the plain stop (18 Dec); hidden from help.
    static let wait = retiredCodes(usage: "rv wait <code>")

    static let tryDemo = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv try"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "nothing real", description: "A throwaway git repo in a temp dir, removed before anything prints. The reset never runs, rvd is never asked, and ~/.config/rv is only read"),
                HelpRow(name: "the stop", description: "rv's own evaluate with day-one policy, as Claude Code's hook would ask it"),
                HelpRow(name: "watch mode", description: "When Claude Code is in observe mode, it says the reset would stop under guard mode, and how to turn that on"),
            ]),
            HelpSection(heading: "Exit codes", rows: [
                HelpRow(name: "0", description: "rv would stop a real agent's reset, and every file stayed intact"),
                HelpRow(name: "1", description: "Watch mode would let it run, or the demo could not run"),
            ]),
        ]
    )

    static let test = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv test [--explain] [--json] [--robot] [--plain] [--no-color] <command>"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--explain", description: "Print explain steps"),
                HelpRow(name: "--json", description: "Robot JSON on stdout"),
                HelpRow(name: "--robot", description: "Robot JSON on stdout"),
                HelpRow(name: "--plain", description: "Plain human output without color, even when piped"),
                HelpRow(name: "--no-color", description: "Human output without color, even when piped"),
            ]),
            HelpSection(heading: "Exit codes", rows: [
                HelpRow(name: "0", description: "Allow"),
                HelpRow(name: "1", description: "Deny (or incomplete evaluation)"),
            ]),
            HelpSection(heading: "Test or explain", rows: [
                HelpRow(name: "test", description: "The verdict and the rule, in one screen"),
                HelpRow(name: "explain", description: "Every step rv took to reach it (same as rv test --explain)"),
            ]),
            HelpSection(heading: "Observe mode", rows: [
                HelpRow(name: "guard.mode observe", description: "Shows the verdict enforce would reach, exit code included, and notes whether rv would ask (a deny you can approve) or block (a pinned deny, or an evaluation it could not finish), and that it logs the command and lets it run. JSON adds \"mode\":\"observe\" and \"effective\":\"allow\""),
            ]),
        ],
        examples: [
            "rv test 'git reset --hard'",
            "rv test --explain 'rm -rf /tmp/x'",
        ]
    )

    static let explain = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv why [--json] [--robot] [--plain] [--no-color] <command>"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--json", description: "Robot JSON on stdout"),
                HelpRow(name: "--robot", description: "Robot JSON on stdout"),
                HelpRow(name: "--plain", description: "Plain human output without color, even when piped"),
                HelpRow(name: "--no-color", description: "Human output without color, even when piped"),
            ]),
            HelpSection(heading: "Observe mode", rows: [
                HelpRow(name: "guard.mode observe", description: "Explains the verdict enforce would reach and notes whether rv would ask (a deny you can approve) or block (a pinned deny, or an evaluation it could not finish), and that it logs the command and lets it run. JSON adds \"mode\":\"observe\" and \"effective\":\"allow\""),
            ]),
            HelpSection(heading: "Same question, other shapes", rows: [
                HelpRow(name: "rv test <command>", description: "Only the verdict and the rule; exits 1 on a stop, for scripts"),
                HelpRow(name: "rv check <command>...", description: "Each step of a plan, before an agent runs any of it"),
            ]),
            glossary,
        ],
        examples: [
            "rv why 'git reset --hard'",
            "rv why 'git status'",
        ]
    )

    /// Parent page: discover status; flag Examples live on `service status`.
    static let service = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv service"),
                HelpRow(name: "rv service status"),
                HelpRow(name: "rv service start"),
                HelpRow(name: "rv service restart"),
            ]),
            HelpSection(heading: "Subcommands", rows: [
                HelpRow(name: "status", description: "Print whether rvd is running, down, or skewed (default)"),
                HelpRow(name: "start", description: "Start rvd unless it already answers"),
                HelpRow(name: "restart", description: "Restart rvd (after an upgrade or repair)"),
            ]),
        ],
        examples: [
            "rv service",
        ]
    )

    static let serviceStatus = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv service status [--json] [--robot] [--plain] [--no-color]"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--json", description: "JSON document (same as --robot)"),
                HelpRow(name: "--robot", description: "JSON document; piped or CI output without a flag is key=value lines"),
                HelpRow(name: "--plain", description: "Disable browse and color"),
                HelpRow(name: "--no-color", description: "Human output without color, even when piped"),
            ]),
        ],
        examples: [
            "rv service status",
            "rv service status --robot",
        ]
    )

    static let serviceRestart = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv service restart"),
                HelpRow(name: "rv service start"),
            ]),
            HelpSection(heading: "Behavior", rows: serviceRestartBehavior),
        ],
        examples: [
            "rv service restart",
        ]
    )

    #if os(Linux)
    static let serviceRestartBehavior = [
        HelpRow(name: "systemd", description: "systemctl --user restart (start) dev.rv.evaluate.service"),
        HelpRow(
            name: "no systemd",
            description: "No systemd user manager: run ~/.local/bin/rvd directly; it stops at logout or reboot"
        ),
        HelpRow(name: "start", description: "Does nothing when rvd already answers"),
    ]
    #else
    static let serviceRestartBehavior = [
        HelpRow(name: "loaded", description: "launchctl kickstart -k the rvd LaunchAgent"),
        HelpRow(name: "not loaded", description: "Rewrite the LaunchAgent for ~/.local/bin/rvd and load it"),
        HelpRow(name: "start", description: "Does nothing when rvd already answers"),
    ]
    #endif

    /// Host stdin is adapter-owned — no fake file Examples.
    static let hook = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv hook [--host <host>]"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--host <host>", description: "Host codec: grok (default), pi, opencode, claude, openclaw, hermes, codex, cursor, antigravity, muse"),
            ]),
            HelpSection(heading: "Platform", rows: [
                HelpRow(name: "platform", description: "Hook guard works on Linux and macOS. Contained runtime (rv opencode / rv workspace) is macOS-only today; on Linux it refuses instead of using a weaker sandbox. See docs/security/runtime-boundary.md for why"),
            ]),
        ]
    )

    static let setup = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv setup [--force] [--json] [--robot] [--plain] [--no-color]"),
                HelpRow(name: "rv setup --dry-run [--force]"),
                HelpRow(name: "rv setup keys"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--force", description: "Replace occupied owned hooks (backup *.bak)"),
                HelpRow(name: "--dry-run", description: "Print which hooks and service files setup would write; write nothing"),
                HelpRow(name: "--json", description: "One rv.setup.v1 JSON document (same as --robot)"),
                HelpRow(name: "--robot", description: "One rv.setup.v1 JSON document"),
                HelpRow(name: "--plain", description: "Disable browse and color"),
                HelpRow(name: "--no-color", description: "Human output without color, even when piped"),
            ]),
        ],
        examples: [
            "rv setup",
            "rv setup --dry-run",
            "rv setup --force",
            "rv setup --robot",
        ],
        nextHeading: "After setup",
        next: [
            HelpNextItem(command: "rv test 'git reset --hard'", description: "Prove day-one deny"),
            HelpNextItem(command: "rv doctor", description: "Confirm hosts and service"),
            HelpNextItem(command: "rv setup keys", description: "Keep the API keys your agents can read in rv, by name only"),
        ]
    )

    static let initialize = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv init [--project <dir>] [--profile-id <id>] [--agent <tag>...] [--secret <name>...] [--varlock <file>] [--dry-run]"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--profile-id", description: "Profile id to create. Default: main"),
                HelpRow(name: "--agent", description: "Serve this agent tag (repeatable). Default: detect installed agents"),
                HelpRow(name: "--secret", description: "Wire this secret name into the profile (repeatable)"),
                HelpRow(name: "--varlock", description: ".env.schema to import. A project .env.schema is only reported, never imported"),
                HelpRow(name: "--dry-run", description: "Show the plan; write nothing"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "not setup", description: "init does not wire hooks or start rvd; new here? run rv setup first"),
                HelpRow(name: "what for", description: "A resource profile says which agents and secrets a sandboxed launch (rv run, rv workspace) may use"),
                HelpRow(name: "writes", description: "Appends one profile to ~/.config/rv/runtime-resources.json; other profiles untouched"),
                HelpRow(name: "detects", description: "Agent binaries on PATH plus installed credential files (claude, codex, opencode, muse)"),
                HelpRow(name: "explicit", description: "Launches still name the profile with --resource-profile; nothing is auto-selected"),
            ]),
        ],
        examples: [
            "rv init --dry-run",
            "rv init --secret OPENAI_API_KEY",
        ]
    )

    static let doctor = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv doctor [--json] [--robot] [--plain] [--no-color]"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--json", description: "Robot JSON on stdout"),
                HelpRow(name: "--robot", description: "Robot JSON on stdout"),
                HelpRow(name: "--plain", description: "Plain human output without color, even when piped"),
                HelpRow(name: "--no-color", description: "Human output without color, even when piped"),
            ]),
        ],
        examples: [
            "rv doctor",
            "rv doctor --json",
        ]
    )

    static let safety = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv safety"),
                HelpRow(name: "rv safety normal [--propose]"),
                HelpRow(name: "rv safety strict"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "normal",
                    description: "File-tool secret paths plus today's shell evaluate"
                ),
                HelpRow(
                    name: "strict",
                    description: "Also deny ls / test / stat of a catalog path"
                ),
                HelpRow(
                    name: "--propose",
                    description: "Normal is looser: send it to the owner as a proposal (what an agent runs)"
                ),
            ]),
        ],
        examples: [
            "rv safety",
            "rv safety strict",
        ]
    )

    static let rule = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv rule \"<sentence>\" [--repo] [--dry-run]", description: "Compile, test on example commands, save when proven"),
                HelpRow(name: "rv rule keep <id> [--repo]", description: "Keep an agent's rule for good; asks for Touch ID or your password"),
                HelpRow(name: "rv rule undo", description: "Take back the last rule; asks for Touch ID or your password"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "stricter", description: "A stop or ask applies right away; it never softens a rule already there"),
                HelpRow(name: "an hour", description: "Saved by an agent or a script, a rule ends on its own in an hour; at a terminal, you keep it for good"),
                HelpRow(name: "looser", description: "An allow rule is the owner's: rv policy draft \"<sentence>\" --save at a terminal"),
                HelpRow(name: "tested", description: "Saved only when it covers every ✕ example and none of the ✓ ones"),
            ]),
        ],
        examples: [
            "rv rule \"never force-push to main\"",
            "rv rule \"ask before git reset --hard\" --repo",
            "rv rule keep typed.git:never-force-push-main",
            "rv rule undo",
        ]
    )

    static let proposals = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv proposals [--all]"),
                HelpRow(name: "rv proposals <id>"),
                HelpRow(name: "rv proposals approve <id>"),
                HelpRow(name: "rv proposals reject <id> [--reason <text>]"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "agents",
                    description: "An agent can read rv and make it stricter; anything looser it asks for becomes a proposal"
                ),
                HelpRow(
                    name: "looser",
                    description: "An allowlist exception, safety normal, or a pack off, asked from a script or an agent"
                ),
                HelpRow(
                    name: "approve",
                    description: "Shows rv's summary and fingerprint, then Touch ID or your password; rvd applies exactly that"
                ),
                HelpRow(
                    name: "terminal",
                    description: "Approve and reject run only in your own Terminal; an agent cannot approve itself"
                ),
            ]),
        ],
        examples: [
            "rv proposals",
            "rv proposals approve p-21",
        ]
    )

    static let blocks = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv blocks [--json] [--robot] [--plain] [--no-color]"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--json", description: "JSON array on stdout"),
                HelpRow(name: "--robot", description: "JSON array on stdout"),
                HelpRow(name: "--plain", description: "Disable color"),
                HelpRow(name: "--no-color", description: "Human output without color, even when piped"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "ledger",
                    description: "Denial-only. Paths replace the home prefix with ~"
                ),
            ]),
        ],
        examples: [
            "rv blocks",
            "rv blocks --json",
        ]
    )

    static let host = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv host [list] [--json]"),
                HelpRow(name: "rv host mode [<host>] [--json]"),
                HelpRow(name: "rv host mode <host> <block|off> [--json]"),
            ]),
            HelpSection(heading: "Modes", rows: [
                HelpRow(name: "block", description: "Guard it: rv stops what can't be taken back"),
                HelpRow(name: "off", description: "Remove this host's rv hooks; rv setup skips it"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "owner",
                    description: "Loosening a host asks for device-owner authentication"
                ),
                HelpRow(
                    name: "agents",
                    description: "An agent's block ends on its own after an hour; blocking its own host waits for you"
                ),
                HelpRow(
                    name: "managed",
                    description: "An organization gate keeps enforce for every host"
                ),
                HelpRow(
                    name: "repair",
                    description: "A host set off stays unwired under a later gate: run rv setup"
                ),
                HelpRow(name: "pause", description: "To loosen rv for a while: rv pause 10m, 30m or 1h"),
            ]),
        ],
        examples: [
            "rv host list",
            "rv host mode claude",
            "rv host mode cursor off",
        ]
    )

    static let pause = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv pause [--json]"),
                HelpRow(name: "rv pause <10m|30m|1h>"),
                HelpRow(name: "rv pause --end"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "owner", description: "Pausing asks for Touch ID or your password at your terminal; agents can't pause rv"),
                HelpRow(name: "watch", description: "Every host is watched, not blocked; rv's own files stay protected"),
                HelpRow(name: "back", description: "rv comes back on its own, at most an hour later; --end comes back now"),
            ]),
        ],
        examples: [
            "rv pause 10m",
            "rv pause",
            "rv pause --end",
        ]
    )

    static let observe = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv observe [--json]"),
                HelpRow(name: "rv observe on"),
                HelpRow(name: "rv observe off"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "owner", description: "Turning it on asks for Touch ID or your password at your terminal; agents can't"),
                HelpRow(name: "runs", description: "Every command runs, rv's own files and secret files too, even when rvd is down or slow"),
                HelpRow(name: "log", description: "rv still checks each one: rv log lists what it would have stopped, and why"),
                HelpRow(name: "back", description: "It stays on until rv observe off"),
            ]),
        ],
        examples: [
            "rv observe on",
            "rv observe",
            "rv observe off",
        ]
    )

    static let hooks = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv hooks [--json]"),
                HelpRow(name: "rv hooks <agent> [--json]"),
                HelpRow(name: "rv hooks <agent> <on|watch|off>"),
                HelpRow(name: "rv hooks <agent> watch 30m"),
                HelpRow(name: "rv hooks all <on|watch>"),
                HelpRow(name: "rv hooks fix"),
            ]),
            HelpSection(heading: "Settings", rows: [
                HelpRow(name: "on", description: "rv stops what your stop list stops"),
                HelpRow(name: "watch", description: "Its commands run, and rv logs what it would stop; a time of up to 1h ends by itself"),
                HelpRow(name: "off", description: "Takes rv's hook out of this agent; rv setup leaves it out"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "owner", description: "Watch and off ask for Touch ID or your password at your terminal; on asks nobody"),
                HelpRow(name: "agents", description: "An agent can read this and turn an agent on, for an hour; it can never turn one down"),
                HelpRow(name: "all", description: "Every agent at once: the same as rv observe, or rv pause with a time"),
                HelpRow(name: "fix", description: "Puts back hooks that are gone or old, and tests each one"),
                HelpRow(name: "team", description: "A team policy that keeps rv stopping can't be turned down"),
                HelpRow(name: "stops", description: "What rv stops is rv protect; which agents it stops is rv hooks"),
            ]),
        ],
        examples: [
            "rv hooks",
            "rv hooks codex watch 30m",
            "rv hooks codex on",
        ]
    )

    static let auto = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv auto [--json]"),
                HelpRow(name: "rv auto on"),
                HelpRow(name: "rv auto off"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "what", description: "rv's on-device model also checks what the rules let through, and stops risky ones"),
                HelpRow(name: "model", description: "Runs on this Mac (macOS only); nothing leaves it. rv auto on gets it if it's missing"),
                HelpRow(name: "owner", description: "Turning it off asks for Touch ID or your password at your terminal; agents can't"),
                HelpRow(name: "config", description: "Same switch as judge.mode in config.json: on is live, off is off"),
            ]),
        ],
        examples: [
            "rv auto on",
            "rv auto",
            "rv auto off",
        ]
    )

    static let usage = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv usage [--json]"),
                HelpRow(name: "rv usage 20 a day"),
                HelpRow(name: "rv usage +10 today"),
                HelpRow(name: "rv usage off"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "counts", description: "What agents in the box use, from each agent's own usage report"),
                HelpRow(name: "≈", description: "Plan sign-ins: the same work at API prices. Plans aren't charged per token"),
                HelpRow(name: "line", description: "At 80% rv tells you; at the line new commands, edits and prompts stop"),
                HelpRow(name: "owner", description: "A raise, a higher line or off asks for Touch ID at your terminal; agents can't"),
                HelpRow(name: "amounts", description: "Type them without $: your shell reads $20 as $2 then 0"),
            ]),
        ],
        examples: [
            "rv usage 20 a day",
            "rv usage",
            "rv usage +10 today",
        ]
    )

    static let audit = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv audit [tail] [-n <count>] [--since <duration>] [--kind <kind>]... [--json]"),
                HelpRow(name: "rv audit export [--since <duration>] [--kind <kind>]... [--format rv|ocsf]"),
                HelpRow(name: "rv audit forward [--to <url>] [--header NAME=VALUE]... [--format ocsf|rv] [--from-now]"),
                HelpRow(name: "rv audit forward --install [--to <url>] [--header NAME=${secret:X}]..."),
                HelpRow(name: "rv audit verify [--json]"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "-n, --limit", description: "Newest events to show (default 50)"),
                HelpRow(name: "--since", description: "Only events newer than 30m, 24h, 7d"),
                HelpRow(name: "--kind", description: "Kind or prefix: egress, admission, runtime, workspace, agent, policy, config"),
                HelpRow(name: "--json", description: "JSON array on stdout"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "sources",
                    description: "Joins every rv ledger in ~/.config/rv into one rv.audit.v1 stream"
                ),
                HelpRow(name: "export", description: "JSON Lines, oldest first, for SIEM ingest (OCSF 1.3.0 with --format ocsf)"),
                HelpRow(name: "forward", description: "POSTs new events in batches; cursor advances only on 2xx (at-least-once)"),
                HelpRow(name: "forward --to", description: "https, or http to localhost; default is the org policy audit.forward; fails if the org policy is invalid"),
                HelpRow(name: "--install", description: "macOS LaunchAgent every 5 min; prints a LaunchDaemon template for root"),
                HelpRow(name: "chain", description: "Each audit.jsonl line holds prev, the SHA-256 of the line before it (unkeyed: anchoring needs the forwarded head)"),
                HelpRow(name: "verify", description: "Finds edits, deletions, and reordering that did not recompute the chain; exit 1 at the first break"),
                HelpRow(name: "head", description: "Forwarded events carry rv_chain_head; compare it off-machine to spot a cut or recomputed tail"),
            ]),
        ],
        examples: [
            "rv audit",
            "rv audit --kind egress --since 24h",
            "rv audit export --since 7d > rv-audit.jsonl",
            "rv audit forward --to https://siem.example.com/rv --header 'Authorization=Bearer ${secret:SIEM_TOKEN}'",
            "rv audit forward --install",
            "rv audit verify",
        ]
    )

    static let keep = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv keys add"),
                HelpRow(name: "rv keys add <name>"),
                HelpRow(name: "rv keys add < key.txt"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "provider", description: "Known from the key itself: OpenAI, Anthropic, Stripe, GitHub"),
                HelpRow(name: "check", description: "One read-only call says whether the key works; a rejected key is not kept"),
                HelpRow(name: "clipboard", description: "Wiped after, only if it still holds that key"),
                HelpRow(name: "<name>", description: "Replaces the key rv keeps under that name"),
                HelpRow(name: "owner", description: "Your own terminal only; agents can't keep keys"),
                HelpRow(name: "old name", description: "rv keep still works and does the same"),
            ]),
        ],
        examples: [
            "rv keys add",
            "rv keys add ANTHROPIC_API_KEY",
        ]
    )

    static let secrets = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv secrets [list] [--json]"),
                HelpRow(name: "rv secrets check [<name>...] [--json]"),
                HelpRow(name: "rv secrets add <name> [--gateway <url> --base-url-env <var> | --environment] [--resource-profile <id>]"),
                HelpRow(name: "rv secrets add <name> --provider <id>[:<endpoint>] [--allow <rule>] [--surface <s>] [--base-url-env <var>] [--placeholder-prefix <p>]"),
                HelpRow(name: "rv secrets add <name> --from <ref>"),
                HelpRow(name: "rv secrets providers [<id>] [--json]"),
                HelpRow(name: "rv secrets add <name> [--expires <date>|none] [--refresh <interval>|none]"),
                HelpRow(name: "rv secrets edit <name> --allow <rule> [--remove-allow <rule>]"),
                HelpRow(name: "rv secrets remove <name>"),
                HelpRow(name: "rv secrets oauth-reset <name>"),
                HelpRow(name: "rv secrets scan [<path>...] [--json]"),
                HelpRow(name: "rv secrets describe [--json]"),
                HelpRow(name: "rv secrets import --varlock <.env.schema> [--resource-profile <id>] [--dry-run]"),
                HelpRow(name: "rv secrets hook install | uninstall"),
                HelpRow(name: "rv run --secret <name> -- <command>"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--gateway", description: "https upstream the real value may be sent to"),
                HelpRow(name: "--provider", description: "Expand a provider profile into upstream, surfaces and allow rules; --allow and --surface only narrow it"),
                HelpRow(name: "--from", description: "The value stays in a vault: op://, vault://, aws-sm://, gcp-sm://, azure-kv://, infisical://, bw://; checked before it is saved"),
                HelpRow(name: "--base-url-env", description: "Variable that receives the gateway base URL"),
                HelpRow(name: "--placeholder-prefix", description: "Prefix kept on the placeholder, e.g. sk-"),
                HelpRow(name: "--surface", description: "Where the placeholder is swapped: header (default), query, path; repeatable"),
                HelpRow(name: "--allow", description: "read-only, github-clone, github-read, github-push, or \"GET,HEAD /repos/**\"; repeatable"),
                HelpRow(name: "--environment", description: "Real value in the cage env instead (weaker)"),
                HelpRow(name: "--agent", description: "Only stage for this agent tag (repeatable)"),
                HelpRow(name: "--resource-profile", description: "Wire the secret (or every imported name) into this runtime profile (see `rv init`)"),
                HelpRow(name: "--expires", description: "2026-12-31 or 2026-12-31T18:00:00Z; past it launches fail and the gateway refuses"),
                HelpRow(name: "--refresh", description: "Gateway only: re-read the value this often in running sessions, e.g. 15m"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "use", description: "Run a command with a secret through rv: rv run --secret NAME -- <command>. It gets a stand-in, never the value"),
                HelpRow(name: "config", description: "~/.config/rv/secrets.json; profiles list names in \"secrets\""),
                HelpRow(
                    name: "gateway",
                    description: "Agents hold a per-launch placeholder; rv swaps in the value toward the upstream only"
                ),
                HelpRow(
                    name: "runtime",
                    description: "A placeholder works only from processes of the runtime it was issued to; elsewhere 403"
                ),
                HelpRow(
                    name: "rejected",
                    description: "An upstream 401 reaches the agent as 502 with no challenge; update the value with set"
                ),
                HelpRow(
                    name: "responses",
                    description: "Echoed values, raw, %-encoded, or JSON-escaped, become the placeholder; base64 [rv:redacted]; compressed 502"
                ),
                HelpRow(
                    name: "basic",
                    description: "Basic user:placeholder is decoded and swapped (git over https); encoded placeholders are refused"
                ),
                HelpRow(
                    name: "surfaces",
                    description: "Off its surfaces, or twice on one (a second header), a placeholder is refused with 403"
                ),
                HelpRow(
                    name: "allow",
                    description: "Without rules any method and path is allowed; outside them 403, ambiguous paths 400"
                ),
                HelpRow(
                    name: "rotation",
                    description: "set reaches running gateway sessions on the next request; environment values need a restart"
                ),
                HelpRow(
                    name: "sources",
                    description: "keychain, hostEnvironment, onePassword, vault, aws, infisical, bitwarden, gcp, azure, awsProfile, oauth"
                ),
                HelpRow(
                    name: "aws",
                    description: "awsProfile source + awsSigV4 delivery {upstream, region, service, endpointEnv, allow}: the cage gets a placeholder key id; rv re-signs. Credential-minting services (sts, iam, sso, ...) are refused; read-only is refused for query-protocol services (ec2, sqs, sns, ...)"
                ),
                HelpRow(
                    name: "aws refusals",
                    description: "Another key id is 403 (misuse); signed-chunk uploads 400 (UNSIGNED-PAYLOAD is S3 only); a response with SecretAccessKey is 502; re-read every 5m or a shorter refresh, expired credentials are re-read first"
                ),
                HelpRow(
                    name: "oauth",
                    description: "oauth source {tokenURL, clientID, refreshToken?, clientSecret? {service, account} (at least one), scope}: gateway only; re-minted on the token's lifetime"
                ),
                HelpRow(
                    name: "oauth recovery",
                    description: "retry and fixConfiguration try again; reauthorize and investigate never resend that refresh token until the item holds a new one or `rv secrets oauth-reset <name>` lifts the block (state: ~/.config/rv/secrets-oauth/)"
                ),
                HelpRow(
                    name: "approve",
                    description: "approve [{methods, path}] on gateway or awsSigV4: each matching request needs a human's yes in rv"
                ),
                HelpRow(
                    name: "approve refusals",
                    description: "403 approvalPending + Retry-After until approved, then retry the identical request once; approvalDenied; approvalUnavailable"
                ),
                HelpRow(
                    name: "binaries",
                    description: "binaries [\"/opt/homebrew/bin/gh\"] on gateway or awsSigV4: only processes running, or started by, these spend it"
                ),
                HelpRow(
                    name: "binaries refusal",
                    description: "403 binaryMismatch (misuse); a binary replaced since launch no longer matches; scripts and Xcode shims such as /usr/bin/git are refused at launch (list the real tool)"
                ),
                HelpRow(
                    name: "defaults",
                    description: "OPENAI_API_KEY, ANTHROPIC_API_KEY, STRIPE_SECRET_KEY, GITHUB_TOKEN, GH_TOKEN, VERCEL_TOKEN default to their gateway (any method and path); other names need a delivery or --provider"
                ),
                HelpRow(
                    name: "providers",
                    description: "anthropic, openai, openrouter, github (read + clone, no push), vercel, stripe, npm and pypi (publish only)"
                ),
                HelpRow(name: "describe", description: "Names, descriptions, types, delivery, surfaces, and allow rules for agents; never a value"),
                HelpRow(name: "varlock", description: "import --varlock reads @sensitive, @type, @proxy, and provider refs; @proxy(domain=) imports as gateway, literals are skipped"),
                HelpRow(
                    name: "hook",
                    description: "Adds an rv block to pre-commit that scans staged blobs and prints path:line:rule; the rest of the hook is kept"
                ),
                HelpRow(
                    name: "rules",
                    description: "scan and hook match resolved values plus built-in token patterns (AWS, GitHub, Slack, Stripe, OpenAI, Anthropic, Google, keys, JWT)"
                ),
                HelpRow(
                    name: "allow",
                    description: "You only: silence a pattern hit with an rv-secrets:allow comment or path:rule:line in .rv-secrets-ignore; skip the hook with git config --local rv.secretsScan false. rv stops agents' git config and shell edits of these"
                ),
                HelpRow(
                    name: "audit",
                    description: "rv audit --kind secret.use: forward and outcome records per request; secret.misuse flags policy and runtime refusals (high)"
                ),
            ]),
        ],
        examples: [
            "rv secrets add OPENAI_API_KEY --resource-profile main",
            "rv secrets add GITHUB_TOKEN --provider github",
            "rv secrets check",
            "rv secrets scan .",
            "rv run --secret OPENAI_API_KEY -- codex",
        ]
    )

    static let mcp = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv mcp", description: "On a terminal: every server and what it did last, open to move around in"),
                HelpRow(
                    name: "rv mcp add [<name>|<host>] [--server <name>...] [--preview]",
                    description: "One by name, one you copied, or everything your apps have"),
                HelpRow(name: "rv mcp fix [<server>]", description: "Sign in again, and put back what can't start"),
                HelpRow(name: "rv mcp <server> [off|on [<app>]]", description: "One server: what it reaches, who used it; for one app or everyone"),
                HelpRow(name: "rv mcp <server> changes", description: "What its tools say now, against the wording your agents read"),
                HelpRow(name: "rv mcp remove [<server>|<host>|--apps]", description: "A server, from every agent; or an app, back as it was"),
                HelpRow(name: "rv mcp [list] [--project <dir>] [--json]"),
                HelpRow(name: "rv mcp check [--project <dir>] [--json]"),
            ]),
            HelpSection(heading: "One door down", rows: [
                HelpRow(name: "rv mcp import --host <host> [--server <name>...] [--dry-run]"),
                HelpRow(name: "rv mcp setup --host <host> [--server <name>...] [--rv-path <path>] [--undo]"),
                HelpRow(name: "rv mcp serve --server <name> [--server <name>...]"),
                HelpRow(name: "rv mcp pending | approve <id> [--always] | deny <id>"),
                HelpRow(name: "rv mcp trust"),
                HelpRow(name: "rv mcp connect <server> [--client-id <id>] [--scope <s>] [--no-browser] [--forget]"),
                HelpRow(name: "sudo rv mcp custodian install | uninstall [--purge]; rv mcp custodian status"),
            ]),
            HelpSection(heading: "Tool policy", rows: [
                HelpRow(name: "order", description: "Strictest matching glob or rule (deny > ask > allow), else default"),
                HelpRow(
                    name: "rules",
                    description: "{\"tool\": \"query\", \"when\": {\"/db\": {\"==\": \"prod\"}}}; ops == != < > in glob"
                ),
                HelpRow(name: "missing", description: "A rule never matches an argument the call left out; keep a non-allow default"),
                HelpRow(name: "deny", description: "Hidden from the agent; calls fail"),
                HelpRow(name: "ask", description: "Approved in the host's prompt, or `rv mcp approve`; one identical call"),
                HelpRow(name: "approve", description: "Needs \(OwnerAuthWording.method). A pseudo-terminal cannot approve"),
                HelpRow(name: "secrets", description: "\"secrets\": {\"VAR\": \"NAME\"} or ${secret:NAME} in args; values scrubbed"),
                HelpRow(
                    name: "sandbox",
                    description: "\"sandbox\" cages the server (macOS, Linux 6.7+); \"hosts\" allows those names on port 443 through a proxy"
                ),
                HelpRow(
                    name: "enforcement",
                    description: "sandbox \"enforcement\": \"audit\" lets other hosts through, each one logged as egress.observed"
                ),
                HelpRow(
                    name: "allowed_ips",
                    description: "\"allowed_ips\": {\"<host>\": [\"10.0.5.0/24\"]} lets a listed host reach those private networks (MCP sandbox proxies on macOS and Linux 6.7+; port 443)"
                ),
                HelpRow(
                    name: "defaults",
                    description: "Unlisted tools deny; written allow defaults are ignored. Local servers need a sandbox"
                ),
                HelpRow(name: "toolMode", description: "\"search\" lists only rv_search_tools and rv_call_tool; same policy per call"),
                HelpRow(name: "remote", description: "\"url\": https://… (\"transport\": http|sse, \"headers\" with ${secret:NAME}); no sandbox"),
                HelpRow(name: "oauth", description: "`rv mcp add` signs in first, `rv mcp fix <server>` again; rv stores, sends and refreshes the token"),
            ]),
            HelpSection(heading: "Statuses", rows: [
                HelpRow(name: "governed", description: "Host runs it through `rv mcp serve`"),
                HelpRow(name: "direct", description: "Allowed outside rv by mcp.json \"direct\""),
                HelpRow(name: "bypass", description: "rv has a definition; the host runs it directly"),
                HelpRow(name: "unreviewed", description: "rv has never reviewed it"),
                HelpRow(name: "blocked", description: "Listed in mcp.json \"blocked\""),
                HelpRow(name: "dangling", description: "Routed through rv, but mcp.json has no such server"),
                HelpRow(name: "off", description: "Routed through rv, but `rv mcp serve` will not start it; the row says why"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "config", description: "~/.config/rv/mcp.json (owner-only)"),
                HelpRow(name: "integrity", description: "An outside edit does not launch until `rv mcp trust` (needs you present)"),
                HelpRow(name: "import", description: "Copying a host command into mcp.json needs you present"),
                HelpRow(
                    name: "custodian",
                    description: "Linux: trust and approvals need the key custodian (systemd, PAM), installed once with sudo; signing then asks for your login password at your terminal"
                ),
                HelpRow(name: "limits", description: "A process running as you can still edit or delete ~/.config/rv; rv flags it"),
                HelpRow(
                    name: "hosts",
                    description: "Claude Code, Claude Desktop, Cursor, Codex, OpenCode, Gemini, Antigravity, VS Code, Windsurf, Muse"
                ),
                HelpRow(name: "redaction", description: "Env and header values never shown; credential-like args masked"),
                HelpRow(name: "audit", description: "rv audit tail --kind mcp.call shows every tool call"),
            ]),
        ],
        examples: [
            "rv mcp add --preview",
            "rv mcp add cursor",
            "rv mcp list", "rv mcp check",
        ]
    )

    static let managed = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv managed [status] [--json]"),
                HelpRow(name: "rv managed verify <dir> [--json]"),
                HelpRow(name: "rv managed keygen --out <dir>"),
                HelpRow(name: "rv managed sign <policy.json> --key <org-key.private> [--out <file>]"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "location", description: "\(ManagedPolicyLocation.installedDirectory) (root-owned)"),
                HelpRow(name: "files", description: "policy.json; org-key.pub pins a key, then policy.json.sig is required"),
                HelpRow(name: "rotation", description: "org-key.pub may list several keys, one per line (# comments); any one verifies"),
                HelpRow(name: "serial", description: "A serial lower than one already accepted is a rollback and makes the policy invalid"),
                HelpRow(name: "restrict-only", description: "Org rules only tighten mcp.json, secrets.json and the gate; deny > ask > allow"),
                HelpRow(name: "gate", description: "gate.requirePacks: packs every door applies whatever the user's pack config says; gate.safety: \"strict\" forbids normal safety"),
                HelpRow(name: "invalid", description: "A bad owner, mode, signature, or key disables MCP and secret staging and forces strict safety"),
            ]),
        ],
        examples: [
            "rv managed keygen --out ./org-keys",
            "rv managed sign ./bundle/policy.json --key ./org-keys/org-key.private",
            "rv managed verify ./bundle",
            "rv managed status",
        ]
    )

    static let report = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv report [--json] [--strict]"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "schema", description: "rv.report.v1: version, org policy, config hashes, MCP, secrets, audit"),
                HelpRow(name: "secrets", description: "Names, source kinds, and delivery only; values are never read"),
                HelpRow(name: "--strict", description: "Exit 1 when the machine is not compliant"),
            ]),
        ],
        examples: [
            "rv report",
            "rv report --json",
        ]
    )


    static let login = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv auth [list] [--json] [--robot] [--plain] [--no-color]"),
                HelpRow(name: "rv auth status [<provider>...] [--json] [--robot] [--plain] [--no-color]"),
                HelpRow(name: "rv auth <provider> login [--stdin] [--resource-profile <id>]"),
                HelpRow(name: "rv auth codex login [--api-key | --device-code]"),
                HelpRow(name: "rv auth <provider> logout"),
            ]),
            HelpSection(heading: "Providers", rows: [
                HelpRow(name: "vercel", description: "Vercel (VERCEL_TOKEN, api.vercel.com)"),
                HelpRow(name: "github", description: "GitHub (GITHUB_TOKEN, api.github.com)"),
                HelpRow(name: "claude", description: "Not connected here: Claude signs in inside the box when you run rv claude, and rv never holds that login. rv auth claude logout signs out every box"),
                HelpRow(name: "codex", description: "Codex with your ChatGPT sign-in: runs `codex login` in rv's own folder, never ~/.codex; rv keeps and refreshes it (chatgpt.com). --api-key holds an OpenAI API key instead (OPENAI_API_KEY)"),
                HelpRow(name: "codex-chatgpt", description: "The Codex ChatGPT sign-in alone: rv auth codex-chatgpt logout keeps an API key"),
                HelpRow(name: "agy", description: "Antigravity with a Gemini API key only (GEMINI_API_KEY, generativelanguage.googleapis.com): Google's terms keep its own sign-in inside Antigravity"),
                HelpRow(name: "anthropic", description: "An Anthropic API key (ANTHROPIC_API_KEY, api.anthropic.com) for rv opencode; never a Claude.ai login"),
            ]),
            HelpSection(heading: "Flags", rows: [
                HelpRow(name: "--stdin", description: "Skip importing; read the token from stdin (hidden prompt on a terminal)"),
                HelpRow(name: "--resource-profile", description: "Wire the secret into this runtime profile (see `rv init`)"),
                HelpRow(name: "--api-key", description: "Codex: hold an OpenAI API key instead of the ChatGPT sign-in"),
                HelpRow(name: "--device-code", description: "Codex: sign in with a device code (automatic over ssh)"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "login",
                    description: "Imports an existing CLI login, token environment variable, or `gh auth token`; otherwise reads a hidden prompt or piped stdin"
                ),
                HelpRow(
                    name: "storage",
                    description: "Kept in the Keychain (macOS) or the Secret Service keyring via secret-tool (Linux) as the provider's secret; a new login gets gateway delivery, so agents get a placeholder, never the value"
                ),
                HelpRow(name: "status", description: "Resolves the named (default: connected) logins and shows fingerprints, never values; exit 1 if any fails"),
                HelpRow(name: "logout", description: "Removes the login definition and the rv-stored Keychain value"),
                HelpRow(name: "old names", description: "rv login, rv login connect, rv login logout and rv login check still work and do the same"),
            ]),
        ],
        examples: [
            "rv auth",
            "rv auth vercel login",
            "printf %s \"$VERCEL_TOKEN\" | rv auth vercel login --stdin",
            "rv auth claude login",
            "rv auth status github",
        ]
    )

    static let egress = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv egress pending [--json] [--robot] [--plain] [--no-color]"),
                HelpRow(name: "rv egress show <id> [--json] [--robot] [--plain] [--no-color]"),
                HelpRow(name: "rv egress approve <id>"),
                HelpRow(name: "rv egress deny <id> --reason <text>"),
                HelpRow(name: "rv egress denials [--limit N] [--json] [--robot] [--plain] [--no-color]"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "review",
                    description: "Blocked CONNECTs become scoped host:port proposals; approval loads the rule live"
                ),
                HelpRow(
                    name: "mutations",
                    description: "approve and deny refuse until authenticated service routes land"
                ),
            ]),
        ],
        examples: [
            "rv egress pending",
            "rv egress show <id>",
            "rv egress denials --limit 20",
        ]
    )

    static let operatorHelp = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv operator propose --workspace <path> --kind named --definition <id>"),
                HelpRow(name: "rv operator propose --workspace <path> --kind custom --executable <path> --digest <hex>"),
                HelpRow(name: "rv operator proposal-status <operation-id>"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "review",
                    description: "Proposals are untrusted hints. Nothing launches until the host prepares a description and the device owner authorizes it in RVOperatorUI"
                ),
            ]),
        ],
        examples: [
            "rv operator propose --workspace /tmp/p --kind named --definition test-agent",
        ]
    )

    /// Retired with the plain stop (18 Dec); hidden from help.
    static let allowOnce = retiredCodes(usage: "rv unlock <code>")

    /// `rv unlock` and `rv wait`: rv stops print no codes.
    private static func retiredCodes(usage: String) -> HelpViewModel {
        HelpViewModel(
            title: "",
            blurb: "",
            sections: [
                HelpSection(heading: "Usage", rows: [HelpRow(name: usage)]),
                HelpSection(heading: "Notes", rows: [
                    HelpRow(name: "retired", description: NoCodes.line),
                ]),
            ]
        )
    }

    static let packs = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv packs [list] [--all] [--enabled] [--category <c>] [--search <text>] [--verbose] [--json]"),
                HelpRow(name: "rv packs enable <pack>"),
                HelpRow(name: "rv packs disable <pack> [--propose]", description: "Asks the owner; off a terminal or with --propose, files a proposal"),
                HelpRow(name: "rv packs info <pack>"),
                HelpRow(name: "rv packs test <pack|file.json>"),
                HelpRow(name: "rv packs new <name>", description: "Start your own pack in ~/.config/rv/packs"),
            ]),
        ],
        examples: [
            "rv packs",
            "rv packs enable core.git",
            "rv packs test database.redis",
        ]
    )

    static let protect = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv protect", description: "What rv is protecting, and tools on this Mac it could"),
                HelpRow(name: "rv protect --all", description: "Every tool rv can protect, by kind"),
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

    static let scan = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv scan [sessions] [path] [--host <host>] [--days N] [--all]"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "sessions",
                    description: "Offline host session stores; deny-only findings. Not a repo scanner."
                ),
            ]),
        ],
        examples: [
            "rv scan",
            "rv scan sessions ~/.pi",
        ]
    )

    static let policy = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: UsageRows.under(Policy.self)),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "draft",
                    description: "A plain sentence to a typed rule preview: git push, reset, clean or restore, rm or mv. Rules only add stops; an allow rule never loosens rv or a pack."
                ),
                HelpRow(
                    name: "apply",
                    description: "Previews a shared policy.toml merged into the machine (or --repo) layer; --save writes it after owner approval."
                ),
                HelpRow(
                    name: "rollback",
                    description: "Previews the restore (effective-rule diff and risk); --save re-submits it as a new head after owner approval. A restore that drops or relaxes a deny or ask is refused (exit 2)."
                ),
                HelpRow(
                    name: "status",
                    description: "Asks rvd whether it loads the current machine and repo policy, and which revisions. rvd re-reads policy on every evaluation; a policy it cannot load denies every action (typed-rules-invalid), never an earlier one. Exit 1 when the load fails; exit 3 whenever rvd did not answer, unreachable or busy (the report is then this CLI's own view, loaded or failed, unconfirmed by rvd). --wait on a save blocks until rvd loads it (--wait-timeout, default 10s)."
                ),
                HelpRow(
                    name: "ceiling",
                    description: "ceiling.toml: deny/ask rules every evaluation applies on top of the layers, plus optional egress.hosts for approvals. Saves that ask where it denies are refused; check prints a witness to rv explain."
                ),
            ]),
        ],
        examples: [
            "rv policy show",
            "rv policy draft 'never force-push to main'",
            "rv policy rollback r2",
            "rv policy check --ceiling",
        ]
    )

    static let allowlist = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: [
                HelpRow(name: "rv allowlist list"),
                HelpRow(name: "rv allowlist add <rule> --reason <reason> [--propose]"),
                HelpRow(name: "rv allowlist add-command <command> --reason <reason> [--propose]"),
                HelpRow(name: "rv allowlist remove <rule>"),
                HelpRow(name: "rv allowlist validate"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(
                    name: "--propose",
                    description: "An exception is looser: send it to the owner as a proposal (what an agent runs); rv proposals shows it"
                ),
            ]),
        ],
        examples: [
            "rv allowlist list",
        ]
    )
}
