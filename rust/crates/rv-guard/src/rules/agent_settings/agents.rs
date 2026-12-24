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
    let from = |at: usize| words.get(at..).unwrap_or(&[]).to_vec();
    if let Some(tool) = by_path(first) {
        return Some(Started { tool, args: from(1) });
    }
    if !starts_others(&base(first).to_ascii_lowercase()) {
        return None;
    }
    let mut packages = false;
    let mut before = "";
    for (at, word) in words.iter().enumerate() {
        // `uvx --from 'mcp[cli]' mcp install`: the package, then the program.
        let is_value = matches!(before, "--from" | "--with" | "-p" | "--package");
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
                hidden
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
        if self.only_asks() {
            return None;
        }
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
            Tool::Pi => ["--no-extensions", "-ne"].into_iter().find(|option| has(option)),
            Tool::Opencode => has("--pure").then_some("--pure"),
            Tool::Openclaw => {
                after(&said, &["plugins", "disable"]).is_some().then_some("plugins disable")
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

    /// `claude --version`, `claude mcp list`, `codex login`: no agent runs.
    fn only_asks(&self) -> bool {
        const QUIET: [&str; 14] = [
            "mcp",
            "doctor",
            "auth",
            "login",
            "logout",
            "update",
            "upgrade",
            "--version",
            "-v",
            "-V",
            "--help",
            "-h",
            "help",
            "completion",
        ];
        self.args.first().is_some_and(|word| QUIET.contains(&word.as_str()))
    }
}

/// Variables that send an agent to other settings than the ones rv is in.
pub(super) fn moves_settings(tool: Tool, name: &str) -> bool {
    match tool {
        Tool::Claude => matches!(
            name,
            "HOME"
                | "CLAUDE_CONFIG_DIR"
                | "CLAUDE_CODE_SIMPLE"
                | "CLAUDE_CODE_SAFE_MODE"
                | "SHELLOPTS"
        ),
        Tool::Codex => matches!(name, "HOME" | "CODEX_HOME"),
        Tool::Pi => matches!(name, "HOME" | "PI_CODING_AGENT_DIR"),
        Tool::Opencode => matches!(name, "HOME" | "XDG_CONFIG_HOME" | "OPENCODE_PURE"),
        Tool::Installer | Tool::InstallsAlways | Tool::Other => false,
        _ => name == "HOME",
    }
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
