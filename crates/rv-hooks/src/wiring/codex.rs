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

use super::off::turns_codex_hooks_off;
use super::{Wired, ear_line, json, keep, shell_line};

/// All that Codex takes at the top of `hooks.json`. With anything else in it,
/// Codex leaves out the whole file.
const KNOWN: [&str; 2] = ["description", "hooks"];

/// Whether Codex asks rv, when rv's line is in `hooks.json`.
pub(super) fn listens(paths: &Paths) -> Result<Wired> {
    let settings = keep::read(&paths.home().join(".codex/config.toml"))?.unwrap_or_default();
    if turns_codex_hooks_off(&settings) {
        return Ok(Wired::Broken("its settings turn all hooks off".to_owned()));
    }
    let hooks = keep::read(&paths.home().join(".codex/hooks.json"))?.unwrap_or_default();
    let root = json::parse(&hooks).ok();
    let unknown = root.as_ref().and_then(|root| root.names().find(|name| !KNOWN.contains(name)));
    if let Some(name) = unknown {
        return Ok(Wired::Broken(format!(
            "its settings hold \"{name}\", which Codex doesn't know, so it runs no hook. \
             Take it out of ~/.codex/hooks.json"
        )));
    }
    let line = shell_line(Host::Codex, paths);
    let waiting = Wired::Waiting("open Codex and say yes to rv's hook".to_owned());
    let Some(hook) = root.and_then(|root| find(&root.value(), &line)) else {
        return Ok(waiting);
    };
    let entry = said(&settings, &hook);
    if entry.contains("enabled=false") {
        // Setup can't: it is Codex's own yes or no, and the person's.
        let why = "its settings switch rv's hook off. Open Codex, type /hooks and switch it on";
        return Ok(Wired::Broken(why.to_owned()));
    }
    Ok(if entry.contains(&hook.hash) { Wired::Yes } else { waiting })
}

/// What Codex wrote down about a hook.
fn said(settings: &str, hook: &Hook) -> String {
    let after = settings.split_once(&hook.place).map_or("", |(_, after)| after);
    after.split("\n[").next().unwrap_or("").replace(' ', "")
}

/// Whether Codex runs the hooks that tell rv something, when they are in
/// `hooks.json`. The guard's own has its yes apart.
pub(super) fn tells(paths: &Paths) -> Result<Wired> {
    let settings = keep::read(&paths.home().join(".codex/config.toml"))?.unwrap_or_default();
    let hooks = keep::read(&paths.home().join(".codex/hooks.json"))?.unwrap_or_default();
    let root = json::parse(&hooks).map(|root| root.value()).unwrap_or_default();
    let all = find_all(&root, &ear_line(Host::Codex, paths));
    let is_on = |hook: &Hook| {
        let entry = said(&settings, hook);
        entry.contains(&hook.hash) && !entry.contains("enabled=false")
    };
    Ok(if all.iter().all(is_on) {
        Wired::Yes
    } else {
        Wired::Waiting("open Codex and say yes to rv's hooks".to_owned())
    })
}

/// Says yes to rv's hooks, to work in `project`, and to running without
/// Codex's own sandbox. For the settings inside a box only.
pub(super) fn agree(paths: &Paths, project: &str) -> Result<()> {
    let file = paths.home().join(".codex/config.toml");
    let hooks_file = paths.home().join(".codex/hooks.json");
    let hooks = keep::read(&hooks_file)?.unwrap_or_default();
    let now = keep::read(&file)?.unwrap_or_default();
    let mut text = set(&now, "notice", "hide_full_access_warning", "true");
    text = set(&text, &format!("projects.\"{project}\""), "trust_level", "\"trusted\"");
    let root = json::parse(&hooks).map(|root| root.value()).unwrap_or_default();
    let mut all = find_all(&root, &ear_line(Host::Codex, paths));
    all.extend(find(&root, &shell_line(Host::Codex, paths)));
    let folder = paths.home().join(".codex");
    for hook in all {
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

struct Hook {
    /// The end of the name that Codex gives the hook in its settings.
    place: String,
    hash: String,
}

/// The guard's hook.
fn find(root: &Value, line: &str) -> Option<Hook> {
    let groups = root.pointer("/hooks/PreToolUse")?;
    find_in(groups, "pre_tool_use", line).next()
}

/// Every hook with this line, whatever it is for.
fn find_all(root: &Value, line: &str) -> Vec<Hook> {
    let lists = root.get("hooks").and_then(Value::as_object).into_iter().flatten();
    lists
        .flat_map(|(event, groups)| find_in(groups, &snake(event), line).collect::<Vec<_>>())
        .collect()
}

/// `PreToolUse` as Codex writes it down: `pre_tool_use`.
fn snake(event: &str) -> String {
    let mut out = String::new();
    for c in event.chars() {
        if c.is_ascii_uppercase() && !out.is_empty() {
            out.push('_');
        }
        out.push(c.to_ascii_lowercase());
    }
    out
}

fn find_in(groups: &Value, event: &str, line: &str) -> impl Iterator<Item = Hook> {
    let groups = groups.as_array().into_iter().flatten().enumerate();
    groups.filter_map(move |(at, group)| {
        let hooks = group.get("hooks")?.as_array()?;
        let (nth, hook) = hooks
            .iter()
            .enumerate()
            .find(|(_, hook)| hook.get("command").is_some_and(|command| command == line))?;
        Some(Hook {
            place: format!("hooks.json:{event}:{at}:{nth}"),
            hash: hash(event, group, hook)?,
        })
    })
}

/// As Codex 0.180 does it: the hook with its defaults filled in, as JSON with
/// the names in order.
fn hash(event: &str, group: &Value, hook: &Value) -> Option<String> {
    let mut hook: BTreeMap<&str, Value> =
        hook.as_object()?.iter().map(|(name, value)| (name.as_str(), value.clone())).collect();
    hook.entry("async").or_insert(Value::Bool(false));
    hook.entry("timeout").or_insert_with(|| 600.into());
    let mut all = BTreeMap::from([
        ("event_name", Value::from(event)),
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
        let paths = Paths::at(home.join(".rv"), &home);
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
        let hash = hash("pre_tool_use", &ours, &ours["hooks"][0]).unwrap();
        assert!(matches!(write(&[&ours], ""), Wired::Waiting(_)));
        assert_eq!(write(&[&ours], &yes(0, &hash)), Wired::Yes);
        assert_eq!(write(&[&other, &ours], &yes(1, &hash)), Wired::Yes);
        // Another hook went, and rv's took its place and its hash.
        assert!(matches!(write(&[&ours], &yes(0, "sha256:other")), Wired::Waiting(_)));
        assert!(matches!(write(&[&other, &ours], &yes(0, &hash)), Wired::Waiting(_)));
        let off = format!("{}enabled = false\n", yes(0, &hash));
        let is_said = |why: &str| why.ends_with("type /hooks and switch it on");
        assert!(matches!(write(&[&ours], &off), Wired::Broken(why) if is_said(&why)));
        let off = format!("{}[features]\nhooks = false\n", yes(0, &hash));
        assert!(matches!(write(&[&ours], &off), Wired::Broken(_)));
        // Codex reads none of a file that names something it doesn't know.
        let with = |name: &str| {
            let hooks = serde_json::json!({ name: 1, "hooks": { "PreToolUse": [&ours] } });
            std::fs::write(home.join(".codex/hooks.json"), hooks.to_string()).unwrap();
            std::fs::write(home.join(".codex/config.toml"), yes(0, &hash)).unwrap();
            listens(&paths).unwrap()
        };
        assert_eq!(with("description"), Wired::Yes);
        assert!(matches!(with("version"), Wired::Broken(why) if why.contains("\"version\"")));
        std::fs::remove_dir_all(home).unwrap();
    }
}
