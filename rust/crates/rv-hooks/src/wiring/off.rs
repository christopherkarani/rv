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
