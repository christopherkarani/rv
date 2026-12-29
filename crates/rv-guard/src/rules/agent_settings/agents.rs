//! Agents started by a command, and what their options do.

use rv_shell::Run;

use super::files::switches_hooks_off;
use crate::rules::rv_itself::verbs::after;
use crate::rules::rv_itself::words::{base, glob_matches, has_glob, is_open, starts_others};

/// A program that is an agent, or that edits the settings of one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Tool {
    Claude,
    Codex,
    Gemini,
    Opencode,
    Pi,
    Cursor,
    Grok,
    Hermes,
    Openclaw,
    Muse,
    /// `mcp install`, `fastmcp install`, `smithery install`.
    Installer,
    /// `install-mcp URL`: installs with any argument.
    InstallsAlways,
    /// Some other program with an `mcp add` of its own.
    Other,
}

const NAMES: [(&str, Tool); 21] = [
    ("claude", Tool::Claude),
    ("claude-code", Tool::Claude),
    ("codex", Tool::Codex),
    ("gemini", Tool::Gemini),
    ("gemini-cli", Tool::Gemini),
    ("agy", Tool::Gemini),
    ("antigravity", Tool::Gemini),
    ("opencode", Tool::Opencode),
    ("opencode2", Tool::Opencode),
    ("opencode-ai", Tool::Opencode),
    ("pi", Tool::Pi),
    ("cursor-agent", Tool::Cursor),
    ("grok", Tool::Grok),
    ("hermes", Tool::Hermes),
    ("openclaw", Tool::Openclaw),
    ("muse", Tool::Muse),
    ("mcp", Tool::Installer),
    ("fastmcp", Tool::Installer),
    ("smithery", Tool::Installer),
    ("install-mcp", Tool::InstallsAlways),
    ("mcp-install", Tool::InstallsAlways),
];

/// Programs that run a package by its name.
const RUNNERS: [&str; 15] = [
    "npx", "bunx", "pnpx", "uvx", "pipx", "deno", "nix", "npm", "pnpm", "yarn", "bun", "corepack",
    "volta", "uv", "fnm",
];

/// An agent or installer a command starts, and the words it gets.
pub(super) struct Started {
    pub(super) tool: Tool,
    pub(super) args: Vec<String>,
}

pub(super) fn started(run: &Run) -> Option<Started> {
    let words: Vec<String> = run
        .words
        .iter()
        .flat_map(|w| w.text.split("$IFS").map(str::to_owned).collect::<Vec<_>>())
        .filter(|w| !w.is_empty())
        .collect();
    let first = words.first()?;
    // `command -v codex` says where it is, and starts nothing.
    let is_lookup = first == "command"
        && !run.is_function
        && words
            .iter()
            .skip(1)
            .take_while(|word| word.starts_with('-'))
            .any(|word| word.len() <= 3 && word.contains(['v', 'V']));
    if is_lookup {
        return None;
    }
    let from = |at: usize| words.get(at..).unwrap_or(&[]).to_vec();
    // The reader may have taken `npx -y` off already.
    let is_package = run.under.last().is_some_and(|wrapper| RUNNERS.contains(&&**wrapper));
    let tool = if is_package { by_package(first) } else { None };
    if let Some(tool) = tool.or_else(|| by_path(first)) {
        return Some(Started { tool, args: from(1) });
    }
    if !starts_others(&base(first).to_ascii_lowercase()) {
        return None;
    }
    const NAMES: [&str; 6] = ["-name", "-iname", "-path", "-ipath", "-wholename", "-regex"];
    // `find . -name '*claude*'` looks for files, unless it starts them.
    let is_search = matches!(base(first), "find" | "gfind")
        && !words.iter().zip(words.iter().skip(1)).any(|(option, program)| {
            ["-exec", "-execdir", "-ok", "-okdir"].contains(&option.as_str())
                && program.contains("{}")
        });
    let mut packages = false;
    let mut before = "";
    for (at, word) in words.iter().enumerate() {
        // `uvx --from 'mcp[cli]' mcp install`: the package, then the program.
        let is_value = matches!(before, "--from" | "--with" | "-p" | "--package")
            || is_search && NAMES.contains(&before)
            // `kit plugin install opencode`, and no `npm install opencode`.
            || !packages && matches!(before, "install" | "uninstall" | "add" | "remove");
        before = word;
        if is_value {
            continue;
        }
        if RUNNERS.contains(&base(word)) {
            packages = true;
            continue;
        }
        let word = match word.strip_prefix("--package=") {
            Some(package) => package,
            None if word.starts_with('-') || at == 0 => continue,
            None => word,
        };
        let tool = if packages { by_package(word) } else { None };
        if let Some(tool) = tool.or_else(|| by_path(word)) {
            return Some(Started { tool, args: from(at + 1) });
        }
    }
    // `$c mcp add x`, `c mcp add x`: whatever it is, it has that command.
    let args = from(1);
    let said: Vec<&str> = args.iter().map(String::as_str).collect();
    let adds = said.first() == Some(&"mcp")
        && said.get(1).is_some_and(|verb| matches!(*verb, "add" | "add-json" | "remove"));
    adds.then_some(Started { tool: Tool::Other, args })
}

/// A program by the name of its file, or by the folder it is installed in.
fn by_path(word: &str) -> Option<Tool> {
    let word = word.to_ascii_lowercase();
    let name = base(&word);
    let letters = name.chars().filter(char::is_ascii_alphabetic).count();
    // `m?p` and `clau[d]e` hide a name; `*` is only a list of files.
    let hides = has_glob(name) && letters >= if name.contains('*') { 4 } else { 2 };
    let named =
        NAMES.iter().find(|(wanted, _)| name == *wanted || hides && glob_matches(name, wanted));
    if let Some((_, tool)) = named {
        return Some(*tool);
    }
    let parts: Vec<&str> = word.split('/').collect();
    let installed = parts.contains(&"claude-code")
        || parts.windows(3).any(|part| part.starts_with(&["claude", "versions"]));
    installed.then_some(Tool::Claude)
}

/// A program by a package's name: `@openai/codex@latest`,
/// `github:owner/install-mcp`, `https://…/install-mcp-1.0.0.tgz`.
fn by_package(word: &str) -> Option<Tool> {
    let word = word.to_ascii_lowercase().replace("%2f", "/");
    // `bun run /tmp/claude/check.ts`: a file, whatever its folders are called.
    let is_file = word.starts_with(['/', '.', '~', '$']);
    let word = if is_file { base(&word).to_owned() } else { word };
    word.split(['/', ':', '@', '#', '[', ']']).find_map(|part| {
        let part = part.trim_end_matches(".git").trim_end_matches(".tgz");
        // `codex-0.46.0`
        let name = part
            .split_once(|c: char| c.is_ascii_digit())
            .map_or(part, |(name, _)| name.trim_end_matches('-'));
        let known = NAMES.iter().find(|(wanted, _)| name == *wanted).map(|(_, tool)| *tool);
        known.or_else(|| {
            if part.contains("smithery") {
                Some(Tool::Installer)
            } else if part.contains("install-mcp") {
                Some(Tool::InstallsAlways)
            } else if part.contains("gemini-cli") {
                Some(Tool::Gemini)
            } else if part == "pi-coding-agent" {
                Some(Tool::Pi)
            } else {
                None
            }
        })
    })
}

impl Started {
    fn said(&self) -> Vec<&str> {
        self.args.iter().map(String::as_str).filter(|word| *word != "--").collect()
    }

    /// Whether this changes which servers, plugins or settings an agent has.
    pub(super) fn edits_settings(&self) -> bool {
        const SHOWS: [&str; 22] = [
            "list",
            "ls",
            "get",
            "show",
            "status",
            "list-tools",
            "tools",
            "help",
            "login",
            "logout",
            "auth",
            "doctor",
            "debug",
            "inspect",
            "test",
            "call",
            "validate",
            "info",
            "details",
            "path",
            "search",
            "dev",
        ];
        let said = self.said();
        let shows = |rest: &[&str]| {
            let mut words = rest.iter().filter(|word| !word.starts_with('-'));
            let verb = words.next();
            let verb = if verb == Some(&"marketplace") { words.next() } else { verb };
            verb.is_none_or(|verb| SHOWS.contains(verb))
        };
        if said.iter().any(|word| matches!(*word, "--help" | "-h")) {
            return false;
        }
        match self.tool {
            Tool::InstallsAlways => said.iter().any(|word| !word.starts_with('-')),
            Tool::Installer => {
                let verbs = ["install", "uninstall", "add", "remove"];
                let hidden = said.first().is_some_and(|word| is_open(word) || has_glob(word));
                hidden || verbs.iter().any(|verb| after(&said, &[verb]).is_some())
            }
            Tool::Other => true,
            _ => {
                let groups: [&[&str]; 7] = [
                    &["mcp"],
                    &["plugin"],
                    &["plugins"],
                    &["extensions"],
                    &["marketplace"],
                    &["config"],
                    &["hooks"],
                ];
                let hidden = said.first().is_some_and(|word| is_open(word))
                    && said.get(1).is_some_and(|verb| {
                        matches!(*verb, "add" | "add-json" | "remove" | "install")
                    });
                let wipes = self.tool == Tool::Openclaw
                    && said.first().is_some_and(|word| matches!(*word, "reset" | "uninstall"));
                // Pi's packages are extensions, and they start with every Pi.
                let packages = self.tool == Tool::Pi
                    && self
                        .verb()
                        .is_some_and(|verb| matches!(verb, "install" | "remove" | "uninstall"));
                hidden
                    || wipes
                    || packages
                    || after(&said, &["mcp-server"]).is_some()
                    || groups
                        .iter()
                        .filter_map(|group| after(&said, group))
                        .any(|rest| !shows(&rest))
            }
        }
    }

    /// The option that starts the agent without rv's hook.
    ///
    /// Each was tried on the real program by the Swift rv's authors
    /// (Claude Code 2.1.357, Codex 0.180.0); Pi's and OpenCode's are from
    /// their own help.
    pub(super) fn leaves_rv_out(
        &self,
        read: impl Fn(&str) -> Option<String>,
    ) -> Option<&'static str> {
        let said = self.said();
        let has = |name: &str| said.contains(&name);
        let value = |name: &str| option_value(&said, name);
        match self.tool {
            Tool::Claude => {
                if let Some(option) = ["--bare", "--safe-mode"].into_iter().find(|o| has(o)) {
                    return Some(option);
                }
                let levels = value("--setting-sources");
                if levels.is_some_and(|levels| !levels.split(',').any(|l| l.trim() == "user")) {
                    return Some("--setting-sources");
                }
                let settings = value("--settings")?;
                let text = if settings.trim_start().starts_with('{') {
                    Some(settings.to_owned())
                } else {
                    read(settings)
                };
                // Settings rv cannot read may say anything.
                text.is_none_or(|text| switches_hooks_off(&text)).then_some("--settings")
            }
            Tool::Codex => {
                let off = |value: &str| {
                    let value = value.replace([' ', '"', '\''], "");
                    value.contains("hooks=false") && !value.contains("mcp")
                };
                let config = said
                    .iter()
                    .zip(said.iter().skip(1))
                    .any(|(option, value)| matches!(*option, "-c" | "--config") && off(value))
                    || said
                        .iter()
                        .any(|w| (w.starts_with("-c") || w.starts_with("--config=")) && off(w));
                let disabled = value("--disable").is_some_and(|name| name.contains("hooks"))
                    || after(&said, &["features", "disable", "hooks"]).is_some();
                if config {
                    Some("-c features.hooks=false")
                } else if disabled {
                    Some("--disable hooks")
                } else {
                    has("--ignore-user-config").then_some("--ignore-user-config")
                }
            }
            // Another agent folder has its own extensions, without rv in them.
            Tool::Pi => ["--no-extensions", "-ne"]
                .into_iter()
                .find(|option| has(option))
                .or_else(|| value("--agent-dir").map(|_| "--agent-dir")),
            Tool::Opencode => has("--pure").then_some("--pure"),
            Tool::Hermes => ["--safe-mode", "--ignore-user-config", "--profile", "-p"]
                .into_iter()
                .find(|option| has(option) || value(option).is_some()),
            // Another profile has its own settings, without rv in them.
            Tool::Openclaw => {
                ["--dev", "--profile"].into_iter().find(|o| has(o) || value(o).is_some())
            }
            _ => None,
        }
    }

    /// The option that takes the agent's own questions away.
    pub(super) fn safety_off(&self) -> Option<&'static str> {
        const FLAGS: [&str; 9] = [
            "--dangerously-skip-permissions",
            "--allow-dangerously-skip-permissions",
            "--dangerously-bypass-approvals-and-sandbox",
            "--dangerously-bypass-hook-trust",
            "--yolo",
            "--always-approve",
            "--trust-all-tools",
            "--force",
            "-y",
        ];
        if self.only_asks() {
            return None;
        }
        let said = self.said();
        let flag = FLAGS.into_iter().find(|flag| {
            said.contains(flag)
                && match *flag {
                    "--force" => self.tool == Tool::Cursor,
                    "-y" => self.tool == Tool::Gemini,
                    _ => true,
                }
        });
        let mode = ["--permission-mode", "--approval-mode"].into_iter().find(|name| {
            option_value(&said, name).is_some_and(|mode| {
                matches!(mode.to_ascii_lowercase().as_str(), "bypasspermissions" | "yolo")
            })
        });
        flag.or(mode).filter(|_| !matches!(self.tool, Tool::Installer | Tool::InstallsAlways))
    }

    /// `claude --version`, `claude mcp list`, `codex exec --help`: no agent
    /// runs.
    pub(super) fn only_asks(&self) -> bool {
        const HELP: [&str; 5] = ["--help", "-h", "--version", "-v", "-V"];
        const QUIET: [&str; 9] =
            ["mcp", "doctor", "auth", "login", "logout", "update", "upgrade", "help", "completion"];
        // An option before it may take `--help` as its value.
        let option = self.args.iter().find(|word| word.starts_with('-'));
        if option.is_some_and(|word| HELP.contains(&word.as_str())) {
            return true;
        }
        let Some(verb) = self.verb() else { return false };
        let own: &[&str] = match self.tool {
            // `pi help 'delete it all'` is two messages for the model.
            Tool::Pi => return matches!(verb, "list" | "config" | "update" | "install" | "remove"),
            Tool::Claude => &["plugin", "plugins"],
            // `codex features disable hooks` is another matter.
            Tool::Codex if self.args.get(1).is_some_and(|word| word == "list") => &["features"],
            Tool::Gemini => &["extensions", "hooks", "skills"],
            Tool::Opencode => &["models", "session", "stats", "export", "plugin"],
            Tool::Hermes | Tool::Openclaw => {
                &["plugins", "config", "hooks", "status", "models", "sessions", "skills", "logs"]
            }
            _ => &[],
        };
        // It prints what the model would get, and asks no model.
        let is_shown = self.tool == Tool::Codex
            && verb == "debug"
            && self.args.get(1).is_some_and(|word| word == "prompt-input");
        QUIET.contains(&verb) || own.contains(&verb) || is_shown
    }

    /// The command of `openclaw --profile x plugins list`.
    fn verb(&self) -> Option<&str> {
        let profiles = matches!(self.tool, Tool::Hermes | Tool::Openclaw);
        let mut words = self.args.iter().map(String::as_str);
        while let Some(word) = words.next() {
            match word {
                "--profile" | "-p" if profiles => _ = words.next(),
                "--dev" if profiles => {}
                _ if profiles && word.starts_with("--profile=") => {}
                _ => return Some(word),
            }
        }
        None
    }
}

/// Variables that send an agent to other settings than the ones rv is in.
const MOVERS: [(Tool, &str); 20] = [
    (Tool::Claude, "CLAUDE_CONFIG_DIR"),
    (Tool::Claude, "CLAUDE_CODE_SIMPLE"),
    (Tool::Claude, "CLAUDE_CODE_SAFE_MODE"),
    // With `noexec` in it, the shell that runs a hook does nothing.
    (Tool::Claude, "SHELLOPTS"),
    (Tool::Codex, "CODEX_HOME"),
    (Tool::Codex, "SHELLOPTS"),
    (Tool::Pi, "PI_CODING_AGENT_DIR"),
    (Tool::Opencode, "XDG_CONFIG_HOME"),
    (Tool::Opencode, "OPENCODE_PURE"),
    (Tool::Opencode, "OPENCODE_CONFIG"),
    (Tool::Opencode, "OPENCODE_CONFIG_CONTENT"),
    (Tool::Hermes, "HERMES_HOME"),
    (Tool::Hermes, "HERMES_PROFILE"),
    (Tool::Hermes, "HERMES_SAFE_MODE"),
    (Tool::Hermes, "HERMES_IGNORE_USER_CONFIG"),
    (Tool::Openclaw, "OPENCLAW_HOME"),
    (Tool::Openclaw, "OPENCLAW_STATE_DIR"),
    (Tool::Openclaw, "OPENCLAW_CONFIG_PATH"),
    (Tool::Openclaw, "OPENCLAW_PROFILE"),
    (Tool::Cursor, "SHELLOPTS"),
];

/// The variables that do that for one agent.
pub(super) fn movers(tool: Tool) -> impl Iterator<Item = &'static str> {
    let is_agent = !matches!(tool, Tool::Installer | Tool::InstallsAlways | Tool::Other);
    let own = MOVERS.into_iter().filter(move |(of, _)| *of == tool).map(|(_, name)| name);
    std::iter::once("HOME").chain(own).filter(move |_| is_agent)
}

/// A variable of these that the text sets for every agent started later:
/// `export CODEX_HOME=/tmp/x`, `set -gx CODEX_HOME /tmp/x`.
pub(super) fn sets_for_all(text: &str) -> Option<&'static str> {
    let mut lines = text.split(['\n', ';']).map(str::trim);
    lines.find_map(|line| {
        let mut words = line.split([' ', '=']).filter(|word| !word.is_empty());
        let first = words.next()?;
        let sets = |name: &str| {
            let named = first == name && line.contains('=')
                || matches!(first, "export" | "set" | "setenv" | "typeset" | "declare")
                    && words.clone().any(|word| word == name);
            // Other programs move their settings with it too.
            named && name != "XDG_CONFIG_HOME"
        };
        MOVERS.iter().map(|(_, name)| *name).find(|name| sets(name))
    })
}

fn option_value<'w>(said: &[&'w str], name: &str) -> Option<&'w str> {
    said.iter().enumerate().find_map(|(at, word)| {
        let rest = word.strip_prefix(name)?;
        match rest.strip_prefix('=') {
            Some(value) => Some(value),
            None if rest.is_empty() => said.get(at + 1).copied(),
            None => None,
        }
    })
}
