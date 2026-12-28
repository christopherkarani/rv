//! Where the database is that a framework would wipe. The rules are those of
//! the pack `orm`; this tells them what stands around the command.

use std::path::{Path, PathBuf};

use rv_core::{CallKind, ToolCall};
use rv_shell::{Reading, Run};

use crate::{Around, judge, places};

/// The settings that a command's frameworks read, each with the folder they
/// run in. Empty for nearly all commands, and found without reading any file.
#[must_use]
pub fn settings_files(call: &ToolCall, home: &Path) -> Vec<(PathBuf, PathBuf)> {
    let (CallKind::Shell(text), Some(cwd)) = (&call.kind, &call.cwd) else { return Vec::new() };
    if text.len() > rv_core::COMMAND_BYTE_CAP || !rv_packs::may_wipe(text) {
        return Vec::new();
    }
    let reading = judge::read(text);
    let mut files = Vec::new();
    for run in reading.runs.iter().filter(|run| !run.is_elsewhere() && rv_packs::wipes(run)) {
        let folder = folder(run, cwd, home);
        let beside_schema = rv_packs::schema(run).map(|schema| folder.join(schema));
        let beside = beside_schema.iter().filter_map(|schema| schema.parent());
        for place in [&*folder, &folder.join("prisma")].into_iter().chain(beside) {
            let pair = (folder.clone(), place.join(".env"));
            if !files.contains(&pair) {
                files.push(pair);
            }
        }
    }
    files
}

/// What the command itself sets a variable to, for this run.
pub(crate) fn given(at: usize, reading: &Reading, name: &str) -> Option<String> {
    let before = || reading.given(at, name).map(|word| word.text.clone());
    reading.runs.get(at).and_then(|run| rv_packs::set_by(run, name)).or_else(before)
}

/// Whether the settings of the folder that a run works in put this variable's
/// database on another computer. A container has settings of its own.
pub(crate) fn is_far(run: &Run, name: &str, call: &ToolCall, around: &Around) -> bool {
    let Some(cwd) = &call.cwd else { return false };
    let folder = folder(run, cwd, &around.home);
    !run.is_elsewhere()
        && around.far_databases.iter().any(|(place, far)| *far == name && *place == folder)
}

/// The folder a run works in. When nobody can tell, the one it started in.
fn folder(run: &Run, cwd: &Path, home: &Path) -> PathBuf {
    let dir = run.dir.as_deref().unwrap_or(Path::new(""));
    let from_home = dir.strip_prefix("~").map(|rest| home.join(rest));
    places::tidy(&from_home.unwrap_or_else(|_| cwd.join(dir)))
}
