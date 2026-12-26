//! An agent's settings inside a box.
//!
//! The box is the wall there, so the agent's own questions before a command
//! would only stand between the person and the work. rv's hook still judges
//! every command.

use std::path::Path;

use rv_core::{Host, Paths, Result};
use serde_json::{Value, json};

use super::{codex, install, keep};

/// Wires rv's hook, and answers what the agent would ask at its start:
/// whether it may work in `project`, and whether rv's hook may run. The
/// agent's other settings and its sign-in stay as they are.
///
/// # Errors
///
/// When the settings cannot be written.
pub fn install_in_box(host: Host, paths: &Paths, project: &str) -> Result<()> {
    install(host, paths)?;
    let home = paths.home();
    match host {
        Host::Claude => {
            edit(&home.join(".claude/settings.json"), |settings| {
                set(settings, &["skipDangerousModePermissionPrompt"], json!(true));
                // Not a flag: Claude repeats its flags in the line it prints
                // for resuming, and that line may be typed outside a box.
                set(settings, &["permissions", "defaultMode"], json!("bypassPermissions"));
            })?;
            edit(&home.join(".claude.json"), |state| {
                set(state, &["hasCompletedOnboarding"], json!(true));
                // Else it offers once to make "auto mode" the default.
                set(state, &["hasSeenAutoDefaultNudge"], json!(true));
                set(state, &["projects", project, "hasTrustDialogAccepted"], json!(true));
            })
        }
        Host::Codex => codex::agree(paths, project),
        Host::Antigravity => {
            edit(&home.join(".gemini/antigravity-cli/settings.json"), |settings| {
                set(settings, &["trustedWorkspaces"], json!([project]));
            })
        }
        _ => Ok(()),
    }
}

/// Changes a JSON file. One that holds something else is left alone: the
/// agent then asks.
pub(super) fn edit(file: &Path, change: impl FnOnce(&mut Value)) -> Result<()> {
    let now = keep::read(file)?;
    let text = now.as_deref().filter(|text| !text.trim().is_empty()).unwrap_or("{}");
    let Ok(before @ Value::Object(_)) = serde_json::from_str::<Value>(text) else { return Ok(()) };
    let mut all = before.clone();
    change(&mut all);
    if all == before { Ok(()) } else { keep::write(file, &format!("{all:#}")) }
}

pub(super) fn set(at: &mut Value, names: &[&str], value: Value) {
    let Some((name, rest)) = names.split_first() else {
        *at = value;
        return;
    };
    if !at.is_object() {
        *at = json!({});
    }
    if let Some(object) = at.as_object_mut() {
        set(object.entry(*name).or_insert(Value::Null), rest, value);
    }
}

#[cfg(test)]
mod tests {
    use std::sync::atomic::{AtomicU32, Ordering};

    use super::super::{Wired, check};
    use super::*;

    fn home() -> (std::path::PathBuf, Paths) {
        static MADE: AtomicU32 = AtomicU32::new(0);
        let nth = MADE.fetch_add(1, Ordering::Relaxed);
        let home = std::env::temp_dir().join(format!("rv-boxed-{}-{nth}", std::process::id()));
        let paths = Paths::at(home.join(".rv2"), &home);
        std::fs::create_dir_all(home.join(".rv2/bin")).unwrap();
        std::fs::write(paths.binary(), "").unwrap();
        (home, paths)
    }

    #[test]
    fn claude_asks_nothing_and_keeps_its_own_settings() {
        let (home, paths) = home();
        std::fs::create_dir_all(home.join(".claude")).unwrap();
        let own = r#"{"theme":"dark","permissions":{"deny":["WebFetch"]}}"#;
        std::fs::write(home.join(".claude/settings.json"), own).unwrap();
        std::fs::write(home.join(".claude.json"), r#"{"userID":"x"}"#).unwrap();
        for _ in 0..2 {
            install_in_box(Host::Claude, &paths, "/work").unwrap();
        }
        let read = |name: &str| -> Value {
            serde_json::from_str(&std::fs::read_to_string(home.join(name)).unwrap()).unwrap()
        };
        let settings = read(".claude/settings.json");
        assert_eq!(settings["theme"], "dark");
        assert_eq!(settings["permissions"]["defaultMode"], "bypassPermissions");
        assert_eq!(settings["permissions"]["deny"][0], "WebFetch");
        assert_eq!(settings["hooks"]["PreToolUse"].as_array().unwrap().len(), 2);
        let state = read(".claude.json");
        assert_eq!(state["userID"], "x");
        assert_eq!(state["hasSeenAutoDefaultNudge"], true);
        assert_eq!(state["projects"]["/work"]["hasTrustDialogAccepted"], true);
        assert_eq!(check(Host::Claude, &paths).unwrap(), Wired::Yes);
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn codex_runs_rvs_hook_without_being_asked() {
        let (home, paths) = home();
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        let own = "model = \"gpt\"\n\n[notice]\nother = 1\n\n\
                   [projects.\"/work\"]\ntrust_level = \"untrusted\"\n";
        std::fs::write(home.join(".codex/config.toml"), own).unwrap();
        for _ in 0..2 {
            install_in_box(Host::Codex, &paths, "/work").unwrap();
        }
        assert_eq!(check(Host::Codex, &paths).unwrap(), Wired::Yes);
        let text = std::fs::read_to_string(home.join(".codex/config.toml")).unwrap();
        assert!(text.starts_with("model = \"gpt\"\n"), "{text}");
        assert!(text.contains("[notice]\nhide_full_access_warning = true\nother = 1\n"), "{text}");
        assert!(text.contains("[projects.\"/work\"]\ntrust_level = \"trusted\"\n"), "{text}");
        assert_eq!(super::super::hears(Host::Codex, &paths).unwrap(), Wired::Yes);
        assert_eq!(text.matches("trusted_hash").count(), 5);
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn a_file_with_something_else_in_it_is_left_alone() {
        let (home, paths) = home();
        let file = home.join(".gemini/antigravity-cli/settings.json");
        std::fs::create_dir_all(file.parent().unwrap()).unwrap();
        std::fs::write(&file, "[1]").unwrap();
        install_in_box(Host::Antigravity, &paths, "/work").unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "[1]");
        std::fs::write(&file, "").unwrap();
        install_in_box(Host::Antigravity, &paths, "/work").unwrap();
        assert!(std::fs::read_to_string(&file).unwrap().contains("\"/work\""));
        std::fs::remove_dir_all(home).unwrap();
    }
}
