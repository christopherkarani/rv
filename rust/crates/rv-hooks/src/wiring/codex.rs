//! What Codex does with rv's hook, as far as its settings tell.
//!
//! Codex runs a hook only after the person has said yes to it. It writes down
//! a hash of the hook and its place in the file. A hook that has changed
//! since, or has moved because another one before it went, is skipped without
//! a word, so the hash is worked out here too and compared.

use std::collections::BTreeMap;

use rv_core::{Host, Paths, Result};
use serde_json::Value;
use sha2::{Digest as _, Sha256};

use super::{Wired, json, keep, shell_line};

/// Whether Codex asks rv, when rv's line is in `hooks.json`.
pub(super) fn listens(paths: &Paths) -> Result<Wired> {
    let settings = keep::read(&paths.home().join(".codex/config.toml"))?.unwrap_or_default();
    if hooks_off(&settings) {
        return Ok(Wired::Broken("its settings turn all hooks off".to_owned()));
    }
    let hooks = keep::read(&paths.home().join(".codex/hooks.json"))?.unwrap_or_default();
    let line = shell_line(Host::Codex, paths);
    let waiting = Wired::Waiting("open Codex and say yes to rv's hook".to_owned());
    let Some(hook) = json::parse(&hooks).ok().and_then(|root| find(&root.value(), &line)) else {
        return Ok(waiting);
    };
    let after = settings.split_once(&hook.place).map_or("", |(_, after)| after);
    let entry = after.split("\n[").next().unwrap_or("").replace(' ', "");
    if entry.contains("enabled=false") {
        return Ok(Wired::Broken("rv's hook is switched off in Codex".to_owned()));
    }
    Ok(if entry.contains(&hook.hash) { Wired::Yes } else { waiting })
}

/// Says yes to rv's hook, to work in `project`, and to running without
/// Codex's own sandbox. For the settings inside a box only.
pub(super) fn agree(paths: &Paths, project: &str) -> Result<()> {
    let file = paths.home().join(".codex/config.toml");
    let hooks_file = paths.home().join(".codex/hooks.json");
    let hooks = keep::read(&hooks_file)?.unwrap_or_default();
    let line = shell_line(Host::Codex, paths);
    let now = keep::read(&file)?.unwrap_or_default();
    let mut text = set(&now, "notice", "hide_full_access_warning", "true");
    text = set(&text, &format!("projects.\"{project}\""), "trust_level", "\"trusted\"");
    if let Some(hook) = json::parse(&hooks).ok().and_then(|root| find(&root.value(), &line)) {
        let folder = paths.home().join(".codex");
        let section = format!("hooks.state.\"{}/{}\"", folder.display(), hook.place);
        text = set(&text, &section, "trusted_hash", &format!("\"{}\"", hook.hash));
    }
    if text == now { Ok(()) } else { keep::write(&file, &text) }
}

/// Sets one value in a table of a TOML text, and leaves the other lines.
fn set(text: &str, table: &str, name: &str, value: &str) -> String {
    let header = format!("[{table}]");
    let wanted = format!("{name} = {value}");
    let mut lines: Vec<&str> = text.lines().collect();
    let Some(at) = lines.iter().position(|line| line.trim() == header) else {
        let gap = if text.trim().is_empty() { "" } else { "\n" };
        return format!("{}{gap}{header}\n{wanted}\n", with_end(text));
    };
    let inside = lines.iter().enumerate().skip(at + 1);
    let there = inside
        .take_while(|(_, line)| !line.trim_start().starts_with('['))
        .find(|(_, line)| line.split_once('=').is_some_and(|(left, _)| left.trim() == name))
        .map(|(there, _)| there);
    match there.and_then(|there| lines.get_mut(there)) {
        Some(line) => *line = &wanted,
        None => lines.insert(at + 1, &wanted),
    }
    lines.join("\n") + "\n"
}

fn with_end(text: &str) -> String {
    let end = if text.is_empty() || text.ends_with('\n') { "" } else { "\n" };
    format!("{text}{end}")
}

fn hooks_off(settings: &str) -> bool {
    let mut section = "";
    settings.lines().map(str::trim).any(|line| {
        if line.starts_with('[') {
            section = line;
        }
        let line = line.replace(' ', "");
        section == "[features]" && line.starts_with("hooks=false")
            || line.starts_with("features.hooks=false")
    })
}

struct Hook {
    /// The end of the name that Codex gives the hook in its settings.
    place: String,
    hash: String,
}

fn find(root: &Value, line: &str) -> Option<Hook> {
    root.pointer("/hooks/PreToolUse")?.as_array()?.iter().enumerate().find_map(|(at, group)| {
        let hooks = group.get("hooks")?.as_array()?;
        let (nth, hook) = hooks
            .iter()
            .enumerate()
            .find(|(_, hook)| hook.get("command").is_some_and(|command| command == line))?;
        Some(Hook {
            place: format!("hooks.json:pre_tool_use:{at}:{nth}"),
            hash: hash(group, hook)?,
        })
    })
}

/// As Codex 0.180 does it: the hook with its defaults filled in, as JSON with
/// the names in order.
fn hash(group: &Value, hook: &Value) -> Option<String> {
    let mut hook: BTreeMap<&str, Value> =
        hook.as_object()?.iter().map(|(name, value)| (name.as_str(), value.clone())).collect();
    hook.entry("async").or_insert(Value::Bool(false));
    hook.entry("timeout").or_insert_with(|| 600.into());
    let mut all = BTreeMap::from([
        ("event_name", Value::from("pre_tool_use")),
        ("hooks", Value::Array(vec![serde_json::to_value(hook).ok()?])),
    ]);
    if let Some(matcher) = group.get("matcher").filter(|matcher| matcher.is_string()) {
        all.insert("matcher", matcher.clone());
    }
    let digest = Sha256::digest(serde_json::to_vec(&all).ok()?);
    Some(digest.iter().fold("sha256:".to_owned(), |text, byte| format!("{text}{byte:02x}")))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Codex 0.180.0 ran these two with these hashes in its settings.
    #[test]
    fn the_hash_is_codexs_own() {
        let root = serde_json::json!({ "hooks": { "PreToolUse": [
            { "matcher": "Bash|apply_patch", "hooks": [
                { "type": "command", "command": "echo \"é & <b>\" >&2; exit 2" },
            ] },
            { "hooks": [{
                "type": "command",
                "command": "echo \"said no\" >&2; exit 2",
                "timeout": 30,
                "onFailure": "block",
            }] },
        ] } });
        let hashes = [
            "de0a03bf2f131b42a9ed5b2b8e65dede0372a27c41b45d1fca4aeeebf873031d",
            "bd7cd2046ad25de2daea4609c948803702f5448d510e4e4861c2280cd9f365a4",
        ];
        for (at, hash) in hashes.iter().enumerate() {
            let line = root["hooks"]["PreToolUse"][at]["hooks"][0]["command"].as_str().unwrap();
            let hook = find(&root, line).unwrap();
            assert_eq!(hook.place, format!("hooks.json:pre_tool_use:{at}:0"));
            assert_eq!(hook.hash, format!("sha256:{hash}"));
        }
    }

    #[test]
    fn a_yes_counts_for_the_hook_it_was_given_for() {
        let home = std::env::temp_dir().join(format!("rv-codex-{}", std::process::id()));
        let paths = Paths::at(home.join(".rv2"), &home);
        std::fs::create_dir_all(home.join(".codex")).unwrap();
        let ours = serde_json::json!({ "hooks": [{ "command": shell_line(Host::Codex, &paths) }] });
        let other = serde_json::json!({ "hooks": [{ "command": "true" }] });
        let write = |groups: &[&Value], settings: &str| {
            let hooks = serde_json::json!({ "hooks": { "PreToolUse": groups } }).to_string();
            std::fs::write(home.join(".codex/hooks.json"), hooks).unwrap();
            std::fs::write(home.join(".codex/config.toml"), settings).unwrap();
            listens(&paths).unwrap()
        };
        let yes = |at: usize, hash: &str| {
            format!(
                "[hooks.state.\"/x/hooks.json:pre_tool_use:{at}:0\"]\ntrusted_hash = \"{hash}\"\n"
            )
        };
        let hash = hash(&ours, &ours["hooks"][0]).unwrap();
        assert!(matches!(write(&[&ours], ""), Wired::Waiting(_)));
        assert_eq!(write(&[&ours], &yes(0, &hash)), Wired::Yes);
        assert_eq!(write(&[&other, &ours], &yes(1, &hash)), Wired::Yes);
        // Another hook went, and rv's took its place and its hash.
        assert!(matches!(write(&[&ours], &yes(0, "sha256:other")), Wired::Waiting(_)));
        assert!(matches!(write(&[&other, &ours], &yes(0, &hash)), Wired::Waiting(_)));
        let off = format!("{}enabled = false\n", yes(0, &hash));
        assert!(matches!(write(&[&ours], &off), Wired::Broken(_)));
        let off = format!("{}[features]\nhooks = false\n", yes(0, &hash));
        assert!(matches!(write(&[&ours], &off), Wired::Broken(_)));
        std::fs::remove_dir_all(home).unwrap();
    }
}
