//! Settings that keep an agent from asking rv, also from a project's own.

use toml::{Table, Value};

use super::json;

/// Whether Codex's settings turn its hooks off.
#[must_use]
pub fn turns_codex_hooks_off(settings: &str) -> bool {
    match settings.parse::<Table>() {
        Ok(settings) => in_table(&settings),
        // Codex may take what this reader does not.
        Err(_) => settings.lines().any(|line| {
            let line = line.replace([' ', '\t', '"', '\''], "");
            line.contains("hooks=false")
        }),
    }
}

/// `[features] hooks = false`, there or in a profile.
fn in_table(table: &Table) -> bool {
    table.iter().any(|(name, value)| match value {
        Value::Table(inside) => {
            name == "features" && inside.get("hooks").and_then(Value::as_bool) == Some(false)
                || in_table(inside)
        }
        _ => false,
    })
}

/// The commands that Claude runs by itself for these settings: those of its
/// hooks, of the status line and of the helpers that fetch a key. None for a
/// file that Claude can't read either.
#[must_use]
pub fn commands_in_settings(settings: &str) -> Vec<String> {
    let mut found = Vec::new();
    if let Ok(settings) = serde_json::from_str(settings) {
        commands_in(&settings, &mut found);
    }
    found
}

fn commands_in(value: &serde_json::Value, found: &mut Vec<String>) {
    use serde_json::Value;
    match value {
        Value::Array(all) => all.iter().for_each(|one| commands_in(one, found)),
        Value::Object(all) => {
            for (name, value) in all {
                let is_command = name == "command"
                    || ["Helper", "Refresh", "Export"].iter().any(|end| name.ends_with(end));
                match value.as_str().filter(|_| is_command) {
                    Some(command) => found.push(with_words(command, all.get("args"))),
                    None => commands_in(value, found),
                }
            }
        }
        _ => {}
    }
}

/// `"command": "rm", "args": ["-rf", "x"]` is one command.
fn with_words(command: &str, words: Option<&serde_json::Value>) -> String {
    let words = words.and_then(serde_json::Value::as_array).into_iter().flatten();
    let words = words.filter_map(serde_json::Value::as_str);
    words.fold(command.to_owned(), |line, word| format!("{line} '{}'", word.replace('\'', r"'\''")))
}

/// The entry of `OpenCode`'s `plugins` that leaves rv's out: `-rv` or `-*`,
/// when none after it takes rv in again.
#[must_use]
pub fn leaves_out_opencode_plugin(settings: &str) -> Option<String> {
    let root = json::parse(settings).ok()?;
    let mut out = None;
    for item in root.at(&["plugins"])?.list() {
        let value = item.value.value();
        let Some(entry) = value.as_str() else { continue };
        match entry.strip_prefix('-') {
            Some(names) if fits(names, "rv") => out = Some(entry.to_owned()),
            None if fits(entry, "rv") => out = None,
            _ => {}
        }
    }
    out
}

/// Whether a name fits a pattern in which `*` is anything.
fn fits(pattern: &str, name: &str) -> bool {
    match pattern.split_once('*') {
        None => pattern == name,
        Some((start, rest)) => name.strip_prefix(start).is_some_and(|name| {
            (0..=name.len()).any(|at| name.get(at..).is_some_and(|name| fits(rest, name)))
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codex_without_hooks() {
        for (settings, expected) in [
            ("[features]\nhooks = false\n", true),
            ("features = { hooks = false }\n", true),
            ("features.hooks=false", true),
            ("[features] # mine\n\"hooks\" = false # off\n", true),
            ("[profiles.fast.features]\nhooks = false\n", true),
            ("[features\n hooks = false", true),
            ("[features]\nhooks = true\n", false),
            ("# hooks = false\n[other]\nhooks = false\n", false),
            ("", false),
        ] {
            assert_eq!(turns_codex_hooks_off(settings), expected, "{settings}");
        }
    }

    #[test]
    fn what_claude_runs_by_itself() {
        let settings = r#"{
            "apiKeyHelper": "a",
            "statusLine": {"type": "command", "command": "b"},
            "hooks": {"Stop": [{"matcher": "", "hooks": [
                {"type": "command", "command": "c"},
                {"type": "command", "command": "rm", "args": ["-rf", "it's"]},
                {"type": "prompt", "prompt": "command"}
            ]}]},
            "env": {"X": "command"}
        }"#;
        assert_eq!(commands_in_settings(settings), ["a", "b", "c", r"rm '-rf' 'it'\''s'"]);
        assert_eq!(commands_in_settings("{"), [""; 0]);
    }

    #[test]
    fn opencode_without_rv() {
        for (settings, expected) in [
            (r#"{"plugins": ["-rv"]}"#, Some("-rv")),
            (r#"{"plugins": ["-*", "opencode.*"]} // x"#, Some("-*")),
            (r#"{"plugins": ["-r*", "a"]}"#, Some("-r*")),
            (r#"{"plugins": ["-*", "rv"]}"#, None),
            (r#"{"plugins": ["-rvx", {"id": "-rv"}, "@a/b"]}"#, None),
            (r#"{"model": "-rv"}"#, None),
        ] {
            assert_eq!(leaves_out_opencode_plugin(settings).as_deref(), expected, "{settings}");
        }
    }
}
