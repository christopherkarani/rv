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

/// How Claude draws, by the names in its settings. None of them runs anything.
const LOOK: [&str; 5] =
    ["tui", "theme", "editorMode", "prefersReducedMotion", "syntaxHighlightingDisabled"];

/// How the person's own agent looks on this computer, so that the one in a box
/// can look the same. Nothing else of its settings.
#[must_use]
pub fn look(host: Host, paths: &Paths) -> Option<Vec<u8>> {
    let file = paths.home().join(".claude/settings.json");
    let settings = keep::read(&file).ok().flatten().filter(|_| host == Host::Claude)?;
    let settings: Value = serde_json::from_str(&settings).ok()?;
    let is_plain = |value: &Value| {
        let is_word = |c: char| c.is_ascii_lowercase() || c == '-';
        value.is_boolean() || value.as_str().is_some_and(|s| s.len() < 40 && s.chars().all(is_word))
    };
    let own = LOOK.iter().filter_map(|name| {
        let value = settings.get(name).filter(|value| is_plain(value))?;
        Some(((*name).to_owned(), value.clone()))
    });
    let own: serde_json::Map<String, Value> = own.collect();
    (!own.is_empty()).then(|| Value::Object(own).to_string().into_bytes())
}

/// Gives the agent in a box that look. What was chosen in the box stays.
/// Without a word on it Claude gets the whole screen: for each new home it
/// decides anew, and until somebody has signed in it takes the old way.
///
/// # Errors
///
/// When its settings cannot be written.
pub fn look_in_box(host: Host, paths: &Paths, look: Option<&[u8]>) -> Result<()> {
    if host != Host::Claude {
        return Ok(());
    }
    let look: Value = look.and_then(|look| serde_json::from_slice(look).ok()).unwrap_or_default();
    edit(&paths.home().join(".claude/settings.json"), |settings| {
        for name in LOOK {
            let fullscreen = || (name == "tui").then(|| json!("fullscreen"));
            let wanted = look.get(name).cloned().or_else(fullscreen);
            if let Some(wanted) = wanted.filter(|_| settings.get(name).is_none()) {
                set(settings, &[name], wanted);
            }
        }
    })
}

/// Changes a JSON file. One that holds something else is left alone: the
/// agent then asks.
fn edit(file: &Path, change: impl FnOnce(&mut Value)) -> Result<()> {
    let now = keep::read(file)?;
    let text = now.as_deref().filter(|text| !text.trim().is_empty()).unwrap_or("{}");
    let Ok(mut all @ Value::Object(_)) = serde_json::from_str(text) else { return Ok(()) };
    change(&mut all);
    let new = format!("{all:#}");
    if now.as_deref() == Some(&new) { Ok(()) } else { keep::write(file, &new) }
}

fn set(at: &mut Value, names: &[&str], value: Value) {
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
        assert_eq!(settings["hooks"]["PreToolUse"].as_array().unwrap().len(), 1);
        let state = read(".claude.json");
        assert_eq!(state["userID"], "x");
        assert_eq!(state["hasSeenAutoDefaultNudge"], true);
        assert_eq!(state["projects"]["/work"]["hasTrustDialogAccepted"], true);
        assert_eq!(check(Host::Claude, &paths).unwrap(), Wired::Yes);
        std::fs::remove_dir_all(home).unwrap();
    }

    #[test]
    fn claude_looks_as_it_does_outside() {
        let (outside, own) = home();
        let (inside, boxed) = home();
        let settings = |home: &Path| home.join(".claude/settings.json");
        for home in [&outside, &inside] {
            std::fs::create_dir_all(home.join(".claude")).unwrap();
        }
        let now = |name: &str| {
            let text = std::fs::read_to_string(settings(&inside)).unwrap();
            serde_json::from_str::<Value>(&text).unwrap()[name].clone()
        };
        // Nobody chose anything: the whole screen.
        assert_eq!(look(Host::Claude, &own), None);
        look_in_box(Host::Claude, &boxed, None).unwrap();
        assert_eq!((now("tui"), now("theme")), (json!("fullscreen"), Value::Null));
        // Only looks go in, and what was chosen in the box stays.
        let text = r#"{"tui": "default", "theme": "light", "apiKeyHelper": "/x", "editorMode":
                       "$(x)", "prefersReducedMotion": true, "env": {"KEY": "secret"}}"#;
        std::fs::write(settings(&outside), text).unwrap();
        let seen = look(Host::Claude, &own).unwrap();
        assert_eq!(
            serde_json::from_slice::<Value>(&seen).unwrap(),
            json!({"tui": "default", "theme": "light", "prefersReducedMotion": true})
        );
        look_in_box(Host::Claude, &boxed, Some(&seen)).unwrap();
        assert_eq!((now("tui"), now("theme")), (json!("fullscreen"), json!("light")));
        std::fs::write(settings(&inside), "{}").unwrap();
        look_in_box(Host::Claude, &boxed, Some(&seen)).unwrap();
        assert_eq!(now("tui"), "default");
        assert_eq!(look(Host::Codex, &own), None);
        std::fs::remove_dir_all(outside).unwrap();
        std::fs::remove_dir_all(inside).unwrap();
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
        assert_eq!(text.matches("trusted_hash").count(), 1);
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
