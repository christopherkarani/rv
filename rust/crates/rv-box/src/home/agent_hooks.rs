//! Scripts of the project that an agent on this computer starts by itself.

use std::path::{Path, PathBuf};

use serde_json::Value;

use super::settings::inside;
use crate::hide;

/// Settings files of agents that name commands to run.
const FILES: [&str; 6] = [
    ".claude/settings.json",
    ".claude/settings.local.json",
    ".codex/hooks.json",
    ".cursor/hooks.json",
    ".gemini/settings.json",
    ".agents/hooks.json",
];

/// Folders in which every `.json` is one.
const FOLDERS: [&str; 2] = [".github/hooks", ".grok/hooks"];

/// Files of the project that the hooks in its own settings start:
/// `$CLAUDE_PROJECT_DIR/scripts/check.sh`. A box's version of one would run
/// with no change to the settings.
pub(super) fn runs(project: &Path) -> Vec<PathBuf> {
    let in_folders = FOLDERS.iter().filter_map(|folder| project.join(folder).read_dir().ok());
    let in_folders = in_folders.flatten().flatten().map(|entry| entry.path());
    let files = FILES.iter().map(|file| project.join(file)).chain(in_folders);
    let mut commands = Vec::new();
    for text in files.filter_map(|file| hide::text(&file)) {
        if let Ok(settings) = serde_json::from_str(&text) {
            commands_in(&settings, &mut commands);
        }
    }
    let mut runs: Vec<PathBuf> =
        commands.iter().flat_map(|line| in_command(project, line)).collect();
    runs.sort();
    runs.dedup();
    runs
}

/// Every command but those of MCP servers. Such a server is often what the
/// project itself builds, and its settings are held when they change.
fn commands_in(settings: &Value, found: &mut Vec<String>) {
    match settings {
        Value::Object(entries) => {
            for (name, value) in entries {
                match value {
                    Value::String(line) if ["command", "bash"].contains(&&**name) => {
                        found.push(line.clone());
                    }
                    _ if name == "mcpServers" => {}
                    _ => commands_in(value, found),
                }
            }
        }
        Value::Array(all) => all.iter().for_each(|one| commands_in(one, found)),
        _ => {}
    }
}

fn in_command(project: &Path, line: &str) -> Vec<PathBuf> {
    // `"$DIR"/x.sh` is one word.
    let line = line.replace(['"', '\''], "");
    let ends = |c: char| " \t\n!;|&()=".contains(c);
    let words = line.split(ends).filter_map(|word| {
        // `$CLAUDE_PROJECT_DIR/…`: agents name the project by a variable.
        let word = if word.starts_with('$') { word.split_once('/')?.1 } else { word };
        (word.contains('/') || word.contains('.')).then_some(word)
    });
    words.filter_map(|word| inside(project, project, word)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scripts_that_hooks_name_are_found() {
        let folder = tempfile::tempdir().unwrap();
        let project = folder.path();
        let put = |name: &str, text: &str| {
            let path = project.join(name);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(path, text).unwrap();
        };
        put(
            ".claude/settings.json",
            r#"{"hooks": {"Stop": [{"hooks": [{"type": "command",
                "command": "\"$CLAUDE_PROJECT_DIR\"/scripts/a.sh --fast"}]}]},
                "statusLine": {"command": "${CLAUDE_PROJECT_DIR}/line.sh"},
                "mcpServers": {"x": {"command": "./dist/server.js"}}}"#,
        );
        put(".github/hooks/x.json", r#"{"hooks": {"preToolUse": [{"bash": "node ./b.js"}]}}"#);
        put(".cursor/hooks.json", "// not JSON");
        assert_eq!(runs(project), ["b.js", "line.sh", "scripts/a.sh"].map(PathBuf::from));
    }
}
