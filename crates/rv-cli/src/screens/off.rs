//! A project's own settings can keep an agent from asking rv, and those come
//! along with a clone.

use std::path::{Path, PathBuf};

use rv_core::{Host, Paths};
use rv_guard::rules::agent_settings::turns_hooks_off;
use rv_hooks::wiring::{leaves_out_opencode_plugin, turns_codex_hooks_off};

use crate::look::{self, agent};

/// An agent that does not ask rv in a folder.
pub(super) struct Off {
    pub(super) host: Host,
    /// `Take disableAllHooks out of ~/shop/.claude/settings.json`
    pub(super) then: String,
}

impl Off {
    /// `This project keeps Claude from asking rv`
    pub(super) fn says(&self) -> String {
        format!("This project keeps {} from asking rv", agent(self.host))
    }
}

/// The agents that do not ask rv in this folder, each one once.
pub(super) fn here(here: &Path, paths: &Paths) -> Vec<Off> {
    const FILES: [(Host, &str); 7] = [
        (Host::Claude, ".claude/settings.json"),
        (Host::Claude, ".claude/settings.local.json"),
        (Host::Codex, ".codex/config.toml"),
        (Host::Opencode, "opencode.json"),
        (Host::Opencode, "opencode.jsonc"),
        (Host::Opencode, ".opencode/opencode.json"),
        (Host::Opencode, ".opencode/opencode.jsonc"),
    ];
    let mut found: Vec<Off> = Vec::new();
    for folder in here.ancestors().take_while(|folder| *folder != paths.home()) {
        for (host, name) in FILES {
            let file = folder.join(name);
            let Ok(text) = std::fs::read_to_string(&file) else { continue };
            let Some(what) = what_is_off(host, &text) else { continue };
            let file = look::place(&file, paths.home());
            match found.iter_mut().find(|off| off.host == host) {
                Some(off) => off.then.push_str(&format!(", and {what} out of {file}")),
                None => found.push(Off { host, then: format!("Take {what} out of {file}") }),
            }
        }
    }
    found
}

/// The part of an agent's settings that keeps it from asking rv.
fn what_is_off(host: Host, settings: &str) -> Option<String> {
    match host {
        Host::Claude => turns_hooks_off(settings).then(|| "disableAllHooks".to_owned()),
        Host::Codex => turns_codex_hooks_off(settings).then(|| "hooks = false".to_owned()),
        Host::Opencode => leaves_out_opencode_plugin(settings).map(|entry| look::plain(&entry)),
        _ => None,
    }
}

/// The agents that a variable sends to another folder for their settings than
/// the one `rv setup` writes to, and why that matters.
pub(super) fn elsewhere(paths: &Paths) -> Vec<(Host, String)> {
    const VARIABLES: [(&str, Host, &str); 6] = [
        ("CLAUDE_CONFIG_DIR", Host::Claude, ".claude"),
        ("CODEX_HOME", Host::Codex, ".codex"),
        ("OPENCODE_CONFIG_DIR", Host::Opencode, ".config/opencode"),
        ("PI_CODING_AGENT_DIR", Host::Pi, ".pi/agent"),
        ("HERMES_HOME", Host::Hermes, ".hermes"),
        ("OPENCLAW_STATE_DIR", Host::Openclaw, ".openclaw"),
    ];
    let mut found = Vec::new();
    for (variable, host, usual) in VARIABLES {
        let Some(folder) = std::env::var_os(variable).map(PathBuf::from) else { continue };
        let usual = paths.home().join(usual);
        let is_usual = folder == usual
            || folder
                .canonicalize()
                .is_ok_and(|real| usual.canonicalize().is_ok_and(|u| u == real));
        if !folder.as_os_str().is_empty() && !is_usual {
            let why = format!("{variable} is set, and rv does not wire the folder it names");
            found.push((host, why));
        }
    }
    found
}
