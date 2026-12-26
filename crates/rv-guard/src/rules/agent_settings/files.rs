//! The files that say which MCP servers and hooks an agent runs.

use rv_core::ToolCall;
use rv_shell::Run;

use crate::rules::rv_itself::spots::{Fit, Name};
use crate::rules::rv_itself::touch::{How, Touch};
use crate::{Around, places};

/// What a settings file decides.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Holds {
    /// The line that calls rv. In the home folder only.
    HookLine,
    /// MCP servers, which are programs the agent starts by itself.
    Servers,
}

/// Files that name MCP servers, in whatever folder they are.
const SERVERS_ANYWHERE: [&str; 12] = [
    ".mcp.json",
    ".claude.json",
    ".cursor/mcp.json",
    ".vscode/mcp.json",
    ".gemini/settings.json",
    "opencode.json",
    "opencode.jsonc",
    ".codex/config.toml",
    ".claude-plugin/plugin.json",
    "claude_desktop_config.json",
    ".codeium/windsurf/mcp_config.json",
    "code/user/mcp.json",
];

/// The same, in the home folder.
const SERVERS_AT_HOME: [&str; 5] = [
    ".claude/plugins",
    ".gemini/antigravity/mcp_config.json",
    ".gemini/config/mcp_config.json",
    ".cursor/plugins",
    ".grok/config.toml",
];

/// The files and folders `rv setup` writes to, and those in which an agent
/// switches hooks or plugins off.
const HOOK_LINES: [&str; 18] = [
    ".claude/settings.json",
    ".claude/settings.local.json",
    ".codex/hooks.json",
    ".cursor/hooks.json",
    ".gemini/config/hooks.json",
    ".grok/hooks",
    ".config/opencode/plugins/rv.js",
    ".config/opencode/plugins/rv-guard.js",
    ".pi/agent/extensions/rv.js",
    ".pi/agent/extensions/rv-guard.js",
    ".pi/agent/extensions/rv-guard.ts",
    ".pi/agent/settings.json",
    ".hermes/plugins/rv",
    ".hermes/plugins/rv-guard",
    ".hermes/config.yaml",
    ".openclaw/extensions/rv",
    ".openclaw/extensions/rv-guard",
    ".openclaw/openclaw.json",
];

const MORE_HOOK_LINES: [&str; 4] = [
    ".config/muse/settings.json",
    ".config/muse/rv-hooks.json",
    ".config/muse/rv2-hooks.json",
    ".gemini/config/plugins/rv",
];

/// Settings an organization puts on the computer for every agent on it.
const MANAGED: [&str; 4] = [
    "/library/application support/claudecode",
    "/etc/claude-code",
    "/library/application support/cursor/hooks.json",
    "/etc/cursor/hooks.json",
];

/// What the command's change to a file decides, or `None`.
pub(super) fn changed(touch: &Touch, run: &Run, call: &ToolCall, around: &Around) -> Option<Holds> {
    if !touch.how.changes() {
        return None;
    }
    let name = &touch.name;
    let whole = touch.deep && matches!(touch.how, How::Removes | How::Writes | How::Marks);
    // An archive may hold any file. `unzip skill.zip -d ~/.claude/skills`
    // goes past the settings, `-d ~/.claude` may go over them.
    let unpacks = matches!(run.program(), "tar" | "bsdtar" | "unzip");
    let is_its_folder = |spot: &str| {
        let folder = spot.rsplit_once('/').map(|(folder, _)| folder);
        folder.is_some_and(|folder| name.in_home(folder) == Some(Fit::Inside))
    };
    named(name, around, |fit, spot, at_home| match fit {
        Fit::Inside => true,
        // A folder above the file goes as a whole, and the file with it.
        // In a project, only when the file is there: `rm -r .vscode` is
        // otherwise nobody's business.
        Fit::Holds if whole => {
            at_home
                || touch.how == How::Writes
                || places::of_word(&touch.text, run, call, around).is_some_and(|folder| {
                    spot.rsplit('/').next().is_some_and(|file| folder.join(file).exists())
                })
        }
        Fit::Holds => unpacks && at_home && is_its_folder(spot),
    })
}

/// What a file decides, by its name alone.
pub(super) fn of(name: &Name, around: &Around) -> Option<Holds> {
    named(name, around, |fit, _, _| fit == Fit::Inside)
}

fn named(name: &Name, around: &Around, counts: impl Fn(Fit, &str, bool) -> bool) -> Option<Holds> {
    let at_home = |spot: &str| name.in_home(spot).is_some_and(|fit| counts(fit, spot, true));
    let hook_lines = || HOOK_LINES.iter().chain(&MORE_HOOK_LINES);
    let is_really = |spot: &&str| around.home.join(spot);
    if hook_lines().any(|spot| at_home(spot)) || name.is_really(hook_lines().map(is_really)) {
        return Some(Holds::HookLine);
    }
    let anywhere = |spot: &&str| name.in_any(spot).is_some_and(|fit| counts(fit, spot, false));
    let managed = |spot: &&str| {
        name.in_folder(std::path::Path::new(spot)).is_some_and(|fit| fit == Fit::Inside)
    };
    let at_homes = || SERVERS_AT_HOME.iter().chain(&[".claude.json", ".mcp.json"]);
    let servers = SERVERS_ANYWHERE.iter().any(anywhere)
        || at_homes().any(|spot| at_home(spot))
        || name.is_really(at_homes().map(is_really))
        || MANAGED.iter().any(managed);
    servers.then_some(Holds::Servers)
}

/// A file that a shell reads when it starts, so that what is in it holds for
/// every agent started from then on.
pub(super) fn is_shell_startup(name: &Name) -> bool {
    const FILES: [&str; 11] = [
        ".zshrc",
        ".zshenv",
        ".zprofile",
        ".zlogin",
        ".bashrc",
        ".bash_profile",
        ".bash_login",
        ".profile",
        ".config/fish/config.fish",
        ".config/fish/conf.d",
        ".config/environment.d",
    ];
    FILES.iter().any(|spot| name.in_home(spot) == Some(Fit::Inside))
}

/// A project's own settings file for an agent that has hooks.
pub(super) fn is_project_settings(name: &Name) -> bool {
    [".claude/settings.json", ".claude/settings.local.json"]
        .iter()
        .any(|spot| name.in_any(spot) == Some(Fit::Inside))
}

/// Whether a change to this may change the settings that a project has for an
/// agent: `files` are theirs, and a folder such as `.claude` may bring one.
pub(super) fn is_or_holds(name: &Name, files: &[&str], deep: bool) -> bool {
    files.iter().any(|spot| match name.in_any(spot) {
        Some(Fit::Inside) => true,
        Some(Fit::Holds) => deep,
        None => false,
    })
}

/// Whether text that goes into an agent's settings switches its hooks off:
/// by the setting itself, or by a variable that Claude sets for every hook
/// and with which a shell runs nothing.
pub(super) fn switches_hooks_off(text: &str) -> bool {
    const VARIABLES: [&str; 6] = [
        "SHELLOPTS",
        "BASH_ENV",
        "CLAUDE_CODE_SIMPLE",
        "CLAUDE_CODE_SAFE_MODE",
        "CLAUDE_CONFIG_DIR",
        "allowManagedHooksOnly",
    ];
    // `"\u0064isableAllHooks"` is the same key to a JSON reader.
    if text.contains("\\u00") {
        return true;
    }
    if VARIABLES.iter().any(|name| text.contains(name)) {
        return true;
    }
    text.match_indices("disableAllHooks").any(|(at, name)| {
        let rest = text.get(at + name.len()..).unwrap_or("");
        let value = rest.trim_start_matches(['"', '\'', '\\', ' ', ':', '=', ']', ',', '\t', '\n']);
        !value.starts_with("false") && !value.is_empty()
    })
}
